#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <os/log.h>
#import <pwd.h>
#import <signal.h>
#import <spawn.h>
#import <string.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>
#import "DetectionEngine.h"
#import "LiveLogStream.h"
#import "Notifier.h"

#ifndef POSIX_SPAWN_SETSID
#define POSIX_SPAWN_SETSID 0x0400
#endif

extern char **environ;

#define FMA_MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT 6
#define FMA_MEMORYSTATUS_CMD_SET_PROCESS_IS_MANAGED 10

typedef int (*FMAMemoryStatusControlFn)(uint32_t command, pid_t pid, uint32_t flags, void *buffer, size_t buffersize);

// Calibration capture: bounded by time (config.captureUntil) and line count. Every delivered
// line of a watched process is recorded together with the engine's verdict, so rules can be
// tuned against real device logs; Tools/ReplayCapture.m replays the file.
static const uint64_t kFMACaptureMaxLines = 20000;
static const NSUInteger kFMACaptureMaxMessageLength = 1000;
static const NSUInteger kFMACaptureBufferFlushBytes = 32 * 1024;
static const NSTimeInterval kFMACaptureBufferFlushIntervalSeconds = 5.0;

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
@property (nonatomic, strong) dispatch_queue_t deliveryQueue;
@property (nonatomic, copy, nullable) NSString *lastStatusKey;
@property (nonatomic, assign) BOOL hasWrittenStatus;
@property (atomic, assign) BOOL captureActive;
@property (nonatomic, assign) uint64_t captureLineCount;
@property (nonatomic, assign) NSTimeInterval captureEndsAt;
/// The captureUntil value already consumed by a capture run, so hitting the line limit does not
/// restart the same capture on the next event.
@property (nonatomic, assign) NSTimeInterval captureHandledUntil;
@property (nonatomic, strong, nullable) NSMutableData *captureBuffer;
@property (nonatomic, assign) NSTimeInterval captureBufferFlushedAt;
/// Test-notify runs as a short-lived process sharing the state directory; it must never
/// overwrite the live daemon's status file.
@property (nonatomic, assign) BOOL suppressesStatusWrites;
@end

static FMADaemonRuntime *gRuntime = nil;
static int gDaemonLockFd = -1;

// The state directory holds notification templates and the recorded events: the app (mobile)
// and the root daemon need it, nothing else should reach it. The daemon may create it first, so
// hand it to mobile and avoid falling back to world-writable permissions if chown fails.
static void FMAEnsureStateDirectory(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFMAStateDir]) {
        [fm createDirectoryAtPath:kFMAStateDir
      withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700}
                            error:nil];
    }
    struct passwd *mobile = getpwnam("mobile");
    uid_t owner = mobile ? mobile->pw_uid : (uid_t)501;
    gid_t group = mobile ? mobile->pw_gid : (gid_t)501;
    if (chown(kFMAStateDir.UTF8String, owner, group) == 0) {
        chmod(kFMAStateDir.UTF8String, 0700);
        return;
    }
    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR,
                     "FindMyAlertDaemon chown(%{public}@, %u, %u) failed: %{public}s",
                     kFMAStateDir, (unsigned)owner, (unsigned)group, strerror(errno));
    chmod(kFMAStateDir.UTF8String, 0755);
}

// Acquire a non-blocking exclusive flock for the daemon lifetime so concurrent starts (for
// example a slow launchd bootstrap racing with a direct spawn) cannot run two instances.
static BOOL FMAAcquireSingleInstanceLock(void) {
    int fd = open(kFMADaemonLockPath.UTF8String, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
    if (fd < 0) {
        os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_ERROR,
                         "FindMyAlertDaemon failed to open lock file %{public}@: %{public}s",
                         kFMADaemonLockPath, strerror(errno));
        return YES; // Best effort: do not refuse to start if the filesystem rejects lock creation.
    }
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        int err = errno;
        close(fd);
        if (err == EWOULDBLOCK || err == EAGAIN) {
            return NO;
        }
        return YES;
    }
    gDaemonLockFd = fd;
    return YES;
}

