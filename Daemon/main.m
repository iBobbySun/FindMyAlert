#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <os/log.h>
#import <signal.h>
#import <sys/stat.h>
#import <unistd.h>
#import "DetectionEngine.h"
#import "LiveLogStream.h"
#import "Notifier.h"

#define FMA_MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT 6
#define FMA_MEMORYSTATUS_CMD_SET_PROCESS_IS_MANAGED 10

typedef int (*FMAMemoryStatusControlFn)(uint32_t command, pid_t pid, uint32_t flags, void *buffer, size_t buffersize);

@interface FMADaemonRuntime : NSObject
@property (nonatomic, strong) FMADetectionEngine *engine;
@property (nonatomic, strong) FMALiveLogStream *logStream;
@property (nonatomic, strong) NSDate *startedAt;
@property (nonatomic, assign) BOOL streamActive;
@property (nonatomic, assign) uint64_t eventsProcessed;
@property (nonatomic, assign) uint64_t alertsTriggered;
@property (nonatomic, copy) NSString *lastError;
@property (nonatomic, copy) NSString *lastDeliveryResult;
@property (nonatomic, strong, nullable) NSDate *lastEventAt;
@property (nonatomic, strong) dispatch_queue_t stateQueue;
@end

static FMADaemonRuntime *gRuntime = nil;

static void FMAEnsureStateDirectory(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFMAStateDir]) {
        [fm createDirectoryAtPath:kFMAStateDir
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0777}
                            error:nil];
    }
    chmod(kFMAStateDir.UTF8String, 0777);
}

static void FMARaiseJetsamPriority(void) {
    FMAMemoryStatusControlFn fn = (FMAMemoryStatusControlFn)dlsym(RTLD_DEFAULT, "memorystatus_control");
    if (!fn) return;
    // Best-effort: mark unmanaged or raise memory limit to 64MB
    fn(FMA_MEMORYSTATUS_CMD_SET_PROCESS_IS_MANAGED, getpid(), 0, NULL, 0);
    fn(FMA_MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT, getpid(), 64, NULL, 0);
}

static NSString *FMAISODateNow(NSDate *date) {
    static NSISO8601DateFormatter *iso = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        iso.formatOptions = NSISO8601DateFormatWithInternetDateTime;
    });
    return [iso stringFromDate:date ?: [NSDate date]];
}

@implementation FMADaemonRuntime

- (instancetype)init {
    self = [super init];
    if (self) {
        _startedAt = [NSDate date];
        _lastError = @"";
        _lastDeliveryResult = @"";
        _stateQueue = dispatch_queue_create("com.findmyalert.daemon.state", DISPATCH_QUEUE_SERIAL);
        FMAConfig *cfg = [FMAConfig loadFromFile:kFMAConfigPath];
        _engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    }
    return self;
}

