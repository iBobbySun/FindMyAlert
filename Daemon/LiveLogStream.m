#import "LiveLogStream.h"
#import <dlfcn.h>
#import <objc/message.h>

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
@property (nonatomic, assign) BOOL shouldRun;
@property (nonatomic, assign) BOOL includeDebugLogs;
@property (nonatomic, assign) NSTimeInterval retryDelay;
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
        [self teardownStreamOnQueue];
    });
}

- (void)restartWithIncludeDebugLogs:(BOOL)includeDebugLogs {
    dispatch_async(self.streamQueue, ^{
        self.includeDebugLogs = includeDebugLogs;
        if (!self.shouldRun) {
            return;
        }
        [self teardownStreamOnQueue];
        self.retryDelay = 2.0;
        [self startStreamOnQueue];
    });
}

- (void)teardownStreamOnQueue {
    if (self.liveStream) {
        if ([self.liveStream respondsToSelector:@selector(invalidate)]) {
            [self.liveStream invalidate];
        }
        self.liveStream = nil;
    }
    self.liveStore = nil;
    self.isActive = NO;
    if (self.statusCallback) {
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
    NSTimeInterval delay = self.retryDelay;
    self.retryDelay = MIN(self.retryDelay * 2.0, 10.0);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), self.streamQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.shouldRun) return;
        [strongSelf startStreamOnQueue];
    });
}

- (void)startStreamOnQueue {
    if (!self.shouldRun) return;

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
        dispatch_async(self.streamQueue, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.shouldRun) return;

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
                [stream setQueue:strongSelf.streamQueue];
            }

            // Simple process-only predicate safe across iOS 15.x
            NSPredicate *predicate = [NSPredicate predicateWithFormat:
                @"process == 'apsd' OR process == 'fmfd' OR process == 'findmydeviced' OR "
                 "process == 'findmylocateagent' OR process == 'findmybeaconingd' OR "
                 "process == 'locationd' OR process == 'FindMy' OR process == 'SpringBoard'"];
            if ([stream respondsToSelector:@selector(setFilterPredicate:)]) {
                [stream setFilterPredicate:predicate];
            }

            [stream setEventHandler:^(id<FMAOSLogEventProxy> event) {
                if (!event || !strongSelf.eventCallback) return;
                NSString *proc = [event respondsToSelector:@selector(process)] ? [event process] : nil;
                if (proc.length == 0) return;
                NSString *sub = [event respondsToSelector:@selector(subsystem)] ? [event subsystem] : nil;
                NSString *cat = [event respondsToSelector:@selector(category)] ? [event category] : nil;
                NSString *msg = [event respondsToSelector:@selector(composedMessage)] ? [event composedMessage] : nil;
                NSDate *dt = [event respondsToSelector:@selector(date)] ? [event date] : nil;
                strongSelf.eventCallback(proc, sub, cat, msg, dt);
            }];

            if ([stream respondsToSelector:@selector(setInvalidationHandler:)]) {
                [stream setInvalidationHandler:^(NSInteger reason, id info) {
                    __strong typeof(weakSelf) innerSelf = weakSelf;
                    if (!innerSelf) return;
                    dispatch_async(innerSelf.streamQueue, ^{
                        if (!innerSelf.shouldRun) return;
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
            }
        });
    }];
}

@end