static void FMASpawnDetachedSystemAlert(const char *execPath, NSString *title, NSString *body) {
    if (!execPath || execPath[0] == '\0') return;
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);
    posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID);

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    char *argv[] = {
        (char *)execPath,
        "--show-alert",
        (char *)(title ?: @"").UTF8String,
        (char *)(body ?: @"").UTF8String,
        NULL
    };
    pid_t childPid = 0;
    posix_spawn(&childPid, execPath, &actions, &attr, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);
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

static NSString *FMAISODateNowFractional(NSDate *date) {
    static NSISO8601DateFormatter *iso = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        iso.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    return [iso stringFromDate:date ?: [NSDate date]];
}

static NSString *FMATruncatedMessage(NSString *message, NSUInteger maxLength) {
    return [FMANotifier truncateString:message maxLength:maxLength];
}

// Reads the header line of an existing capture.jsonl and returns its recorded captureUntil
// timestamp (0 if unavailable). Used on startup so restarting the daemon while a previous
// capture's captureUntil is still in the future never overwrites the existing capture file.
static NSTimeInterval FMAReadExistingCaptureUntil(NSString *path) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return 0;
    NSData *chunk = nil;
    @try {
        chunk = [fh readDataOfLength:8192];
    } @catch (NSException *ex) {
        chunk = nil;
    } @finally {
        [fh closeFile];
    }
    if (chunk.length == 0) return 0;
    const uint8_t *bytes = (const uint8_t *)chunk.bytes;
    NSUInteger lineLen = 0;
    while (lineLen < chunk.length && bytes[lineLen] != '\n') {
        lineLen += 1;
    }
    if (lineLen == 0) return 0;
    NSData *firstLine = [chunk subdataWithRange:NSMakeRange(0, lineLen)];
    id parsed = [NSJSONSerialization JSONObjectWithData:firstLine options:0 error:nil];
    if (![parsed isKindOfClass:[NSDictionary class]]) return 0;
    NSDictionary *header = (NSDictionary *)parsed;
    if (![header[@"type"] isEqualToString:@"header"]) return 0;
    id untilVal = header[@"captureUntil"];
    if ([untilVal isKindOfClass:[NSNumber class]]) {
        NSTimeInterval v = [(NSNumber *)untilVal doubleValue];
        return v > 0 ? v : 0;
    }
    return 0;
}

