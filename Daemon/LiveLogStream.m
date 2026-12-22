#import "LiveLogStream.h"
#import <dlfcn.h>
#import <objc/message.h>
#import <os/log.h>

// Private LoggingSupport SPI interfaces (loaded dynamically via dlopen)
@protocol FMAOSLogEventProxy <NSObject>
@optional
- (NSString *)process;
- (NSString *)subsystem;
- (NSString *)category;
- (NSString *)composedMessage;
- (NSDate *)date;
@end

@protocol FMAOSLogEventLiveStream <NSObject>
@optional
- (instancetype)initWithLiveSource:(id)source;
- (void)setFlags:(unsigned long long)flags;
- (void)setFilterPredicate:(NSPredicate *)predicate;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setEventHandler:(void (^)(id<FMAOSLogEventProxy> event))handler;
- (void)setInvalidationHandler:(void (^)(NSInteger reason, id info))handler;
- (void)setDroppedEventHandler:(void (^)(id info))handler;
- (void)activate;
- (void)invalidate;
@end

@protocol FMAOSLogEventLiveStore <NSObject>
@optional
+ (instancetype)liveLocalStore;
- (void)prepareWithCompletionHandler:(void (^)(id source, NSError * _Nullable error))handler;
@end

// OSLogEventStreamFlag values from LoggingSupport:
// 0x01 = PassThrough / Info, 0x02 = Debug
static const unsigned long long kFMAStreamFlagInfo = 0x01ULL;
static const unsigned long long kFMAStreamFlagDebug = 0x02ULL;

// Liveness: a healthy stream must deliver the daemon's own probe line back to us. Two probes in
// a row with nothing delivered mean the stream went silent without an invalidation callback.
static const NSTimeInterval kFMALivenessProbeIntervalSeconds = 300.0;
static const NSTimeInterval kFMALivenessCheckDelaySeconds = 20.0;

// Stream-level relevance rules. These message conditions used to be part of the stream
// predicate, but diagnosticd only supports pid / process / processImagePath / subsystem /
// category server-side, so they were evaluated only after every line of the watched processes
// had already been delivered. Here we only pre-filter SpringBoard lines to those mentioning
// com.apple.findmy; Find My daemon lines pass straight through so DetectionEngine stays the
// single source of truth for keyword, noise, and user extraKeywords rules.
typedef NS_ENUM(NSInteger, FMAMessageFilterKind) {
    FMAMessageFilterKindUnwatched = 0,
    FMAMessageFilterKindAlways,
    FMAMessageFilterKindSpringBoard,
};

static BOOL FMAContainsAnyKeyword(NSString *haystack, NSArray<NSString *> *keywords) {
    if (haystack.length == 0) return NO;
    for (NSString *keyword in keywords) {
        if ([haystack rangeOfString:keyword options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static NSArray<NSString *> *FMASpringBoardMessageKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"com.apple.findmy"];
    });
    return keywords;
}

static BOOL FMAProcessIsFindMyDaemon(NSString *process) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        names = @[@"fmfd", @"findmydeviced", @"findmylocateagent"];
    });
    for (NSString *name in names) {
        if ([process caseInsensitiveCompare:name] == NSOrderedSame) return YES;
    }
    return NO;
}

static FMAMessageFilterKind FMAFilterKindForProcess(NSString *process) {
    if (process.length == 0) return FMAMessageFilterKindUnwatched;
    if (FMAProcessIsFindMyDaemon(process)) return FMAMessageFilterKindAlways;
    if ([process caseInsensitiveCompare:@"SpringBoard"] == NSOrderedSame ||
        [process caseInsensitiveCompare:@"runningboardd"] == NSOrderedSame) {
        // runningboardd is no longer subscribed (device captures showed it never provided
        // evidence), but the kind is kept so older captures still classify identically.
        return FMAMessageFilterKindSpringBoard;
    }
    return FMAMessageFilterKindUnwatched;
}

static BOOL FMAMessageFilterPasses(FMAMessageFilterKind kind, NSString *message) {
    switch (kind) {
        case FMAMessageFilterKindUnwatched:
            return NO;
        case FMAMessageFilterKindAlways:
            return YES;
        case FMAMessageFilterKindSpringBoard:
            return FMAContainsAnyKeyword(message, FMASpringBoardMessageKeywords());
    }
    return NO;
}

