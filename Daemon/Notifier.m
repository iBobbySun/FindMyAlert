#import "Notifier.h"
#import <UserNotifications/UserNotifications.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <sys/stat.h>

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
    return [iso stringFromDate:date ?: [NSDate date]];
}

static void FMAEnsureFileWorldWritable(NSString *path) {
    chmod(path.UTF8String, 0666);
}

static void FMAAppendJSONLine(NSString *path, NSDictionary *dict) {
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (err || !jsonData) return;

    NSMutableData *line = [jsonData mutableCopy];
    [line appendBytes:"\n" length:1];

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:line attributes:nil];
        FMAEnsureFileWorldWritable(path);
        return;
    }

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:line];
    } @catch (NSException *ex) {
        // Best-effort log/event persistence; never crash daemon on write failure
    } @finally {
        [fh closeFile];
    }
    FMAEnsureFileWorldWritable(path);
}

static void FMATrimJSONLinesFile(NSString *path, NSUInteger triggerCount, NSUInteger keepCount) {
    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (!content) return;
    NSArray<NSString *> *lines = [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
    for (NSString *line in lines) {
        if (line.length > 0) {
            [nonEmpty addObject:line];
        }
    }
    if (nonEmpty.count <= triggerCount) return;

    NSRange keepRange = NSMakeRange(nonEmpty.count - keepCount, keepCount);
    NSArray<NSString *> *kept = [nonEmpty subarrayWithRange:keepRange];
    NSString *outStr = [[kept componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    [outStr writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    FMAEnsureFileWorldWritable(path);
}

@implementation FMANotifier

+ (void)postDarwinNotification:(NSString *)name {
    if (name.length == 0) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, (__bridge CFStringRef)name, NULL, NULL, true);
}

typedef CFTypeRef (*FMACFUserNotificationCreateFn)(
    CFAllocatorRef allocator,
    CFTimeInterval timeout,
    CFOptionFlags flags,
    SInt32 *error,
    CFDictionaryRef dictionary);

+ (void)showSystemAlertFallbackTitle:(NSString *)title body:(NSString *)body {
    static FMACFUserNotificationCreateFn createFn = NULL;
    static FMACFUserNotificationDisplayAlertFn alertFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        createFn = (FMACFUserNotificationCreateFn)dlsym(RTLD_DEFAULT, "CFUserNotificationCreate");
        alertFn = (FMACFUserNotificationDisplayAlertFn)dlsym(RTLD_DEFAULT, "CFUserNotificationDisplayAlert");
    });

    NSString *header = title ?: @"";
    NSString *message = body ?: @"";
    if (header.length == 0 && message.length == 0) {
        message = @"新消息";
    }

    if (createFn) {
        NSMutableDictionary *dict = [NSMutableDictionary dictionary];
        if (header.length > 0) {
            dict[@"AlertHeader"] = header;
        }
        if (message.length > 0) {
            dict[@"AlertMessage"] = message;
        }
        dict[@"DefaultButtonTitle"] = @"知道了";
        SInt32 err = 0;
        CFTypeRef notif = createFn(kCFAllocatorDefault, 30.0, 0, &err, (__bridge CFDictionaryRef)dict);
        if (notif) {
            CFRelease(notif);
            return;
        }
    }

    if (!alertFn) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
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
    });
}

+ (NSDictionary *)deliverNotificationWithTitle:(NSString *)title
                                      subtitle:(NSString *)subtitle
                                          body:(NSString *)body
                                        config:(FMAConfig *)config {
    __block BOOL success = NO;
    __block NSString *errorMessage = @"";
    NSString *method = @"daemon_un";

    @try {
        UNUserNotificationCenter *center = nil;
        if ([[UNUserNotificationCenter class] instancesRespondToSelector:@selector(initWithBundleIdentifier:)]) {
            center = [[UNUserNotificationCenter alloc] initWithBundleIdentifier:kFMABundleIdentifier];
        } else {
            errorMessage = @"UNUserNotificationCenter initWithBundleIdentifier: 不可用";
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
            if (@available(iOS 15.0, *)) {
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
                if (error) {
                    success = NO;
                    errorMessage = error.localizedDescription ?: [NSString stringWithFormat:@"UNError %ld", (long)error.code];
                } else {
                    success = YES;
                    errorMessage = @"";
                }
                dispatch_semaphore_signal(sem);
            }];

            long waitRes = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
            if (waitRes != 0) {
                success = NO;
                errorMessage = @"UserNotifications 提交超时";
            }
        }
    } @catch (NSException *ex) {
        success = NO;
        errorMessage = [NSString stringWithFormat:@"异常: %@ - %@", ex.name, ex.reason];
    }

    if (config.systemAlertFallback) {
        [self showSystemAlertFallbackTitle:title body:body];
    }

    return @{
        @"success": @(success),
        @"method": method,
        @"error": errorMessage ?: @""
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
    FMAAppendJSONLine(kFMAEventsPath, record);
    [self postDarwinNotification:kFMADarwinEventPosted];
}

+ (void)appendRawLogProcess:(NSString *)process
                  subsystem:(nullable NSString *)subsystem
                   category:(nullable NSString *)category
                    message:(nullable NSString *)message
                  timestamp:(nullable NSDate *)timestamp {
    NSString *trimmedMsg = message ?: @"";
    if (trimmedMsg.length > 500) {
        trimmedMsg = [[trimmedMsg substringToIndex:500] stringByAppendingString:@"…"];
    }
    NSDictionary *record = @{
        @"id": [NSUUID UUID].UUIDString,
        @"timestamp": FMAISODateString(timestamp ?: [NSDate date]),
        @"process": process ?: @"",
        @"subsystem": subsystem ?: @"",
        @"category": category ?: @"",
        @"message": trimmedMsg
    };
    FMAAppendJSONLine(kFMARawLogsPath, record);
}

+ (void)trimRawLogsIfNeeded {
    FMATrimJSONLinesFile(kFMARawLogsPath, 220, 200);
}

+ (void)trimEventsIfNeeded {
    FMATrimJSONLinesFile(kFMAEventsPath, 550, 500);
}

+ (void)trimDaemonLogIfNeeded {
    NSString *logPath = [kFMAStateDir stringByAppendingPathComponent:@"daemon.log"];
    struct stat st;
    if (stat(logPath.UTF8String, &st) != 0) return;
    static const off_t kMaxBytes = 512 * 1024;
    static const NSUInteger kKeepBytes = 64 * 1024;
    if (st.st_size <= kMaxBytes) return;

    NSData *data = [NSData dataWithContentsOfFile:logPath];
    if (!data || data.length <= (NSUInteger)kMaxBytes) return;
    NSData *tail = [data subdataWithRange:NSMakeRange(data.length - kKeepBytes, kKeepBytes)];
    [tail writeToFile:logPath atomically:YES];
    FMAEnsureFileWorldWritable(logPath);
}

@end
