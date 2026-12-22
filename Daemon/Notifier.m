#import "Notifier.h"
#import <UserNotifications/UserNotifications.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

@interface UNUserNotificationCenter (FMAPrivate)
- (instancetype)initWithBundleIdentifier:(NSString *)bundleIdentifier;
@end

typedef SInt32 (*FMACFUserNotificationDisplayAlertFn)(
    CFTimeInterval timeout,
    CFOptionFlags flags,
    CFURLRef iconURL,
    CFURLRef soundURL,
    CFURLRef localizationURL,
    CFStringRef alertHeader,
    CFStringRef alertMessage,
    CFStringRef defaultButtonTitle,
    CFStringRef alternateButtonTitle,
    CFStringRef otherButtonTitle,
    CFOptionFlags *responseFlags);

static NSString *FMAISODateString(NSDate *date) {
    static NSISO8601DateFormatter *iso = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iso = [[NSISO8601DateFormatter alloc] init];
        iso.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    @synchronized (iso) {
        return [iso stringFromDate:date ?: [NSDate date]];
    }
}

static id FMAEventsIOLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSObject alloc] init];
    });
    return lock;
}

static id FMARawLogIOLock(void) {
    static NSObject *lock = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lock = [[NSObject alloc] init];
    });
    return lock;
}

static dispatch_queue_t FMARawLogFlushQueue(void) {
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.findmyalert.notifier.rawFlush", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static void FMAEnsureFileAppReadable(NSString *path) {
    chmod(path.UTF8String, 0644);
}

static void FMAAppendData(NSString *path, NSData *data) {
    if (data.length == 0) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:data attributes:nil];
        FMAEnsureFileAppReadable(path);
        return;
    }

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (NSException *ex) {
        // Best-effort log/event persistence; never crash daemon on write failure
    } @finally {
        [fh closeFile];
    }
    FMAEnsureFileAppReadable(path);
}

static void FMAAppendJSONLine(NSString *path, NSDictionary *dict) {
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (err || !jsonData) return;

    NSMutableData *line = [jsonData mutableCopy];
    [line appendBytes:"\n" length:1];
    FMAAppendData(path, line);
}

// Raw log lines are buffered and written in batches. The file is diagnostics only, and the old
// per-line open / seek / write / chmod cost far more than serializing the line itself.
// Lock order is always FMARawLogIOLock() -> @synchronized([FMANotifier class]).
static NSMutableArray<NSData *> *gFMARawLogBuffer = nil; // guarded by @synchronized([FMANotifier class])
static NSDate *gFMARawLogFlushTime = nil;
static dispatch_source_t gFMARawLogFlushTimer = nil; // guarded by @synchronized([FMANotifier class])
static NSString *gFMAStateDirOverride = nil; // guarded by @synchronized([FMANotifier class])
static const NSUInteger kFMARawLogFlushBatchSize = 32;
static const NSTimeInterval kFMADefaultRawLogFlushIntervalSeconds = 5.0;
static NSTimeInterval gFMARawLogFlushIntervalSeconds = 5.0;

static NSString *FMAEffectivePath(NSString *defaultPath, NSString *filename) {
    NSString *overrideDir = nil;
    @synchronized ([FMANotifier class]) {
        overrideDir = gFMAStateDirOverride;
    }
    if (overrideDir.length > 0) {
        return [overrideDir stringByAppendingPathComponent:filename];
    }
    return defaultPath;
}

static NSString *FMAEventsPath(void) {
    return FMAEffectivePath(kFMAEventsPath, @"events.jsonl");
}

static NSString *FMARawLogsPath(void) {
    return FMAEffectivePath(kFMARawLogsPath, @"raw.jsonl");
}

static NSString *FMADaemonLogPath(void) {
    return FMAEffectivePath(kFMADaemonLogPath, @"daemon.log");
}