static void *kFMAStreamQueueSpecificKey = &kFMAStreamQueueSpecificKey;

@interface FMALiveLogStream ()
@property (atomic, assign, readwrite) BOOL isActive;
@property (atomic, assign, readwrite) uint64_t receivedEventCount;
@property (atomic, assign, readwrite) uint64_t droppedEventCount;
@property (nonatomic, assign) BOOL shouldRun;
@property (nonatomic, assign) BOOL includeDebugLogs;
@property (nonatomic, assign) NSTimeInterval retryDelay;
@property (nonatomic, assign) uint64_t streamGeneration;
@property (nonatomic, copy) FMALogEventCallback eventCallback;
@property (nonatomic, copy, nullable) FMAStreamStatusCallback statusCallback;
@property (nonatomic, strong) dispatch_queue_t streamQueue;
@property (nonatomic, strong, nullable) id<FMAOSLogEventLiveStore> liveStore;
@property (nonatomic, strong, nullable) id<FMAOSLogEventLiveStream> liveStream;
@end

@implementation FMALiveLogStream

+ (NSArray<NSString *> *)watchedProcessNames {
    // findmydeviced/fmfd provide the push and locate evidence; SpringBoard provides the Find My
    // app foreground/background transitions used by self-open suppression. runningboardd is not
    // subscribed: real-device captures showed its com.apple.findmy lines are assertions and
    // socket bookkeeping, while every lifecycle transition came from SpringBoard's
    // com.apple.FrontBoard subsystem. The daemon's own process is added by the predicate so the
    // liveness probe can be observed.
    return @[@"fmfd", @"findmydeviced", @"findmylocateagent", @"SpringBoard"];
}

+ (NSPredicate *)streamPredicateForProcessName:(NSString *)selfName {
    NSMutableArray<NSString *> *clauses = [NSMutableArray arrayWithObject:@"process == %@"];
    for (NSString *name in [self watchedProcessNames]) {
        if ([name isEqualToString:@"SpringBoard"]) {
            // Only the FindBoard lifecycle subsystem carries the transitions the engine uses;
            // this cuts SpringBoard delivery by ~95% on the device without losing any evidence.
            [clauses addObject:@"(process == 'SpringBoard' AND subsystem == 'com.apple.FrontBoard')"];
        } else {
            [clauses addObject:[NSString stringWithFormat:@"process == '%@'", name]];
        }
    }
    return [NSPredicate predicateWithFormat:[clauses componentsJoinedByString:@" OR "],
                                    (selfName ?: @"FindMyAlertDaemon")];
}

+ (BOOL)isRelevantEventProcess:(NSString *)process message:(NSString *)message {
    if (process.length == 0) return NO;
    FMAMessageFilterKind kind = FMAFilterKindForProcess(process);
    if (kind == FMAMessageFilterKindUnwatched) return NO;
    return FMAMessageFilterPasses(kind, message);
}

- (instancetype)initWithIncludeDebugLogs:(BOOL)includeDebugLogs
                           eventCallback:(FMALogEventCallback)eventCallback
                          statusCallback:(nullable FMAStreamStatusCallback)statusCallback {
    self = [super init];
    if (self) {
        _includeDebugLogs = includeDebugLogs;
        _eventCallback = [eventCallback copy];
        _statusCallback = [statusCallback copy];
        _retryDelay = 2.0;
        _streamQueue = dispatch_queue_create("com.findmyalert.logstream", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_streamQueue, kFMAStreamQueueSpecificKey, kFMAStreamQueueSpecificKey, NULL);
    }
    return self;
}

- (BOOL)ensureFrameworkLoaded:(NSString * _Nullable * _Nullable)outError {
    static BOOL loaded = NO;
    static void *handle = NULL;
    if (!loaded) {
        handle = dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW);
        if (handle != NULL) {
            loaded = YES;
        } else {
            const char *err = dlerror();
            if (outError) {
                *outError = [NSString stringWithFormat:@"dlopen LoggingSupport failed: %s", err ?: "unknown"];
            }
            return NO;
        }
    }
    return YES;
}