static NSString *FMABundleVersion(void) {
    NSString *version = [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"];
    return version.length > 0 ? version : @"";
}

@implementation FMADaemonRuntime

- (instancetype)init {
    self = [super init];
    if (self) {
        _startedAt = [NSDate date];
        _lastError = @"";
        _lastDeliveryResult = @"";
        _stateQueue = dispatch_queue_create("com.findmyalert.daemon.state", DISPATCH_QUEUE_SERIAL);
        _deliveryQueue = dispatch_queue_create("com.findmyalert.daemon.delivery", DISPATCH_QUEUE_SERIAL);
        FMAConfig *cfg = [FMAConfig loadFromFile:kFMAConfigPath];
        _engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
        _captureHandledUntil = FMAReadExistingCaptureUntil(kFMACapturePath);
    }
    return self;
}

- (void)writePidFile {
    NSString *pidStr = [NSString stringWithFormat:@"%d\n", getpid()];
    [pidStr writeToFile:kFMADaemonPidPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    chmod(kFMADaemonPidPath.UTF8String, 0644);
}

- (void)removePidFile {
    [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonPidPath error:nil];
}

- (NSString *)streamStateString {
    if (self.streamActive) return @"receiving";
    return self.lastError.length > 0 ? @"error" : @"connecting";
}

- (void)writeStatusSnapshotOnQueue {
    if (self.suppressesStatusWrites) return;
    NSString *streamState = [self streamStateString];
    // Skip the write when nothing observable has changed: the heartbeat used to rewrite the
    // same JSON every 15 seconds even when the daemon was idle.
    NSString *statusKey = [NSString stringWithFormat:@"%d|%llu|%llu|%llu|%@|%@|%@|%d|%llu",
                           self.streamActive,
                           (unsigned long long)self.eventsProcessed,
                           (unsigned long long)self.alertsTriggered,
                           (unsigned long long)self.logStream.droppedEventCount,
                           self.lastError ?: @"",
                           self.lastDeliveryResult ?: @"",
                           streamState,
                           self.captureActive,
                           (unsigned long long)self.captureLineCount];
    if (self.hasWrittenStatus && [statusKey isEqualToString:self.lastStatusKey]) {
        return;
    }
    self.hasWrittenStatus = YES;
    self.lastStatusKey = statusKey;

    NSDictionary *status = @{
        @"pid": @(getpid()),
        @"startedAt": FMAISODateNow(self.startedAt),
        @"updatedAt": FMAISODateNow([NSDate date]),
        @"streamActive": @(self.streamActive),
        @"streamState": streamState,
        @"captureActive": @(self.captureActive),
        @"captureLines": @(self.captureLineCount),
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
        chmod(kFMADaemonStatusPath.UTF8String, 0644);
    }
}

- (void)writeStatusSnapshot {
    dispatch_async(self.stateQueue, ^{
        [self writeStatusSnapshotOnQueue];
    });
}

- (void)performPeriodicMaintenance {
    dispatch_async(self.stateQueue, ^{
        [self updateCaptureStateOnQueue];
        [self flushCaptureBufferOnQueue];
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
        [self updateCaptureStateOnQueue];
        [self writeStatusSnapshotOnQueue];
    });
}

- (void)clearRawLogs {
    dispatch_async(self.stateQueue, ^{
        [FMANotifier clearRawLogsOnDisk];
    });
}

- (NSDictionary *)sendTestNotificationOnQueueWithDetachedAlertExecPath:(nullable const char *)detachedAlertExecPath {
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
    BOOL detachAlert = (detachedAlertExecPath != NULL && cfg.systemAlertFallback);
    NSDictionary *res = [FMANotifier deliverNotificationWithTitle:title
                                                         subtitle:subtitle
                                                             body:body
                                                           config:cfg
                                              suppressSystemAlert:detachAlert];
    if (detachAlert) {
        // Short-lived --test-notify processes exit immediately after printing JSON, which would
        // tear down an in-process async CFUserNotificationDisplayAlert before SpringBoard shows it.
        FMASpawnDetachedSystemAlert(detachedAlertExecPath, title, body);
    }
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

- (NSDictionary *)sendTestNotificationNowWithExecPath:(nullable const char *)execPath {
    __block NSDictionary *out = nil;
    dispatch_sync(self.stateQueue, ^{
        out = [self sendTestNotificationOnQueueWithDetachedAlertExecPath:execPath];
    });
    return out ?: @{};
}

- (void)sendTestNotificationAsync {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.stateQueue, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        FMAConfig *cfg = [FMAConfig loadFromFile:kFMAConfigPath];
        strongSelf.engine.config = cfg;
        NSString *title = nil;
        NSString *subtitle = nil;
        NSString *body = nil;
        NSDate *now = [NSDate date];
        [strongSelf.engine renderNotificationForType:kFMATrackTypeFriends
                                             process:@"fmfd"
                                              detail:@"测试通知（模拟好友查找位置请求）"
                                           timestamp:now
                                            outTitle:&title
                                         outSubtitle:&subtitle
                                             outBody:&body];
        dispatch_async(strongSelf.deliveryQueue, ^{
            NSDictionary *res = [FMANotifier deliverNotificationWithTitle:title
                                                                 subtitle:subtitle
                                                                     body:body
                                                                   config:cfg];
            NSString *deliveryText = [res[@"success"] boolValue]
                ? @"ok"
                : (res[@"error"] ?: @"error");
            dispatch_async(strongSelf.stateQueue, ^{
                strongSelf.lastDeliveryResult = deliveryText;
                [strongSelf writeStatusSnapshotOnQueue];
            });
        });
    });
}

#pragma mark - Calibration capture

- (NSData *)captureJSONLineForRecord:(NSDictionary *)record {
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:record options:0 error:&err];
    if (err || !json) return nil;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    return line;
}

- (void)captureWriteDataOnQueue:(NSData *)data {
    if (data.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:kFMACapturePath]) {
        [fm createFileAtPath:kFMACapturePath contents:data attributes:nil];
        chmod(kFMACapturePath.UTF8String, 0644);
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:kFMACapturePath];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (NSException *ex) {
        // Best effort: capture must never take the daemon down.
    } @finally {
        [fh closeFile];
    }
    chmod(kFMACapturePath.UTF8String, 0644);
}