static void FMACancelRawLogFlushTimerLocked(void) {
    if (gFMARawLogFlushTimer) {
        dispatch_source_cancel(gFMARawLogFlushTimer);
        gFMARawLogFlushTimer = nil;
    }
}

static void FMAArmRawLogFlushTimerLocked(void) {
    if (gFMARawLogFlushTimer) return;
    NSTimeInterval interval = gFMARawLogFlushIntervalSeconds > 0
        ? gFMARawLogFlushIntervalSeconds
        : kFMADefaultRawLogFlushIntervalSeconds;
    uint64_t leewayNs = (uint64_t)(MIN(0.5, interval * 0.2) * NSEC_PER_SEC);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, FMARawLogFlushQueue());
    dispatch_time_t fireAt = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC));
    dispatch_source_set_timer(timer, fireAt, DISPATCH_TIME_FOREVER, leewayNs);
    dispatch_source_set_event_handler(timer, ^{
        [FMANotifier flushRawLogs];
    });
    gFMARawLogFlushTimer = timer;
    dispatch_resume(timer);
}

// Trimming is size based so the common heartbeat path costs one stat instead of reading and
// splitting the whole file. The kept tail starts at a line boundary so the app never sees half
// a JSON line.
static void FMATrimJSONLinesFileBySize(NSString *path, unsigned long long maxBytes, NSUInteger keepBytes) {
    struct stat st;
    if (stat(path.UTF8String, &st) != 0) return;
    if ((unsigned long long)st.st_size <= maxBytes) return;

    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data || data.length <= maxBytes || data.length <= keepBytes) return;

    NSData *tail = [data subdataWithRange:NSMakeRange(data.length - keepBytes, keepBytes)];
    const uint8_t *bytes = (const uint8_t *)tail.bytes;
    NSUInteger skip = 0;
    while (skip < tail.length && bytes[skip] != '\n') {
        skip += 1;
    }
    if (skip < tail.length) {
        skip += 1;
    } else {
        skip = 0;
    }
    NSData *kept = [tail subdataWithRange:NSMakeRange(skip, tail.length - skip)];
    [kept writeToFile:path atomically:YES];
    FMAEnsureFileAppReadable(path);
}

@implementation FMANotifier

+ (void)postDarwinNotification:(NSString *)name {
    if (name.length == 0) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, (__bridge CFStringRef)name, NULL, NULL, true);
}

+ (NSString *)truncateString:(nullable NSString *)message maxLength:(NSUInteger)maxLength {
    NSString *value = message ?: @"";
    if (value.length <= maxLength) return value;
    // Avoid splitting UTF-16 surrogate pairs (emoji, CJK Extension B) or combining sequences:
    // an unpaired surrogate causes NSJSONSerialization to fail and silently drop the record.
    NSRange seqRange = [value rangeOfComposedCharacterSequenceAtIndex:maxLength];
    NSUInteger cut = (seqRange.location < maxLength) ? seqRange.location : maxLength;
    return [[value substringToIndex:cut] stringByAppendingString:@"…"];
}

+ (void)showSystemAlertFallbackSyncTitle:(NSString *)title body:(NSString *)body {
    static FMACFUserNotificationDisplayAlertFn alertFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        alertFn = (FMACFUserNotificationDisplayAlertFn)dlsym(RTLD_DEFAULT, "CFUserNotificationDisplayAlert");
    });
    if (!alertFn) return;

    NSString *header = title ?: @"";
    NSString *message = body ?: @"";
    if (header.length == 0 && message.length == 0) {
        message = @"新消息";
    }

    CFOptionFlags flags = 0;
    alertFn(30.0,
            0, // kCFUserNotificationNoteAlertLevel
            NULL,
            NULL,
            NULL,
            header.length > 0 ? (__bridge CFStringRef)header : NULL,
            message.length > 0 ? (__bridge CFStringRef)message : NULL,
            CFSTR("知道了"),
            NULL,
            NULL,
            &flags);
}