- (void)start {
    dispatch_async(self.streamQueue, ^{
        self.shouldRun = YES;
        self.retryDelay = 2.0;
        [self startStreamOnQueue];
    });
}

- (void)stop {
    void (^teardownBlock)(void) = ^{
        self.shouldRun = NO;
        [self teardownStreamOnQueueNotify:YES];
    };
    if (dispatch_get_specific(kFMAStreamQueueSpecificKey) != NULL) {
        teardownBlock();
    } else {
        // Synchronous teardown guarantees no in-flight eventCallback can dispatch onto the
        // daemon's stateQueue after stop returns.
        dispatch_sync(self.streamQueue, teardownBlock);
    }
}

- (void)restartWithIncludeDebugLogs:(BOOL)includeDebugLogs {
    dispatch_async(self.streamQueue, ^{
        self.includeDebugLogs = includeDebugLogs;
        if (!self.shouldRun) {
            return;
        }
        [self teardownStreamOnQueueNotify:NO];
        self.retryDelay = 2.0;
        [self startStreamOnQueue];
    });
}

- (void)teardownStreamOnQueueNotify:(BOOL)notify {
    self.streamGeneration += 1;
    if (self.liveStream) {
        if ([self.liveStream respondsToSelector:@selector(invalidate)]) {
            [self.liveStream invalidate];
        }
        self.liveStream = nil;
    }
    self.liveStore = nil;
    self.isActive = NO;
    if (notify && self.statusCallback) {
        self.statusCallback(NO, nil);
    }
}

- (void)scheduleReconnectOnQueueWithError:(NSString *)errorMsg {
    self.isActive = NO;
    if (self.statusCallback) {
        self.statusCallback(NO, errorMsg);
    }
    if (!self.shouldRun) {
        return;
    }
    uint64_t gen = self.streamGeneration;
    NSTimeInterval delay = self.retryDelay;
    self.retryDelay = MIN(self.retryDelay * 2.0, 10.0);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.streamQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;
        [strongSelf startStreamOnQueue];
    });
}

