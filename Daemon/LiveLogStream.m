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
// had already been delivered. Filtering here keeps exactly the same set of events at a
// fraction of the cost. Keep the keyword lists in sync with DetectionEngine.
typedef NS_ENUM(NSInteger, FMAMessageFilterKind) {
    FMAMessageFilterKindUnwatched = 0,
    FMAMessageFilterKindAlways,
    FMAMessageFilterKindApsd,
    FMAMessageFilterKindLocationd,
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

static NSArray<NSString *> *FMAApsdMessageKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"fmip", @"fmf", @"findmy", @"fmd"];
    });
    return keywords;
}

static NSArray<NSString *> *FMALocationdMessageKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"fmfd", @"findmydeviced", @"findmylocateagent"];
    });
    return keywords;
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
        names = @[@"fmfd", @"findmydeviced", @"findmylocateagent", @"FindMy"];
    });
    for (NSString *name in names) {
        if ([process caseInsensitiveCompare:name] == NSOrderedSame) return YES;
    }
    return NO;
}

static FMAMessageFilterKind FMAFilterKindForProcess(NSString *process) {
    if (process.length == 0) return FMAMessageFilterKindUnwatched;
    if (FMAProcessIsFindMyDaemon(process)) return FMAMessageFilterKindAlways;
    if ([process caseInsensitiveCompare:@"apsd"] == NSOrderedSame) return FMAMessageFilterKindApsd;
    if ([process caseInsensitiveCompare:@"locationd"] == NSOrderedSame) return FMAMessageFilterKindLocationd;
    if ([process caseInsensitiveCompare:@"SpringBoard"] == NSOrderedSame ||
        [process caseInsensitiveCompare:@"runningboardd"] == NSOrderedSame) {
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
        case FMAMessageFilterKindApsd:
            return FMAContainsAnyKeyword(message, FMAApsdMessageKeywords());
        case FMAMessageFilterKindLocationd:
            return FMAContainsAnyKeyword(message, FMALocationdMessageKeywords());
        case FMAMessageFilterKindSpringBoard:
            return FMAContainsAnyKeyword(message, FMASpringBoardMessageKeywords());
    }
    return NO;
}

@interface FMALiveLogStream ()
@property (nonatomic, assign, readwrite) BOOL isActive;
@property (nonatomic, assign, readwrite) uint64_t receivedEventCount;
@property (nonatomic, assign, readwrite) uint64_t droppedEventCount;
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
    // findmydeviced/fmfd provide the push and locate evidence; SpringBoard/runningboardd provide
    // the Find My app foreground/background transitions used by self-open suppression. The
    // daemon's own process is added by the predicate so the liveness probe can be observed.
    return @[@"fmfd", @"findmydeviced", @"findmylocateagent", @"SpringBoard", @"runningboardd"];
}

+ (NSPredicate *)streamPredicateForProcessName:(NSString *)selfName {
    NSMutableArray<NSString *> *clauses = [NSMutableArray arrayWithObject:@"process == %@"];
    for (NSString *name in [self watchedProcessNames]) {
        [clauses addObject:[NSString stringWithFormat:@"process == '%@'", name]];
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
    dispatch_async(self.streamQueue, ^{
        self.shouldRun = NO;
        [self teardownStreamOnQueueNotify:YES];
    });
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
    [store prepareWithCompletionHandler:^(id source, NSError * _Nullable error) {
        dispatch_async(queue, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.shouldRun || strongSelf.streamGeneration != gen) return;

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

            // The watch list names processes only: diagnosticd's server-side stream filter
            // supports pid / process / processImagePath / subsystem / category, and anything
            // message-based is evaluated after the line has already been delivered. The message
            // conditions are applied in the event handler instead (see
            // +isRelevantEventProcess:message:). apsd, locationd and the Find My app are not
            // subscribed: device measurements showed apsd/locationd contributed no relevant
            // lines, and SpringBoard/runningboardd carry the same Find My app lifecycle state.
            // The daemon's own process is included so the self-check and liveness probe work.
            NSString *selfName = NSProcessInfo.processInfo.processName ?: @"FindMyAlertDaemon";
            NSPredicate *predicate = [FMALiveLogStream streamPredicateForProcessName:selfName];
            if ([stream respondsToSelector:@selector(setFilterPredicate:)]) {
                @try {
                    [stream setFilterPredicate:predicate];
                } @catch (NSException *ex) {
                    // Degraded fallback: keep the core Find My daemons only. Self-open state is
                    // then unavailable, but detection of the remote commands still works.
                    NSPredicate *fallback = [NSPredicate predicateWithFormat:
                        @"process == %@ OR process == 'fmfd' OR process == 'findmydeviced' OR process == 'findmylocateagent'",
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
            strongSelf.retryDelay = 2.0;
            // isActive is reported on the first delivered event; a stream that activated but
            // never delivers anything must not show up as healthy.

            if ([stream respondsToSelector:@selector(activate)]) {
                [stream activate];
                [strongSelf scheduleLivenessProbeOnQueueForGeneration:gen];

                // The private live stream can fail to activate silently (for example when diagnosticd
                // rejects the request because com.apple.private.logging.stream is missing). Emit our own
                // os_log event shortly after activation and require the stream to deliver at least one
                // event (the probe itself qualifies) within the startup window; otherwise surface a real
                // error to the App instead of pretending the stream is healthy.
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), queue, ^{
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "FindMyAlert live stream self-check");
                });

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10.0 * NSEC_PER_SEC)), queue, ^{
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen) return;
                    if (innerSelf.receivedEventCount > 0) return;

                    innerSelf.isActive = NO;
                    NSString *msg = @"实时日志流在启动后 10 秒内没有收到任何事件（含自检日志）。"
                                     "最常见的原因是守护进程缺少 com.apple.private.logging.stream 权限，"
                                     "或 diagnosticd 拒绝了实时日志流请求。";
                    if (innerSelf.statusCallback) {
                        innerSelf.statusCallback(NO, msg);
                    }
                });
            }
        });
    }];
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