- (void)writePidFile {
    NSString *pidStr = [NSString stringWithFormat:@"%d\n", getpid()];
    [pidStr writeToFile:kFMADaemonPidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(kFMADaemonPidPath.UTF8String, 0666);
}

- (void)removePidFile {
    [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonPidPath error:nil];
}

- (void)writeStatusSnapshotOnQueue {
    NSDictionary *status = @{
        @"pid": @(getpid()),
        @"startedAt": FMAISODateNow(self.startedAt),
        @"updatedAt": FMAISODateNow([NSDate date]),
        @"streamActive": @(self.streamActive),
        @"eventsProcessed": @(self.eventsProcessed),
        @"alertsTriggered": @(self.alertsTriggered),
        @"droppedEvents": @(self.logStream.droppedEventCount),
        @"lastEventAt": self.lastEventAt ? FMAISODateNow(self.lastEventAt) : @"",
        @"lastError": self.lastError ?: @"",
        @"lastDeliveryResult": self.lastDeliveryResult ?: @""
    };
    NSData *data = [NSJSONSerialization dataWithJSONObject:status options:NSJSONWritingPrettyPrinted error:nil];
    if (data) {
        [data writeToFile:kFMADaemonStatusPath atomically:YES];
        chmod(kFMADaemonStatusPath.UTF8String, 0666);
    }
}

- (void)writeStatusSnapshot {
    dispatch_async(self.stateQueue, ^{
        [self writeStatusSnapshotOnQueue];
    });
}

- (void)performPeriodicMaintenance {
    dispatch_async(self.stateQueue, ^{
        [self writeStatusSnapshotOnQueue];
        [FMANotifier trimRawLogsIfNeeded];
        [FMANotifier trimEventsIfNeeded];
        [FMANotifier trimDaemonLogIfNeeded];
    });
}

- (void)reloadConfig {
    dispatch_async(self.stateQueue, ^{
        BOOL prevDebug = self.engine.config.includeDebugLogs;
        FMAConfig *newCfg = [FMAConfig loadFromFile:kFMAConfigPath];
        self.engine.config = newCfg;
        if (prevDebug != newCfg.includeDebugLogs) {
            [self.logStream restartWithIncludeDebugLogs:newCfg.includeDebugLogs];
        }
        [self writeStatusSnapshotOnQueue];
    });
}

- (NSDictionary *)sendTestNotificationOnQueue {
    FMAConfig *cfg = [FMAConfig loadFromFile:kFMAConfigPath];
    self.engine.config = cfg;
    NSString *title = nil;
    NSString *subtitle = nil;
    NSString *body = nil;
    NSDate *now = [NSDate date];
    [self.engine renderNotificationForType:kFMATrackTypeFriends
                                   process:@"fmfd"
                                    detail:@"测试通知（模拟好友查找位置请求）"
                                 timestamp:now
                                  outTitle:&title
                               outSubtitle:&subtitle
                                   outBody:&body];
    NSDictionary *res = [FMANotifier deliverNotificationWithTitle:title
                                                         subtitle:subtitle
                                                             body:body
                                                           config:cfg];
    self.lastDeliveryResult = [res[@"success"] boolValue]
        ? @"ok"
        : (res[@"error"] ?: @"error");
    [self writeStatusSnapshotOnQueue];
    return @{
        @"title": title ?: @"",
        @"subtitle": subtitle ?: @"",
        @"body": body ?: @"",
        @"delivery": res
    };
}

- (NSDictionary *)sendTestNotificationNow {
    __block NSDictionary *out = nil;
    dispatch_sync(self.stateQueue, ^{
        out = [self sendTestNotificationOnQueue];
    });
    return out ?: @{};
}

- (void)sendTestNotificationAsync {
    dispatch_async(self.stateQueue, ^{
        [self sendTestNotificationOnQueue];
    });
}

- (void)start {
    [self writePidFile];
    [self writeStatusSnapshot];
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT, "FindMyAlertDaemon started pid=%d", getpid());

    __weak typeof(self) weakSelf = self;
    self.logStream = [[FMALiveLogStream alloc] initWithIncludeDebugLogs:self.engine.config.includeDebugLogs
                                                          eventCallback:^(NSString *process,
                                                                          NSString * _Nullable subsystem,
                                                                          NSString * _Nullable category,
                                                                          NSString * _Nullable message,
                                                                          NSDate * _Nullable timestamp) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;

        dispatch_async(strongSelf.stateQueue, ^{
            strongSelf.eventsProcessed += 1;
            strongSelf.lastEventAt = [NSDate date];
            FMADetectionResult *result = [strongSelf.engine processLogEventWithProcess:process
                                                                             subsystem:subsystem
                                                                              category:category
                                                                               message:message
                                                                             timestamp:timestamp];
            if (!result) return;

            if (([process isEqualToString:@"findmydeviced"] || [process isEqualToString:@"fmfd"]) &&
                ([message containsString:@"Received APS message"] ||
                 [message containsString:@"Received Location Command Push"] ||
                 [message containsString:@"startLocationMonitoring"])) {
                os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT,
                                 "FindMyAlert evidence process=%{public}@ category=%{public}@ message=%{public}@",
                                 process, category ?: @"", message ?: @"");
            }

            if (result.isRelevantRawLog) {
                [FMANotifier appendRawLogProcess:process
                                       subsystem:subsystem
                                        category:category
                                         message:message
                                       timestamp:timestamp];
            }

            if (result.triggered) {
                strongSelf.alertsTriggered += 1;
                os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT,
                                 "FindMyAlert alert type=%{public}@ process=%{public}@ subsystem=%{public}@ category=%{public}@ message=%{public}@",
                                 result.trackType, result.process, subsystem ?: @"", category ?: @"", message ?: @"");
                NSString *title = nil;
                NSString *subtitle = nil;
                NSString *body = nil;
                [strongSelf.engine renderNotificationForType:result.trackType
                                                     process:result.process
                                                      detail:result.summary
                                                   timestamp:result.timestamp
                                                    outTitle:&title
                                                 outSubtitle:&subtitle
                                                     outBody:&body];

                NSDictionary *delivery = [FMANotifier deliverNotificationWithTitle:title
                                                                          subtitle:subtitle
                                                                              body:body
                                                                            config:strongSelf.engine.config];
                strongSelf.lastDeliveryResult = [delivery[@"success"] boolValue]
                    ? @"ok"
                    : (delivery[@"error"] ?: @"error");

                [FMANotifier appendEventRecord:result
                                  deliveredTitle:title
                               deliveredSubtitle:subtitle
                                   deliveredBody:body
                                  deliveryResult:delivery];
                [strongSelf writeStatusSnapshotOnQueue];
            }
        });
    } statusCallback:^(BOOL active, NSString * _Nullable errorMessage) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        dispatch_async(strongSelf.stateQueue, ^{
            strongSelf.streamActive = active;
            strongSelf.lastError = errorMessage ?: @"";
            [strongSelf writeStatusSnapshotOnQueue];
        });
    }];

    [self.logStream start];
}