- (void)startStreamOnQueue {
    if (!self.shouldRun) return;

    [self teardownStreamOnQueueNotify:NO];
    self.streamGeneration += 1;
    uint64_t gen = self.streamGeneration;
    dispatch_queue_t queue = self.streamQueue;

    // Per-stream health counters
    self.receivedEventCount = 0;
    self.droppedEventCount = 0;

    NSString *loadErr = nil;
    if (![self ensureFrameworkLoaded:&loadErr]) {
        [self scheduleReconnectOnQueueWithError:loadErr ?: @"无法加载 LoggingSupport.framework"];
        return;
    }

    Class liveStoreCls = NSClassFromString(@"OSLogEventLiveStore");
    Class liveStreamCls = NSClassFromString(@"OSLogEventLiveStream");
    if (!liveStoreCls || !liveStreamCls) {
        [self scheduleReconnectOnQueueWithError:@"找不到 OSLogEventLiveStore/OSLogEventLiveStream 类"];
        return;
    }

    id<FMAOSLogEventLiveStore> store = [(id)liveStoreCls liveLocalStore];
    if (!store) {
        [self scheduleReconnectOnQueueWithError:@"无法创建 liveLocalStore"];
        return;
    }
    self.liveStore = store;

    __weak typeof(self) weakSelf = self;
    __block BOOL prepareCompleted = NO;
    [store prepareWithCompletionHandler:^(id source, NSError * _Nullable error) {
        dispatch_async(queue, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;
            prepareCompleted = YES;

            if (error || !source) {
                NSString *msg = error ? error.localizedDescription : @"prepareWithCompletionHandler 返回空 source";
                [strongSelf scheduleReconnectOnQueueWithError:msg];
                return;
            }

            id<FMAOSLogEventLiveStream> stream = [[(id)liveStreamCls alloc] initWithLiveSource:source];
            if (!stream) {
                [strongSelf scheduleReconnectOnQueueWithError:@"无法初始化 OSLogEventLiveStream"];
                return;
            }

            unsigned long long flags = strongSelf.includeDebugLogs
                ? (kFMAStreamFlagInfo | kFMAStreamFlagDebug)
                : kFMAStreamFlagInfo;
            if ([stream respondsToSelector:@selector(setFlags:)]) {
                [stream setFlags:flags];
            }

            if ([stream respondsToSelector:@selector(setQueue:)]) {
                [stream setQueue:queue];
            }

            // The watch list keeps message conditions out of the server-side predicate, because
            // diagnosticd only supports pid / process / processImagePath / subsystem / category
            // there; message-based filtering happens in the event handler instead (see
            // +isRelevantEventProcess:message:). apsd, locationd, the Find My app and
            // runningboardd are not subscribed: device measurements showed apsd/locationd
            // contributed no relevant lines, SpringBoard carries every Find My app lifecycle
            // transition, and runningboardd provided no evidence the engine uses. SpringBoard is
            // narrowed server-side to its com.apple.FrontBoard subsystem, which is where those
            // transitions live (cuts SpringBoard delivery by ~95%). The daemon's own process is
            // included so the self-check and liveness probe work.
            NSString *selfName = NSProcessInfo.processInfo.processName ?: @"FindMyAlertDaemon";
            NSPredicate *predicate = [FMALiveLogStream streamPredicateForProcessName:selfName];
            if ([stream respondsToSelector:@selector(setFilterPredicate:)]) {
                @try {
                    [stream setFilterPredicate:predicate];
                } @catch (NSException *ex) {
                    // Degraded fallback: process-only conditions, keeping SpringBoard so the
                    // self-open state still works if the server rejects the combined predicate.
                    NSPredicate *fallback = [NSPredicate predicateWithFormat:
                        @"process == %@ OR process == 'fmfd' OR process == 'findmydeviced' OR process == 'findmylocateagent' OR process == 'SpringBoard'",
                        selfName];
                    @try {
                        [stream setFilterPredicate:fallback];
                    } @catch (NSException *ignored) {}
                }
            }

            [stream setEventHandler:^(id<FMAOSLogEventProxy> event) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen || !event || !innerSelf.eventCallback) return;

                // Any delivered event proves the live stream is actually working, so health is
                // reported before the relevance filter: a stream that delivers only lines the
                // filter discards is still alive.
                innerSelf.receivedEventCount += 1;
                if (!innerSelf.isActive) {
                    innerSelf.isActive = YES;
                    // Only a stream that actually delivers resets the reconnect backoff; a
                    // stream that activates silently keeps backing off across rebuilds.
                    innerSelf.retryDelay = 2.0;
                    if (innerSelf.statusCallback) {
                        innerSelf.statusCallback(YES, nil);
                    }
                }

                // NOTE: OSLogEventProxy intentionally reports NO from -respondsToSelector: for its
                // private properties. Probing them with respondsToSelector: silently drops every
                // event, so call them directly and guard with @try/@catch instead.
                @try {
                    NSString *proc = [event process];
                    if (proc.length == 0) return;

                    // Relevance filter. The watched-process list is already enforced by the
                    // stream predicate; the message conditions live here so the message is only
                    // composed (and only searched) for lines that can actually matter.
                    BOOL isSelf = (selfName.length > 0 && [proc isEqualToString:selfName]);
                    FMAMessageFilterKind kind = FMAFilterKindForProcess(proc);
                    if (!isSelf && kind == FMAMessageFilterKindUnwatched) return;
                    NSString *msg = [event composedMessage];
                    BOOL relevant = isSelf || kind == FMAMessageFilterKindAlways ||
                                    FMAMessageFilterPasses(kind, msg);
                    NSString *sub = [event subsystem];
                    NSString *cat = [event category];
                    NSDate *dt = [event date];

                    // Calibration capture: see every delivered line, including the ones the
                    // relevance filter is about to drop. The daemon's own lines are not captured.
                    if (!isSelf && innerSelf.rawEventCallback) {
                        innerSelf.rawEventCallback(proc, sub, cat, msg, dt, relevant);
                    }
                    if (!relevant) return;

                    innerSelf.eventCallback(proc, sub, cat, msg, dt);
                } @catch (NSException *ex) {
                    // Best effort: a malformed/deallocated event must never crash the daemon.
                }
            }];

            if ([stream respondsToSelector:@selector(setDroppedEventHandler:)]) {
                [stream setDroppedEventHandler:^(id droppedInfo) {
                    dispatch_async(queue, ^{
                        __strong typeof(weakSelf) innerSelf = weakSelf;
                        if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                        innerSelf.droppedEventCount += 1;
                    });
                }];
            }

            if ([stream respondsToSelector:@selector(setInvalidationHandler:)]) {
                [stream setInvalidationHandler:^(NSInteger reason, id info) {
                    dispatch_async(queue, ^{
                        __strong typeof(weakSelf) innerSelf = weakSelf;
                        if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                        innerSelf.liveStream = nil;
                        NSString *reasonStr = [NSString stringWithFormat:@"日志流被系统中断 (reason=%ld)", (long)reason];
                        [innerSelf scheduleReconnectOnQueueWithError:reasonStr];
                    });
                }];
            }

            strongSelf.liveStream = stream;
            // isActive is reported on the first delivered event; a stream that activated but
            // never delivers anything must not show up as healthy.

            if ([stream respondsToSelector:@selector(activate)]) {
                [stream activate];
                [strongSelf scheduleLivenessProbeOnQueueForGeneration:gen];

                // The private live stream can fail to activate silently (for example when diagnosticd
                // rejects the request because com.apple.private.logging.stream is missing). Emit our own
                // os_log event shortly after activation and require the stream to deliver at least one
                // event (the probe itself qualifies) within the startup window; otherwise tear the
                // stream down and schedule a reconnect instead of waiting ~340 s for the liveness probe.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), queue, ^{
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "FindMyAlert live stream self-check");
                });

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), queue, ^{
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                    if (innerSelf.receivedEventCount > 0) return;

                    NSString *msg = @"实时日志流在启动后 10 秒内没有收到任何事件（含自检日志）。"
                                     "最常见的原因是守护进程缺少 com.apple.private.logging.stream 权限，"
                                     "或 diagnosticd 拒绝了实时日志流请求。正在重建日志流。";
                    [innerSelf teardownStreamOnQueueNotify:NO];
                    [innerSelf scheduleReconnectOnQueueWithError:msg];
                });
            }
        });
    }];

    // If prepareWithCompletionHandler: never calls back (diagnosticd stalled or private SPI
    // misbehaving), none of the health checks above would ever be installed. Tear this
    // generation down and reconnect after a fixed deadline.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), queue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;
        if (prepareCompleted) return;
        [strongSelf teardownStreamOnQueueNotify:NO];
        [strongSelf scheduleReconnectOnQueueWithError:@"日志流 prepare 超时（10 秒未回调），正在重建日志流"];
    });
}