- (void)updateCaptureStateOnQueue {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSTimeInterval endsAt = self.engine.config.captureUntil;
    if (!self.captureActive) {
        BOOL alreadyHandled = (self.captureHandledUntil > 0 && fabs(endsAt - self.captureHandledUntil) < 0.5);
        if (endsAt > now && !alreadyHandled) {
            [self startCaptureOnQueueWithEndsAt:endsAt];
        }
        return;
    }
    if (endsAt <= now) {
        [self stopCaptureOnQueueWithReason:(endsAt > 0 ? @"deadline" : @"stopped")];
        return;
    }
    if (self.captureLineCount >= kFMACaptureMaxLines) {
        [self stopCaptureOnQueueWithReason:@"line-limit"];
    }
}

- (void)startCaptureOnQueueWithEndsAt:(NSTimeInterval)endsAt {
    self.captureActive = YES;
    self.captureEndsAt = endsAt;
    self.captureHandledUntil = endsAt;
    self.captureLineCount = 0;
    self.captureBuffer = [NSMutableData data];
    self.captureBufferFlushedAt = [[NSDate date] timeIntervalSince1970];

    NSDictionary *header = @{
        @"type": @"header",
        @"createdAt": FMAISODateNowFractional([NSDate date]),
        @"version": FMABundleVersion(),
        @"captureUntil": @(endsAt),
        @"config": [self.engine.config toDictionary]
    };
    NSData *line = [self captureJSONLineForRecord:header];
    if (line) {
        [line writeToFile:kFMACapturePath atomically:YES];
        chmod(kFMACapturePath.UTF8String, 0644);
    }
    [self writeStatusSnapshotOnQueue];
}

- (void)stopCaptureOnQueueWithReason:(NSString *)reason {
    if (!self.captureActive) return;
    [self flushCaptureBufferOnQueue];

    NSDictionary *footer = @{
        @"type": @"footer",
        @"reason": reason ?: @"",
        @"lines": @(self.captureLineCount),
        @"endedAt": FMAISODateNowFractional([NSDate date])
    };
    NSData *line = [self captureJSONLineForRecord:footer];
    if (line) {
        [self captureWriteDataOnQueue:line];
    }
    self.captureActive = NO;
    self.captureBuffer = nil;
    [self writeStatusSnapshotOnQueue];
}

- (void)appendCaptureRecordOnQueue:(NSDictionary *)record {
    if (!self.captureActive) return;
    NSData *line = [self captureJSONLineForRecord:record];
    if (!line) return;
    if (!self.captureBuffer) {
        self.captureBuffer = [NSMutableData data];
    }
    [self.captureBuffer appendData:line];
    self.captureLineCount += 1;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.captureBuffer.length >= kFMACaptureBufferFlushBytes ||
        now - self.captureBufferFlushedAt >= kFMACaptureBufferFlushIntervalSeconds) {
        [self flushCaptureBufferOnQueue];
    }
}

- (void)flushCaptureBufferOnQueue {
    if (self.captureBuffer.length == 0) return;
    NSData *data = self.captureBuffer;
    self.captureBuffer = [NSMutableData data];
    self.captureBufferFlushedAt = [[NSDate date] timeIntervalSince1970];
    [self captureWriteDataOnQueue:data];
}

