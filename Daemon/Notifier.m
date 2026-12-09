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
    } @finally {
        [fh closeFile];
    }
    FMAEnsureFileWorldWritable(path);
}

@implementation FMANotifier

+ (void)postDarwinNotification:(NSString *)name {
    if (name.length == 0) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
    if (!center) return;
    CFNotificationCenterPostNotification(center, (__bridge CFStringRef)name, NULL, NULL, true);
}

+ (void)showSystemAlertFallbackTitle:(NSString *)title body:(NSString *)body {
    static FMACFUserNotificationDisplayAlertFn alertFn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        alertFn = (FMACFUserNotificationDisplayAlertFn)dlsym(RTLD_DEFAULT, "CFUserNotificationDisplayAlert");
    });
    if (!alertFn) return;

    NSString *header = title.length > 0 ? title : @"查岗提醒";
    NSString *message = body.length > 0 ? body : @"检测到定位请求";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CFOptionFlags flags = 0;
        alertFn(30.0,
                0, // kCFUserNotificationNoteAlertLevel
                NULL,
                NULL,
                NULL,
                (__bridge CFStringRef)header,
                (__bridge CFStringRef)message,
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
            content.title = title.length > 0 ? title : @"查岗提醒";
            if (subtitle.length > 0) {
                content.subtitle = subtitle;
            }
            content.body = body.length > 0 ? body : @"检测到查找位置请求";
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
    NSString *content = [NSString stringWithContentsOfFile:kFMARawLogsPath encoding:NSUTF8StringEncoding error:nil];
    if (!content) return;
    NSArray<NSString *> *lines = [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSString *> *nonEmpty = [NSMutableArray array];
    for (NSString *line in lines) {
        if (line.length > 0) {
            [nonEmpty addObject:line];
        }
    }
    if (nonEmpty.count <= 220) return;

    NSRange keepRange = NSMakeRange(nonEmpty.count - 200, 200);
    NSArray<NSString *> *kept = [nonEmpty subarrayWithRange:keepRange];
    NSString *outStr = [[kept componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    [outStr writeToFile:kFMARawLogsPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    FMAEnsureFileWorldWritable(kFMARawLogsPath);
}

@end
