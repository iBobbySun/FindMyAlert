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

            // Narrow high-volume daemons (SpringBoard, locationd, apsd, runningboardd) at kernel/predicate level.
            // The daemon's own process is included so the startup self-check log below can be observed.
            NSString *selfName = NSProcessInfo.processInfo.processName ?: @"FindMyAlertDaemon";
            NSPredicate *predicate = [NSPredicate predicateWithFormat:
                @"process == %@ OR process == 'fmfd' OR process == 'findmydeviced' OR process == 'findmylocateagent' OR process == 'FindMy' OR "
                 "(process == 'apsd' AND (eventMessage CONTAINS[c] 'fmip' OR eventMessage CONTAINS[c] 'fmf' OR eventMessage CONTAINS[c] 'findmy' OR eventMessage CONTAINS[c] 'fmd')) OR "
                 "(process == 'locationd' AND (eventMessage CONTAINS[c] 'fmfd' OR eventMessage CONTAINS[c] 'findmydeviced' OR eventMessage CONTAINS[c] 'findmylocateagent')) OR "
                 "((process == 'SpringBoard' OR process == 'runningboardd') AND eventMessage CONTAINS[c] 'com.apple.findmy')",
                 selfName];
            if ([stream respondsToSelector:@selector(setFilterPredicate:)]) {
                @try {
                    [stream setFilterPredicate:predicate];
                } @catch (NSException *ex) {
                    NSPredicate *fallback = [NSPredicate predicateWithFormat:
                        @"process == %@ OR process == 'fmfd' OR process == 'findmydeviced' OR process == 'findmylocateagent' OR process == 'FindMy' OR process == 'apsd'",
                        selfName];
                    @try {
                        [stream setFilterPredicate:fallback];
                    } @catch (NSException *ignored) {}
                }
            }

            [stream setEventHandler:^(id<FMAOSLogEventProxy> event) {
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || !innerSelf.shouldRun || innerSelf.streamGeneration != gen || !event || !innerSelf.eventCallback) return;

                // Any delivered event proves the live stream is actually working.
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
                    NSString *sub = [event subsystem];
                    NSString *cat = [event category];
                    NSString *msg = [event composedMessage];
                    NSDate *dt = [event date];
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
            strongSelf.isActive = YES;
            strongSelf.retryDelay = 2.0;
            if (strongSelf.statusCallback) {
                strongSelf.statusCallback(YES, nil);
            }

            if ([stream respondsToSelector:@selector(activate)]) {
                [stream activate];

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

@end