- (void)captureEventOnQueueWithProcess:(NSString *)process
                             subsystem:(NSString *)subsystem
                              category:(NSString *)category
                               message:(NSString *)message
                             timestamp:(NSDate *)timestamp
                              relevant:(BOOL)relevant
                                result:(FMADetectionResult *)result {
    if (!self.captureActive) return;
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    record[@"type"] = @"event";
    record[@"timestamp"] = FMAISODateNowFractional(timestamp);
    record[@"process"] = process ?: @"";
    record[@"subsystem"] = subsystem ?: @"";
    record[@"category"] = category ?: @"";
    record[@"message"] = FMATruncatedMessage(message, kFMACaptureMaxMessageLength);
    record[@"relevant"] = @(relevant);
    if (!relevant) {
        record[@"verdict"] = @"filtered";
    } else if (result) {
        record[@"verdict"] = result.verdict.length > 0
            ? result.verdict
            : (result.triggered ? @"triggered" : @"no-trigger");
        record[@"trackType"] = result.trackType ?: kFMATrackTypeGeneric;
        record[@"confidence"] = result.confidence ?: @"";
        record[@"summary"] = result.summary ?: @"";
    } else {
        NSString *reason = self.engine.lastDropReason;
        record[@"verdict"] = reason.length > 0 ? reason : @"dropped";
    }
    [self appendCaptureRecordOnQueue:record];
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
            [strongSelf updateCaptureStateOnQueue];
            strongSelf.eventsProcessed += 1;
            strongSelf.lastEventAt = [NSDate date];
            FMADetectionResult *result = [strongSelf.engine processLogEventWithProcess:process
                                                                             subsystem:subsystem
                                                                              category:category
                                                                               message:message
                                                                             timestamp:timestamp];
            [strongSelf captureEventOnQueueWithProcess:process
                                             subsystem:subsystem
                                              category:category
                                               message:message
                                             timestamp:timestamp
                                              relevant:YES
                                                result:result];
            if (!result) return;

            // Diagnostic evidence lines copy raw system log content into the unified log and
            // reveal the daemon's presence, so they are only emitted in the opt-in debug mode.
            BOOL includeDebugLogs = strongSelf.engine.config.includeDebugLogs;
            if (includeDebugLogs &&
                ([process isEqualToString:@"findmydeviced"] || [process isEqualToString:@"fmfd"]) &&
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
                if (includeDebugLogs) {
                    os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT,
                                     "FindMyAlert alert type=%{public}@ process=%{public}@ subsystem=%{public}@ category=%{public}@ message=%{public}@",
                                     result.trackType, result.process, subsystem ?: @"", category ?: @"", message ?: @"");
                }
                NSString *title = nil;
                NSString *subtitle = nil;
                NSString *body = nil;
                FMAConfig *deliveryConfig = strongSelf.engine.config;
                [strongSelf.engine renderNotificationForType:result.trackType
                                                     process:result.process
                                                      detail:result.summary
                                                   timestamp:result.timestamp
                                                    outTitle:&title
                                                 outSubtitle:&subtitle
                                                     outBody:&body];

                // Notification delivery waits up to 2.5 s for UserNotifications; run it on
                // deliveryQueue so stateQueue stays responsive for incoming events, capture
                // flushes, and config reloads.
                dispatch_async(strongSelf.deliveryQueue, ^{
                    NSDictionary *delivery = [FMANotifier deliverNotificationWithTitle:title
                                                                              subtitle:subtitle
                                                                                  body:body
                                                                                config:deliveryConfig];
                    BOOL delivered = [delivery[@"success"] boolValue];
                    [FMANotifier appendEventRecord:result
                                    deliveredTitle:title
                                 deliveredSubtitle:subtitle
                                     deliveredBody:body
                                    deliveryResult:delivery];

                    NSString *deliveryText = delivered
                        ? @"ok"
                        : (delivery[@"error"] ?: @"error");
                    dispatch_async(strongSelf.stateQueue, ^{
                        // A failed delivery must not hold the cooldown / remote-command dedupe:
                        // the next retried locate command should be allowed to notify.
                        [strongSelf.engine noteDeliveryResult:delivered forResult:result];
                        strongSelf.lastDeliveryResult = deliveryText;
                        [strongSelf writeStatusSnapshotOnQueue];
                    });
                });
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

    // Capture also the lines the relevance filter drops. The cheap captureActive check runs on
    // the stream queue so nothing is queued while no capture is active.
    self.logStream.rawEventCallback = ^(NSString *process, NSString *subsystem, NSString *category, NSString *message, NSDate *timestamp, BOOL relevant) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.captureActive) return;
        dispatch_async(strongSelf.stateQueue, ^{
            [strongSelf updateCaptureStateOnQueue];
            if (!strongSelf.captureActive || relevant) return;
            [strongSelf captureEventOnQueueWithProcess:process
                                             subsystem:subsystem
                                              category:category
                                               message:message
                                             timestamp:timestamp
                                              relevant:NO
                                                result:nil];
        });
    };

    // Apply an already-configured captureUntil immediately on startup so filtered lines are
    // captured from the very first event instead of waiting for a relevant event or heartbeat.
    dispatch_sync(self.stateQueue, ^{
        [self updateCaptureStateOnQueue];
    });

    [self.logStream start];
}