- (void)scheduleLivenessProbeOnQueueForGeneration:(uint64_t)gen {
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFMALivenessProbeIntervalSeconds * NSEC_PER_SEC)), self.streamQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;
        [strongSelf runLivenessProbeOnQueueForGeneration:gen retry:NO];
    });
}

- (void)runLivenessProbeOnQueueForGeneration:(uint64_t)gen retry:(BOOL)retry {
    uint64_t receivedBeforeProbe = self.receivedEventCount;
    // A healthy stream must deliver the daemon's own line back to it: the daemon's process is
    // part of the stream filter. Two probes in a row with nothing delivered mean the stream has
    // gone silent without an invalidation callback, so rebuild it.
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "FindMyAlert liveness probe");
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kFMALivenessCheckDelaySeconds * NSEC_PER_SEC)), self.streamQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;
        if (strongSelf.receivedEventCount > receivedBeforeProbe) {
            [strongSelf scheduleLivenessProbeOnQueueForGeneration:gen];
            return;
        }
        if (!retry) {
            [strongSelf runLivenessProbeOnQueueForGeneration:gen retry:YES];
            return;
        }
        [strongSelf teardownStreamOnQueueNotify:NO];
        [strongSelf scheduleReconnectOnQueueWithError:@"实时日志流连续两次探测未收到事件，正在重建日志流"];
    });
}

@end