+ (void)showSystemAlertFallbackTitle:(NSString *)title body:(NSString *)body {
    // CFUserNotificationCreate only builds the object; unless a run loop source or
    // CFUserNotificationDisplayAlert drives it, nothing is shown. DisplayAlert blocks until the
    // alert is answered or the timeout elapses, so it runs off the daemon queues.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self showSystemAlertFallbackSyncTitle:title body:body];
    });
}

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config {
    return [self deliverNotificationWithTitle:title
                                     subtitle:subtitle
                                         body:body
                                       config:config
                          suppressSystemAlert:NO];
}

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config
                           suppressSystemAlert:(BOOL)suppressSystemAlert {
    // The completion handler runs on an arbitrary thread and may fire after the 2.5 s wait
    // below has already returned. Every write to the result lives under resultLock and only the
    // first decision wins, so a late callback can neither race with nor flip the reported result.
    NSObject *resultLock = [[NSObject alloc] init];
    __block BOOL resultDecided = NO;
    __block BOOL success = NO;
    __block NSString *errorMessage = @"";
    NSString *method = @"daemon_un";

    @try {
        UNUserNotificationCenter *center = nil;
        if ([[UNUserNotificationCenter class] instancesRespondToSelector:@selector(initWithBundleIdentifier:)]) {
            center = [[UNUserNotificationCenter alloc] initWithBundleIdentifier:kFMABundleIdentifier];
        } else {
            @synchronized (resultLock) {
                resultDecided = YES;
                success = NO;
                errorMessage = @"UNUserNotificationCenter initWithBundleIdentifier: 不可用";
            }
        }

        if (center) {
            UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
            NSString *finalTitle = title ?: @"";
            NSString *finalSubtitle = subtitle ?: @"";
            NSString *finalBody = body ?: @"";
            if (finalTitle.length == 0 && finalSubtitle.length == 0 && finalBody.length == 0) {
                finalBody = @"新消息";
            }
            content.title = finalTitle;
            if (finalSubtitle.length > 0) {
                content.subtitle = finalSubtitle;
            }
            content.body = finalBody;
            if (config.soundEnabled) {
                content.sound = [UNNotificationSound defaultSound];
            }
            if (@available(iOS 15.0, macOS 12.0, *)) {
                content.interruptionLevel = config.timeSensitive
                    ? UNNotificationInterruptionLevelTimeSensitive
                    : UNNotificationInterruptionLevelActive;
            }

            NSString *identifier = [NSString stringWithFormat:@"fma-%@", [NSUUID UUID].UUIDString];
            UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:identifier
                                                                                  content:content
                                                                                  trigger:nil];

            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [center addNotificationRequest:request withCompletionHandler:^(NSError * _Nullable error) {
                @synchronized (resultLock) {
                    if (!resultDecided) {
                        resultDecided = YES;
                        if (error) {
                            success = NO;
                            errorMessage = error.localizedDescription ?: [NSString stringWithFormat:@"UNError %ld", (long)error.code];
                        } else {
                            success = YES;
                            errorMessage = @"";
                        }
                    }
                }
                dispatch_semaphore_signal(sem);
            }];

            long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
            @synchronized (resultLock) {
                if (!resultDecided) {
                    resultDecided = YES;
                    // The request is already handed to UserNotifications and may still be
                    // delivered after this wait expires. Reporting failure would roll back the
                    // cooldown and make the next retry (or the App fallback) send a duplicate
                    // notification, so a timeout is counted as submitted instead.
                    success = YES;
                    errorMessage = waitRes != 0
                        ? @"UserNotifications 提交超时（按已提交处理，避免重复通知）"
                        : @"";
                }
            }
        }
    } @catch (NSException *ex) {
        @synchronized (resultLock) {
            if (!resultDecided) {
                resultDecided = YES;
                success = NO;
                errorMessage = [NSString stringWithFormat:@"异常: %@ - %@", ex.name, ex.reason];
            }
        }
    }

    BOOL finalSuccess = NO;
    NSString *finalError = @"";
    @synchronized (resultLock) {
        finalSuccess = success;
        finalError = errorMessage ?: @"";
    }

    if (config.systemAlertFallback && !suppressSystemAlert) {
        [self showSystemAlertFallbackTitle:title body:body];
    }

    return @{
        @"success": @(finalSuccess),
        @"method": method,
        @"error": finalError
    };
}