- (void)stop {
    // Stop the live stream synchronously before draining queues so no in-flight stream callback
    // can enqueue more events, then wait for any in-flight delivery and event persistence to
    // finish before flushing capture/raw logs and removing daemon.status.json.
    [self.logStream stop];
    dispatch_sync(self.stateQueue, ^{});
    dispatch_sync(self.deliveryQueue, ^{});
    dispatch_sync(self.stateQueue, ^{
        self.suppressesStatusWrites = YES;
        [self stopCaptureOnQueueWithReason:@"shutdown"];
        [FMANotifier flushRawLogs];
    });
    [self removePidFile];
    // A graceful stop leaves no live daemon behind; remove the status file so the App does not
    // keep showing stale snapshot fields (stream state, captureActive) for a dead process.
    [[NSFileManager defaultManager] removeItemAtPath:kFMADaemonStatusPath error:nil];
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
    } else if ([notifName isEqualToString:kFMADarwinClearRawLogs]) {
        [gRuntime clearRawLogs];
    }
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        if (argc > 1 && strcmp(argv[1], "--show-alert") == 0) {
            NSString *title = (argc > 2) ? [NSString stringWithUTF8String:argv[2]] : @"";
            NSString *body = (argc > 3) ? [NSString stringWithUTF8String:argv[3]] : @"";
            [FMANotifier showSystemAlertFallbackSyncTitle:title ?: @"" body:body ?: @""];
            return 0;
        }

        FMAEnsureStateDirectory();

        if (argc > 1 && strcmp(argv[1], "--test-notify") == 0) {
            FMADaemonRuntime *rt = [[FMADaemonRuntime alloc] init];
            // This process exits immediately after printing the result; writing the shared
            // status snapshot would overwrite the live daemon's PID/stream state with our own.
            rt.suppressesStatusWrites = YES;
            NSDictionary *out = [rt sendTestNotificationNowWithExecPath:argv[0]];
            NSData *json = [NSJSONSerialization dataWithJSONObject:out options:0 error:nil];
            if (json) {
                NSString *str = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
                printf("%s\n", str.UTF8String);
            }
            return 0;
        }

        if (!FMAAcquireSingleInstanceLock()) {
            os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT,
                             "FindMyAlertDaemon already running; exiting duplicate instance pid=%d", getpid());
            // Exit 0 so launchd (KeepAlive SuccessfulExit=false) does not respawn the duplicate.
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
            CFNotificationCenterAddObserver(darwin,
                                            NULL,
                                            FMADarwinNotificationCallback,
                                            (__bridge CFStringRef)kFMADarwinClearRawLogs,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        // Periodic heartbeat & log/event trim every 60s (serialized on stateQueue). The trims
        // only stat the files now, and the status write is skipped when nothing has changed.
        dispatch_source_t heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
        dispatch_source_set_timer(heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC), 60 * NSEC_PER_SEC, 5 * NSEC_PER_SEC);
        dispatch_source_set_event_handler(heartbeatTimer, ^{
            [gRuntime performPeriodicMaintenance];
        });
        dispatch_resume(heartbeatTimer);

        // Graceful shutdown on SIGTERM / SIGINT
        signal(SIGTERM, SIG_IGN);
        signal(SIGINT, SIG_IGN);
        dispatch_source_t sigtermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigtermSrc, ^{
            dispatch_source_cancel(heartbeatTimer);
            [gRuntime stop];
            exit(0);
        });
        dispatch_resume(sigtermSrc);

        dispatch_source_t sigintSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGINT, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigintSrc, ^{
            dispatch_source_cancel(heartbeatTimer);
            [gRuntime stop];
            exit(0);
        });
        dispatch_resume(sigintSrc);

        [gRuntime start];
        [[NSRunLoop mainRunLoop] run];
    }
    return 0;
}