- (void)stop {
    [self.logStream stop];
    [self removePidFile];
}

@end

static void FMADarwinNotificationCallback(CFNotificationCenterRef center,
                                          void *observer,
                                          CFNotificationName name,
                                          const void *object,
                                          CFDictionaryRef userInfo) {
    NSString *notifName = (__bridge NSString *)name;
    if ([notifName isEqualToString:kFMADarwinConfigChanged]) {
        [gRuntime reloadConfig];
    } else if ([notifName isEqualToString:kFMADarwinTestNotify]) {
        [gRuntime sendTestNotificationAsync];
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        FMAEnsureStateDirectory();

        if (argc > 1 && strcmp(argv[1], "--test-notify") == 0) {
            FMADaemonRuntime *rt = [[FMADaemonRuntime alloc] init];
            NSDictionary *out = [rt sendTestNotificationNow];
            NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
            if (json) {
                NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                printf("%s\n", str.UTF8String);
            }
            return 0;
        }

        FMARaiseJetsamPriority();
        gRuntime = [[FMADaemonRuntime alloc] init];

        // Listen for Darwin notifications from App / RootHelper
        CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
        if (darwin) {
            CFNotificationCenterAddObserver(darwin,
                                            NULL,
                                            FMADarwinNotificationCallback,
                                            (__bridge CFStringRef)kFMADarwinConfigChanged,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
            CFNotificationCenterAddObserver(darwin,
                                            NULL,
                                            FMADarwinNotificationCallback,
                                            (__bridge CFStringRef)kFMADarwinTestNotify,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        // Graceful shutdown on SIGTERM / SIGINT
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigtermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigtermSrc, ^{
            [gRuntime stop];
            exit(0);
        });
        dispatch_resume(sigtermSrc);

        dispatch_source_t sigintSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigintSrc, ^{
            [gRuntime stop];
            exit(0);
        });
        dispatch_resume(sigintSrc);

        // Periodic heartbeat & log/event trim every 15s (serialized on stateQueue)
        dispatch_source_t heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC), 15 * NSEC_PER_SEC, 2 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(heartbeatTimer, ^{
            [gRuntime performPeriodicMaintenance];
        });
        dispatch_resume(heartbeatTimer);

        [gRuntime start];
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