+ (void)appendEventRecord:(FMADetectionResult *)result
           deliveredTitle:(NSString *)title
        deliveredSubtitle:(NSString *)subtitle
            deliveredBody:(NSString *)body
           deliveryResult:(NSDictionary *)deliveryResult {
    NSDictionary *record = @{
        @"id": [NSUUID UUID].UUIDString,
        @"timestamp": FMAISODateString(result.timestamp),
        @"trackType": result.trackType ?: kFMATrackTypeGeneric,
        @"confidence": result.confidence ?: @"medium",
        @"process": result.process ?: @"",
        @"summary": result.summary ?: @"",
        @"matchedLines": result.matchedLines ?: @[],
        @"deliveredTitle": title ?: @"",
        @"deliveredSubtitle": subtitle ?: @"",
        @"deliveredBody": body ?: @"",
        @"deliverySuccess": deliveryResult[@"success"] ?: @(NO),
        @"deliveryMethod": deliveryResult[@"method"] ?: @"daemon_un",
        @"deliveryError": deliveryResult[@"error"] ?: @""
    };
    @synchronized (FMAEventsIOLock()) {
        FMAAppendJSONLine(FMAEventsPath(), record);
    }
    [self postDarwinNotification:kFMADarwinEventPosted];
}

+ (void)appendRawLogProcess:(NSString *)process
                  subsystem:(nullable NSString *)subsystem
                   category:(nullable NSString *)category
                    message:(nullable NSString *)message
                  timestamp:(nullable NSDate *)timestamp {
    NSString *trimmedMsg = [self truncateString:message maxLength:500];
    NSDictionary *record = @{
        @"id": [NSUUID UUID].UUIDString,
        @"timestamp": FMAISODateString(timestamp ?: [NSDate date]),
        @"process": process ?: @"",
        @"subsystem": subsystem ?: @"",
        @"category": category ?: @"",
        @"message": trimmedMsg
    };

    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:record options:0 error:&err];
    if (err || !jsonData) return;
    NSMutableData *line = [jsonData mutableCopy];
    [line appendBytes:"\n" length:1];

    BOOL flushNow = NO;
    @synchronized (self) {
        if (!gFMARawLogBuffer) {
            gFMARawLogBuffer = [NSMutableArray array];
        }
        [gFMARawLogBuffer addObject:line];
        NSTimeInterval interval = gFMARawLogFlushIntervalSeconds > 0
            ? gFMARawLogFlushIntervalSeconds
            : kFMADefaultRawLogFlushIntervalSeconds;
        flushNow = (gFMARawLogBuffer.count >= kFMARawLogFlushBatchSize) ||
                   (gFMARawLogFlushTime == nil) ||
                   ([[NSDate date] timeIntervalSinceDate:gFMARawLogFlushTime] >= interval);
        if (!flushNow) {
            FMAArmRawLogFlushTimerLocked();
        }
    }
    if (flushNow) {
        [self flushRawLogs];
    }
}

+ (void)flushRawLogs {
    @synchronized (FMARawLogIOLock()) {
        NSArray<NSData *> *pending = nil;
        @synchronized (self) {
            FMACancelRawLogFlushTimerLocked();
            if (gFMARawLogBuffer.count > 0) {
                pending = gFMARawLogBuffer;
                gFMARawLogBuffer = [NSMutableArray array];
            }
            gFMARawLogFlushTime = [NSDate date];
        }
        if (pending.count == 0) return;

        NSMutableData *data = [NSMutableData data];
        for (NSData *line in pending) {
            [data appendData:line];
        }
        FMAAppendData(FMARawLogsPath(), data);
    }
}

+ (void)discardRawLogBuffer {
    @synchronized (self) {
        FMACancelRawLogFlushTimerLocked();
        gFMARawLogBuffer = [NSMutableArray array];
        gFMARawLogFlushTime = nil;
    }
}

+ (void)clearRawLogsOnDisk {
    @synchronized (FMARawLogIOLock()) {
        [self discardRawLogBuffer];
        NSString *rawPath = FMARawLogsPath();
        [@"" writeToFile:rawPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        FMAEnsureFileAppReadable(rawPath);
    }
}

+ (void)trimRawLogsIfNeeded {
    @synchronized (FMARawLogIOLock()) {
        [self flushRawLogs];
        FMATrimJSONLinesFileBySize(FMARawLogsPath(), 128 * 1024, 64 * 1024);
    }
}

+ (void)trimEventsIfNeeded {
    @synchronized (FMAEventsIOLock()) {
        FMATrimJSONLinesFileBySize(FMAEventsPath(), 1024 * 1024, 512 * 1024);
    }
}

+ (void)trimDaemonLogIfNeeded {
    NSString *logPath = FMADaemonLogPath();
    struct stat st;
    if (stat(logPath.UTF8String, &st) != 0) return;
    static const off_t kMaxBytes = 512 * 1024;
    static const size_t kKeepBytes = 64 * 1024;
    if (st.st_size <= kMaxBytes) return;

    // Truncate in place to keep the inode intact: a directly-spawned daemon redirects its
    // stdout/stderr to daemon.log with O_APPEND, so replacing the file atomically would orphan
    // those descriptors until the next restart.
    int fd = open(logPath.UTF8String, O_RDWR | O_CLOEXEC);
    if (fd < 0) return;
    if (fstat(fd, &st) == 0 && st.st_size > kMaxBytes && st.st_size > (off_t)kKeepBytes) {
        off_t readOffset = st.st_size - (off_t)kKeepBytes;
        uint8_t *buf = (uint8_t *)malloc(kKeepBytes);
        if (buf) {
            size_t totalRead = 0;
            while (totalRead < kKeepBytes) {
                ssize_t n = pread(fd, buf + totalRead, kKeepBytes - totalRead, readOffset + (off_t)totalRead);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    break;
                }
                if (n == 0) break;
                totalRead += (size_t)n;
            }
            if (totalRead > 0) {
                size_t totalWritten = 0;
                BOOL writeOK = YES;
                while (totalWritten < totalRead) {
                    ssize_t n = pwrite(fd, buf + totalWritten, totalRead - totalWritten, (off_t)totalWritten);
                    if (n < 0) {
                        if (errno == EINTR) continue;
                        writeOK = NO;
                        break;
                    }
                    if (n == 0) {
                        writeOK = NO;
                        break;
                    }
                    totalWritten += (size_t)n;
                }
                if (writeOK) {
                    ftruncate(fd, (off_t)totalWritten);
                }
            }
            free(buf);
        }
        fchmod(fd, 0600);
    }
    close(fd);
}

+ (NSTimeInterval)readCaptureUntilFromFile:(NSString *)path {
    if (path.length == 0) return 0;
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

+ (void)setStateDirectoryOverride:(nullable NSString *)directory {
    @synchronized (self) {
        gFMAStateDirOverride = [directory copy];
    }
}

+ (void)setRawLogFlushIntervalForTesting:(NSTimeInterval)interval {
    @synchronized (self) {
        gFMARawLogFlushIntervalSeconds = (interval > 0) ? interval : kFMADefaultRawLogFlushIntervalSeconds;
    }
}

@end
