#import "DetectionEngine.h"
#import <math.h>
#import <os/log.h>

NSString * const kFMAStateDir = @"/var/mobile/Library/Preferences/FindMyAlert";
NSString * const kFMAConfigPath = @"/var/mobile/Library/Preferences/FindMyAlert/config.json";
NSString * const kFMAEventsPath = @"/var/mobile/Library/Preferences/FindMyAlert/events.jsonl";
NSString * const kFMARawLogsPath = @"/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl";
NSString * const kFMACapturePath = @"/var/mobile/Library/Preferences/FindMyAlert/capture.jsonl";
NSString * const kFMADaemonPidPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.pid";
NSString * const kFMADaemonStatusPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json";

NSString * const kFMABundleIdentifier = @"com.findmyalert.app";
NSString * const kFMADarwinConfigChanged = @"com.findmyalert.app.configChanged";
NSString * const kFMADarwinEventPosted = @"com.findmyalert.app.event";
NSString * const kFMADarwinTestNotify = @"com.findmyalert.app.testNotify";

NSString * const kFMATrackTypeDevice = @"findMyDevice";
NSString * const kFMATrackTypeFriends = @"findMyFriends";
NSString * const kFMATrackTypeGeneric = @"findMyGeneric";

// Legacy fallback only: the engine now follows the Find My app's foreground/background state.
// The fixed window is kept for the case where a foreground marker was seen but no usable state
// was established (for example an old capture with a single activation line).
static const NSTimeInterval kFMASelfOpenWindowSeconds = 12.0;
// Opening the local Find My app protects the transition into the background for a moment, but
// the app's own refresh must not suppress alerts once it is really gone.
static const NSTimeInterval kFMASelfOpenBackgroundGraceSeconds = 2.5;
// Safety cap when the background line never arrives (log loss / stream restart).
static const NSTimeInterval kFMASelfOpenForegroundCapSeconds = 600.0;
static const NSTimeInterval kFMAPushCorrelationWindowSeconds = 15.0;
static const NSTimeInterval kFMALocationCorrelationWindowSeconds = 10.0;
// Cross-process log delivery can reorder a push line and the activity it caused. Only a nearly
// simultaneous pair may be correlated in either direction; anything older is unrelated.
static const NSTimeInterval kFMAOutOfOrderToleranceSeconds = 2.0;
// A remote locate command is retried about once a minute while the requesting device keeps the
// locate screen open. One session must produce one notification, so repeated remote-command
// triggers of the same track type are deduplicated for longer than that retry cadence.
static const NSTimeInterval kFMARemoteCommandDedupeSeconds = 180.0;

static NSString *FMAStringOrDefault(id val, NSString *fallback) {
    if ([val isKindOfClass:[NSString class]]) {
        return (NSString *)val;
    }
    return fallback;
}

static BOOL FMABoolOrDefault(id val, BOOL fallback) {
    if ([val isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)val boolValue];
    }
    return fallback;
}

static NSTimeInterval FMADoubleOrDefault(id val, NSTimeInterval fallback) {
    if ([val isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)val doubleValue];
    }
    return fallback;
}

static NSInteger FMAIntegerOrDefault(id val, NSInteger fallback) {
    if ([val isKindOfClass:[NSNumber class]]) {
        return [(NSNumber *)val integerValue];
    }
    return fallback;
}

static BOOL FMATimeIsNear(NSDate *time, NSDate *reference, NSTimeInterval tolerance) {
    if (time == nil || reference == nil) return NO;
    NSTimeInterval delta = [time timeIntervalSinceReferenceDate] - [reference timeIntervalSinceReferenceDate];
    return fabs(delta) <= tolerance;
}

@implementation FMAConfig

+ (instancetype)defaultConfig {
    FMAConfig *cfg = [[FMAConfig alloc] init];
    cfg.notificationTitle = @"查岗提醒";
    cfg.notificationSubtitle = @"";
    cfg.notificationBody = @"检测到「{type}」正在获取你的位置（{time}）";
    cfg.useSeparateTemplates = NO;
    cfg.deviceTitle = @"设备定位提醒";
    cfg.deviceBody = @"检测到「查找」App 正在定位你的设备（{time}）";
    cfg.friendsTitle = @"联系人定位提醒";
    cfg.friendsBody = @"检测到「查找」App 正在通过联系人获取你的位置（{time}）";
    cfg.soundEnabled = YES;
    cfg.timeSensitive = YES;
    cfg.systemAlertFallback = NO;
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 30.0;
    cfg.captureUntil = 0;
    cfg.ignoreSelfFindMy = YES;
    cfg.includeDebugLogs = NO;
    cfg.extraKeywords = @[];
    return cfg;
}

+ (instancetype)configFromDictionary:(NSDictionary *)dict {
    FMAConfig *cfg = [self defaultConfig];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        return cfg;
    }
    cfg.notificationTitle = FMAStringOrDefault(dict[@"notificationTitle"], cfg.notificationTitle);
    cfg.notificationSubtitle = FMAStringOrDefault(dict[@"notificationSubtitle"], cfg.notificationSubtitle);
    cfg.notificationBody = FMAStringOrDefault(dict[@"notificationBody"], cfg.notificationBody);
    cfg.useSeparateTemplates = FMABoolOrDefault(dict[@"useSeparateTemplates"], cfg.useSeparateTemplates);
    cfg.deviceTitle = FMAStringOrDefault(dict[@"deviceTitle"], cfg.deviceTitle);
    cfg.deviceBody = FMAStringOrDefault(dict[@"deviceBody"], cfg.deviceBody);
    cfg.friendsTitle = FMAStringOrDefault(dict[@"friendsTitle"], cfg.friendsTitle);
    cfg.friendsBody = FMAStringOrDefault(dict[@"friendsBody"], cfg.friendsBody);
    cfg.soundEnabled = FMABoolOrDefault(dict[@"soundEnabled"], cfg.soundEnabled);
    cfg.timeSensitive = FMABoolOrDefault(dict[@"timeSensitive"], cfg.timeSensitive);
    cfg.systemAlertFallback = FMABoolOrDefault(dict[@"systemAlertFallback"], cfg.systemAlertFallback);

    NSInteger sens = FMAIntegerOrDefault(dict[@"sensitivity"], cfg.sensitivity);
    if (sens < FMASensitivityStrict || sens > FMASensitivitySensitive) {
        sens = FMASensitivityBalanced;
    }
    cfg.sensitivity = (FMASensitivity)sens;

    NSTimeInterval cd = FMADoubleOrDefault(dict[@"cooldownSeconds"], cfg.cooldownSeconds);
    if (cd < 0) cd = 0;
    cfg.cooldownSeconds = cd;

    NSTimeInterval captureUntil = FMADoubleOrDefault(dict[@"captureUntil"], 0);
    cfg.captureUntil = captureUntil > 0 ? captureUntil : 0;

    cfg.ignoreSelfFindMy = FMABoolOrDefault(dict[@"ignoreSelfFindMy"], cfg.ignoreSelfFindMy);
    cfg.includeDebugLogs = FMABoolOrDefault(dict[@"includeDebugLogs"], cfg.includeDebugLogs);

    id kw = dict[@"extraKeywords"];
    if ([kw isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSString *> *cleaned = [NSMutableArray array];
        for (id item in (NSArray *)kw) {
            if ([item isKindOfClass:[NSString class]]) {
                NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (trimmed.length > 0) {
                    [cleaned addObject:trimmed];
                }
            }
        }
        cfg.extraKeywords = cleaned;
    }

    // Migrate the pre-1.0.3 default copy to the neutral "查找" App wording. Only exact legacy
    // defaults are touched, so user-customized templates are preserved.
    if ([cfg.deviceTitle isEqualToString:@"查找设备定位提醒"]) {
        cfg.deviceTitle = @"设备定位提醒";
    }
    if ([cfg.deviceBody isEqualToString:@"检测到「查找我的 iPhone」正在定位你的设备（{time}）"]) {
        cfg.deviceBody = @"检测到「查找」App 正在定位你的设备（{time}）";
    }
    if ([cfg.friendsTitle isEqualToString:@"好友查岗提醒"]) {
        cfg.friendsTitle = @"联系人定位提醒";
    }
    if ([cfg.friendsBody isEqualToString:@"检测到「查找朋友」正在获取你的位置（{time}）"]) {
        cfg.friendsBody = @"检测到「查找」App 正在通过联系人获取你的位置（{time}）";
    }
    return cfg;
}

+ (instancetype)loadFromFile:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) {
        return [self defaultConfig];
    }
    NSError *err = nil;
    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
    if (err || ![json isKindOfClass:[NSDictionary class]]) {
        return [self defaultConfig];
    }
    return [self configFromDictionary:(NSDictionary *)json];
}

- (NSDictionary *)toDictionary {
    return @{
        @"notificationTitle": self.notificationTitle ?: @"",
        @"notificationSubtitle": self.notificationSubtitle ?: @"",
        @"notificationBody": self.notificationBody ?: @"",
        @"useSeparateTemplates": @(self.useSeparateTemplates),
        @"deviceTitle": self.deviceTitle ?: @"",
        @"deviceBody": self.deviceBody ?: @"",
        @"friendsTitle": self.friendsTitle ?: @"",
        @"friendsBody": self.friendsBody ?: @"",
        @"soundEnabled": @(self.soundEnabled),
        @"timeSensitive": @(self.timeSensitive),
        @"systemAlertFallback": @(self.systemAlertFallback),
        @"sensitivity": @(self.sensitivity),
        @"cooldownSeconds": @(self.cooldownSeconds),
        @"captureUntil": @(self.captureUntil),
        @"ignoreSelfFindMy": @(self.ignoreSelfFindMy),
        @"includeDebugLogs": @(self.includeDebugLogs),
        @"extraKeywords": self.extraKeywords ?: @[]
    };
}

@end

@interface FMADetectionResult ()
/// The cooldown and remote-dedupe values that were in place before this result was recorded, so
/// a failed delivery can roll them back and let the next retried command notify.
@property (nonatomic, strong, nullable) NSDate *previousAlertTime;
@property (nonatomic, strong, nullable) NSDate *previousRemoteCommandAlertTime;
@property (nonatomic, assign) BOOL remoteCommandEvidence;
@end

@implementation FMADetectionResult
@end

@interface FMADetectionEngine ()
@property (nonatomic, copy, readwrite) NSString *lastDropReason;
@property (nonatomic, strong, nullable) NSDate *lastSelfFindMyOpenTime;
@property (nonatomic, assign) BOOL selfFindMyForeground;
@property (nonatomic, strong, nullable) NSDate *lastSelfFindMyForegroundTime;
@property (nonatomic, strong, nullable) NSDate *lastSelfFindMyBackgroundTime;
@property (nonatomic, strong, nullable) NSDate *lastPushTime;
@property (nonatomic, copy, nullable) NSString *lastPushType;
@property (nonatomic, copy, nullable) NSString *lastPushLine;
@property (nonatomic, strong, nullable) NSDate *lastModerateSignalTime;
@property (nonatomic, copy, nullable) NSString *lastModerateSignalType;
@property (nonatomic, copy, nullable) NSString *lastModerateSignalLine;
@property (nonatomic, strong, nullable) NSDate *lastLocationdSignalTime;
@property (nonatomic, copy, nullable) NSString *lastLocationdSignalType;
@property (nonatomic, copy, nullable) NSString *lastLocationdSignalLine;
@property (nonatomic, strong, nullable) NSDate *lastFMFLocalClientSessionTime;
@property (nonatomic, strong, nullable) NSDate *lastSecureLocationsCommandTime;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lastAlertTimeByType;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lastRemoteCommandAlertTimeByType;
@end

@implementation FMADetectionEngine

- (instancetype)initWithConfig:(FMAConfig *)config {
    self = [super init];
    if (self) {
        _config = config ?: [FMAConfig defaultConfig];
        _lastAlertTimeByType = [NSMutableDictionary dictionary];
        _lastRemoteCommandAlertTimeByType = [NSMutableDictionary dictionary];
    }
    return self;
}

+ (NSString *)displayNameForTrackType:(NSString *)trackType {
    if ([trackType isEqualToString:kFMATrackTypeDevice]) {
        return @"查找设备";
    }
    if ([trackType isEqualToString:kFMATrackTypeFriends]) {
        return @"查找联系人";
    }
    return @"查找位置";
}

+ (BOOL)string:(NSString *)haystack containsAny:(NSArray<NSString *> *)needles {
    if (haystack.length == 0) return NO;
    for (NSString *needle in needles) {
        if (needle.length > 0 && [haystack rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

- (NSString *)inferPushTrackTypeFromMessage:(NSString *)lowerMsg subsystem:(NSString *)lowerSub {
    if ([lowerMsg containsString:@"fmip"] || [lowerMsg containsString:@"findmydevice"] || [lowerMsg containsString:@"fmd"] || [lowerSub containsString:@"fmip"]) {
        return kFMATrackTypeDevice;
    }
    if ([lowerMsg containsString:@"fmf"] || [lowerMsg containsString:@"findmyfriends"] || [lowerMsg containsString:@"findmylocate"] || [lowerSub containsString:@"fmf"]) {
        return kFMATrackTypeFriends;
    }
    return kFMATrackTypeGeneric;
}

- (nullable FMADetectionResult *)processLogEventWithProcess:(NSString *)process
                                                  subsystem:(nullable NSString *)subsystem
                                                   category:(nullable NSString *)category
                                                    message:(nullable NSString *)message
                                                  timestamp:(nullable NSDate *)timestamp {
    self.lastDropReason = @"";
    if (process.length == 0) {
        self.lastDropReason = @"invalid-process";
        return nil;
    }
    NSDate *now = timestamp ?: [NSDate date];
    NSString *procLower = process.lowercaseString;
    NSString *subLower = (subsystem ?: @"").lowercaseString;
    NSString *catLower = (category ?: @"").lowercaseString;
    NSString *msg = message ?: @"";
    NSString *msgLower = msg.lowercaseString;
    NSString *combinedLower = [NSString stringWithFormat:@"%@ %@ %@", subLower, catLower, msgLower];

    // Precise lifecycle phrases. A raw "background" / "foreground" substring is too broad here:
    // SpringBoard logs things like "Shared Background Assertion 2 for com.apple.findmy" and the
    // Find My app logs routine networking lines that mention these words without a transition.
    BOOL hasBackgroundTransition = [FMADetectionEngine string:combinedLower containsAny:@[
        @"didenterbackground", @"setting process visibility to: background"
    ]];
    BOOL hasForegroundTransition = [FMADetectionEngine string:combinedLower containsAny:@[
        @"willenterforeground", @"didbecomeactive",
        @"setting process visibility to: foreground",
        @"workspace assertion state did change: foreground",
        @"activating foreground application"
    ]];

    // Self-open FindMy state. A fixed "opened N seconds ago" window could not tell "still open"
    // from "opened recently": it swallowed remote commands that arrived just after opening and
    // stopped protecting local refreshes after 12 seconds while the app was still foreground.
    // Track explicit foreground/background transitions instead; routine FindMy network logs do
    // not change the state.
    if ([procLower isEqualToString:@"findmy"]) {
        if (hasBackgroundTransition) {
            self.selfFindMyForeground = NO;
            self.lastSelfFindMyBackgroundTime = now;
            self.lastDropReason = @"self-background-marker";
        } else {
            if (hasForegroundTransition) {
                self.selfFindMyForeground = YES;
                self.lastSelfFindMyForegroundTime = now;
                self.lastSelfFindMyOpenTime = now;
            }
            self.lastDropReason = @"self-open-marker";
        }
        return nil;
    }
    if (([procLower isEqualToString:@"springboard"] || [procLower isEqualToString:@"runningboardd"]) &&
        [combinedLower containsString:@"com.apple.findmy"]) {
        if (hasBackgroundTransition) {
            self.selfFindMyForeground = NO;
            self.lastSelfFindMyBackgroundTime = now;
            self.lastDropReason = @"self-background-marker";
            return nil;
        }
        if (hasForegroundTransition) {
            self.selfFindMyForeground = YES;
            self.lastSelfFindMyForegroundTime = now;
            self.lastSelfFindMyOpenTime = now;
            self.lastDropReason = @"self-open-marker";
            return nil;
        }
        // A com.apple.findmy line without a lifecycle verb (socket shutdown, assertions) is not
        // a state change; let it fall through and be dropped as an unwatched process.
    }

    BOOL isFindMyDaemon = ([procLower isEqualToString:@"findmydeviced"] ||
                           [procLower isEqualToString:@"fmfd"] ||
                           [procLower isEqualToString:@"findmylocateagent"] ||
                           [procLower isEqualToString:@"findmybeaconingd"]);
    BOOL isApsd = [procLower isEqualToString:@"apsd"];
    BOOL isLocationd = [procLower isEqualToString:@"locationd"];

    if (!isFindMyDaemon && !isApsd && !isLocationd) {
        self.lastDropReason = @"unwatched-process";
        return nil;
    }

    // Explicit strong remote locate commands bypass benign noise filtering
    NSArray<NSString *> *deviceStrongKeywords = @[
        @"locatecommand", @"fmdlocate", @"fmdcommandhandlerlocate", @"startlocating",
        @"handleincomingmessage",
        @"didreceivemessagefortopic", @"pushmessage", @"sendcurrentlocation",
        @"playsound", @"lostmode", @"remotelocate", @"fetchlocation"
    ];
    NSArray<NSString *> *friendsStrongKeywords = @[
        @"didreceivemessagefortopic", @"handlepush", @"refreshlocation",
        @"publishlocation", @"sendlocation", @"fetchlocation", @"locationrequest",
        @"startlocating", @"offerlocation", @"fmfserver", @"locaterequest"
    ];
    NSArray<NSString *> *allStrongKeywords = [deviceStrongKeywords arrayByAddingObjectsFromArray:friendsStrongKeywords];

    BOOL hasExplicitStrong = [FMADetectionEngine string:msgLower containsAny:allStrongKeywords];
    BOOL hasExtraKeyword = (self.config.extraKeywords.count > 0 &&
                            [FMADetectionEngine string:msgLower containsAny:self.config.extraKeywords]);

    // Noise filtering for routine background heartbeats / AirTag beaconing
    NSArray<NSString *> *noiseKeywords = @[
        @"heartbeat", @"keyroll", @"spbeacon", @"beaconing", @"airtag",
        @"bluetooth", @"btle", @"battery", @"cleanup", @"expire",
        @"offlinefinding", @"crowdsourced", @"accessory", @"ba_", @"advertisement"
    ];
    BOOL isInternalLocationCallback = isFindMyDaemon &&
        ([subLower hasPrefix:@"com.apple.locationd"] ||
         [subLower hasPrefix:@"com.apple.locationsupport"] ||
         [subLower hasPrefix:@"com.apple.defaults"] ||
         [catLower isEqualToString:@"locations"] ||
         [catLower isEqualToString:@"extensions"] ||
         [msgLower hasPrefix:@"cl:"] ||
         [msgLower hasPrefix:@"clconnection"] ||
         [msgLower containsString:@"cllocationmanager"] ||
         [msgLower containsString:@"clconnection::"] ||
         [msgLower containsString:@"fmgeolocatable"] ||
         [msgLower containsString:@"unhandled location type"] ||
         [msgLower containsString:@"received location with position type"]);
    BOOL isNoisyRoutine = isInternalLocationCallback ||
                          (!hasExplicitStrong && !hasExtraKeyword &&
                           ([procLower isEqualToString:@"findmybeaconingd"] ||
                            [FMADetectionEngine string:combinedLower containsAny:noiseKeywords]));

    // Determine whether this log line is relevant enough for Raw Log display
    BOOL relevantRaw = NO;
    if (isFindMyDaemon && !isNoisyRoutine) {
        relevantRaw = YES;
    } else if (isApsd && [FMADetectionEngine string:combinedLower containsAny:@[@"fmip", @"fmf", @"findmy", @"findmylocate", @"fmd"]]) {
        relevantRaw = YES;
    } else if (isLocationd && [FMADetectionEngine string:combinedLower containsAny:@[@"fmfd", @"findmydeviced", @"findmylocateagent"]]) {
        relevantRaw = YES;
    }

    if (isNoisyRoutine) {
        self.lastDropReason = @"noise";
        return nil;
    }

    NSString *formattedLine = [NSString stringWithFormat:@"[%@] %@", process, msg];

    // FMCore emits extra APS activity lines alongside the real APS receipt. They are not
    // locate signals; dropping them also prevents them from overwriting the more specific
    // Secure Locations push type recorded a few milliseconds earlier.
    BOOL isApsHandlingNoise = isFindMyDaemon &&
        ([msgLower containsString:@"aps message received"] ||
         [msgLower containsString:@"push message received"] ||
         [msgLower containsString:@"handling push without intent"] ||
         [msgLower containsString:@"checking for a handler"] ||
         [msgLower containsString:@"found delegate with matching topic"]);
    if (isApsHandlingNoise) {
        self.lastDropReason = @"aps-noise";
        return nil;
    }

    // APS delivery callbacks are push evidence only. They arrive for every Find My push and
    // must not fire a device alert by themselves; the follow-up locate / Secure Locations log
    // decides whether this is a device lookup or a contact lookup.
    NSArray<NSString *> *pushReceiptKeywords = @[
        @"received aps message", @"received message for topic",
        @"didreceivemessagefortopic", @"aps message on topic",
        @"pushmessage", @"handlepush",
        @"apsxpcdelivermessageevent", @"created apsincomingmessage"
    ];
    BOOL isPushReceiptLog = isFindMyDaemon &&
        [FMADetectionEngine string:msgLower containsAny:pushReceiptKeywords];
    BOOL isApsdDeliveryLog = isFindMyDaemon &&
        ([subLower hasPrefix:@"com.apple.apsd"] ||
         [msgLower containsString:@"apsxpcdelivermessageevent"] ||
         [msgLower containsString:@"created apsincomingmessage"]);
    BOOL isPushOnlyLog = isPushReceiptLog || isApsdDeliveryLog;
    if (isPushOnlyLog) {
        NSString *pushType = [procLower isEqualToString:@"findmydeviced"]
            ? kFMATrackTypeDevice
            : kFMATrackTypeFriends;
        self.lastPushTime = now;
        self.lastPushType = pushType;
        self.lastPushLine = formattedLine;
    }

    BOOL isSecureLocationsEvent = ([procLower isEqualToString:@"findmydeviced"] &&
        ([combinedLower containsString:@"securelocation"] ||
         [msgLower containsString:@"startlocationmonitoring"] ||
         [msgLower containsString:@"received location command push"] ||
         [msgLower containsString:@"received location payload push"]));

    // fmfd logs "Added client session" when the local Find My app connects. The refresh that
    // follows belongs to the app's own UI refresh, not to a remote locate request.
    if ([procLower isEqualToString:@"fmfd"] && [msgLower containsString:@"added client session"]) {
        self.lastFMFLocalClientSessionTime = now;
    }

    BOOL hitSignalA = NO;
    BOOL hitSignalBStrong = NO;
    BOOL hitSignalBModerate = NO;
    BOOL hitSignalC = NO;
    BOOL hitSecureLocationsStart = NO;
    NSString *eventTrackType = kFMATrackTypeGeneric;
    NSString *summary = @"";

    // Signal A: APNs incoming wakeup push in apsd (exclude topic/filter setup noise)
    BOOL hasApsdTopic = isApsd && [FMADetectionEngine string:combinedLower containsAny:@[@"com.apple.icloud.fmip", @"fmip", @"com.apple.icloud.fmf", @"fmf", @"findmy", @"fmd"]];
    BOOL isApsdRoutineConfig = isApsd && [FMADetectionEngine string:combinedLower containsAny:@[
        @"enabled topics", @"enabledtopics", @"ignored topics", @"ignoredtopics",
        @"opportunistic", @"topic filter", @"topicfilter", @"setenabledtopics",
        @"update topics", @"keepalive"
    ]];
    BOOL isApsdIncoming = isApsd && (hasExtraKeyword || [FMADetectionEngine string:combinedLower containsAny:@[
        @"received", @"incoming", @"didreceivemessage", @"delivering", @"deliver",
        @"push", @"message for topic", @"messagefortopic", @"waking", @"wake"
    ]]);
    if (hasApsdTopic && !isApsdRoutineConfig && isApsdIncoming) {
        hitSignalA = YES;
        eventTrackType = [self inferPushTrackTypeFromMessage:msgLower subsystem:subLower];
        self.lastPushTime = now;
        self.lastPushType = eventTrackType;
        self.lastPushLine = formattedLine;
        summary = [NSString stringWithFormat:@"APNs 推送唤醒 (%@)", [FMADetectionEngine displayNameForTrackType:eventTrackType]];
    }
    // Signal B: Find My daemon locating activity
    else if ([procLower isEqualToString:@"findmydeviced"]) {
        if (!isPushOnlyLog) {
            if (isSecureLocationsEvent) {
                // iOS 15.4 routes Find My "People / 联系人" requests through findmydeviced's
                // Secure Locations path instead of fmfd. Classify those logs as a contact lookup.
                eventTrackType = kFMATrackTypeFriends;
                if ([msgLower containsString:@"received location command push"] ||
                    [msgLower containsString:@"received location payload push"]) {
                    self.lastPushTime = now;
                    self.lastPushType = kFMATrackTypeFriends;
                    self.lastPushLine = formattedLine;
                    self.lastSecureLocationsCommandTime = now;
                }
                if ([msgLower containsString:@"startlocationmonitoring"]) {
                    hitSignalBStrong = YES;
                    hitSecureLocationsStart = YES;
                    summary = @"findmydeviced 启动联系人位置监控";
                }
            } else {
                eventTrackType = kFMATrackTypeDevice;
                // Device alerts require an explicit locate/command keyword. Internal location
                // bookkeeping (defaults lookups, CLLocation callbacks, "Handling push...") also
                // contains words like "location"/"command" and must not trigger by itself.
                if ([FMADetectionEngine string:msgLower containsAny:deviceStrongKeywords] || hasExtraKeyword) {
                    hitSignalBStrong = YES;
                    summary = @"findmydeviced 执行远程定位指令";
                }
            }
        }
    } else if ([procLower isEqualToString:@"fmfd"] || [procLower isEqualToString:@"findmylocateagent"]) {
        if (!isPushOnlyLog) {
            eventTrackType = kFMATrackTypeFriends;
            // Only location activity counts as a moderate signal: refresh / push / command
            // describe message bookkeeping and fired on nearly every fmfd line.
            NSArray<NSString *> *moderateKeywords = @[@"locate", @"location", @"startupdatinglocation"];
            BOOL hasRecentLocalClientSession = (self.lastFMFLocalClientSessionTime != nil &&
                                                [now timeIntervalSinceDate:self.lastFMFLocalClientSessionTime] >= 0 &&
                                                [now timeIntervalSinceDate:self.lastFMFLocalClientSessionTime] <= 3.0);
            if ([FMADetectionEngine string:msgLower containsAny:friendsStrongKeywords] || hasExtraKeyword) {
                hitSignalBStrong = YES;
                summary = [NSString stringWithFormat:@"%@ 响应位置共享查询", process];
            } else if (!hasRecentLocalClientSession &&
                       [FMADetectionEngine string:msgLower containsAny:moderateKeywords]) {
                hitSignalBModerate = YES;
                self.lastModerateSignalTime = now;
                self.lastModerateSignalType = eventTrackType;
                self.lastModerateSignalLine = formattedLine;
                summary = [NSString stringWithFormat:@"%@ 定位活动", process];
            }
        }
    }
    // Signal C: locationd client activation by Find My daemon
    else if (isLocationd &&
             [FMADetectionEngine string:msgLower containsAny:@[@"fmfd", @"findmydeviced", @"findmylocateagent", @"com.apple.icloud.fmfd", @"com.apple.icloud.findmydeviced"]] &&
             [FMADetectionEngine string:msgLower containsAny:@[@"start", @"active", @"locate", @"fix", @"update", @"client"]]) {
        hitSignalC = YES;
        if ([msgLower containsString:@"findmydeviced"]) {
            eventTrackType = kFMATrackTypeDevice;
        } else {
            eventTrackType = kFMATrackTypeFriends;
        }
        self.lastLocationdSignalTime = now;
        self.lastLocationdSignalType = eventTrackType;
        self.lastLocationdSignalLine = formattedLine;
        summary = @"locationd 向查找进程下发定位";
    }

    if (!hitSignalA && !hitSignalBStrong && !hitSignalBModerate && !hitSignalC) {
        if (relevantRaw) {
            FMADetectionResult *rawOnly = [[FMADetectionResult alloc] init];
            rawOnly.triggered = NO;
            rawOnly.isRelevantRawLog = YES;
            rawOnly.trackType = kFMATrackTypeGeneric;
            rawOnly.confidence = @"raw";
            rawOnly.verdict = isPushOnlyLog ? @"push-evidence" : @"no-hit";
            rawOnly.process = process;
            rawOnly.summary = @"";
            rawOnly.matchedLines = @[formattedLine];
            rawOnly.timestamp = now;
            return rawOnly;
        }
        self.lastDropReason = @"irrelevant";
        return nil;
    }

    // Correlate recent signals across the sliding window
    BOOL hasRecentPush = (self.lastPushTime != nil &&
                          [now timeIntervalSinceDate:self.lastPushTime] >= 0 &&
                          [now timeIntervalSinceDate:self.lastPushTime] <= kFMAPushCorrelationWindowSeconds);
    // A device push must not validate a friends locate event (and vice versa). Without this
    // check, opening the local Find My app shortly after an unrelated findmydeviced push can
    // turn fmfd's local refresh into a false friends alert.
    if (hasRecentPush && self.lastPushType.length > 0 &&
        ![self.lastPushType isEqualToString:kFMATrackTypeGeneric] &&
        ![eventTrackType isEqualToString:kFMATrackTypeGeneric] &&
        ![self.lastPushType isEqualToString:eventTrackType]) {
        hasRecentPush = NO;
    }
    BOOL hasRecentModerateB = (self.lastModerateSignalTime != nil &&
                               [now timeIntervalSinceDate:self.lastModerateSignalTime] >= 0 &&
                               [now timeIntervalSinceDate:self.lastModerateSignalTime] <= kFMALocationCorrelationWindowSeconds);
    BOOL hasRecentC = (self.lastLocationdSignalTime != nil &&
                       [now timeIntervalSinceDate:self.lastLocationdSignalTime] >= 0 &&
                       [now timeIntervalSinceDate:self.lastLocationdSignalTime] <= kFMALocationCorrelationWindowSeconds);
    BOOL hasRecentSecureCommand = (self.lastSecureLocationsCommandTime != nil &&
                                   [now timeIntervalSinceDate:self.lastSecureLocationsCommandTime] >= 0 &&
                                   [now timeIntervalSinceDate:self.lastSecureLocationsCommandTime] <= kFMAPushCorrelationWindowSeconds);
    BOOL secureStartCorrelated = (hitSecureLocationsStart && hasRecentSecureCommand);

    BOOL shouldTrigger = NO;
    NSString *confidence = @"medium";
    NSString *suppressionReason = nil;
    NSMutableArray<NSString *> *matched = [NSMutableArray array];

    switch (self.config.sensitivity) {
        case FMASensitivityStrict: {
            // Strict only trusts explicit commands: strong locate evidence that follows a
            // same-type push, or the Secure Locations command-push chain. Ordinary activity is
            // not enough here.
            if (secureStartCorrelated || (hasRecentPush && hitSignalBStrong)) {
                shouldTrigger = YES;
                confidence = @"high";
            }
            break;
        }
        case FMASensitivityBalanced: {
            if (secureStartCorrelated || (hasRecentPush && hitSignalBStrong)) {
                shouldTrigger = YES;
                confidence = @"high";
            } else if (hasRecentPush && (hitSignalBModerate || hitSignalC)) {
                // Push + ordinary activity is real evidence, but not command-level evidence.
                shouldTrigger = YES;
                confidence = @"medium";
            } else if (hitSignalA && (FMATimeIsNear(self.lastModerateSignalTime, now, kFMAOutOfOrderToleranceSeconds) ||
                                      FMATimeIsNear(self.lastLocationdSignalTime, now, kFMAOutOfOrderToleranceSeconds))) {
                // The push line was delivered after the activity it caused; only a nearly
                // simultaneous pair counts, anything older is unrelated to this push.
                shouldTrigger = YES;
                confidence = @"medium";
            } else if (hitSignalBStrong && (!hitSecureLocationsStart || hasRecentPush)) {
                shouldTrigger = YES;
                confidence = @"high";
            } else if ((hitSignalBModerate && hasRecentC) || (hitSignalC && hasRecentModerateB)) {
                shouldTrigger = YES;
                confidence = @"medium";
            }
            break;
        }
        case FMASensitivitySensitive: {
            shouldTrigger = YES;
            confidence = (hitSignalBStrong || (hasRecentPush && (hitSignalBModerate || hitSignalC))) ? @"high" : @"low";
            break;
        }
    }

    // Resolve best track type from correlated push if current type is generic
    if ([eventTrackType isEqualToString:kFMATrackTypeGeneric] && self.lastPushType.length > 0 && hasRecentPush) {
        eventTrackType = self.lastPushType;
    }

    // A remote locate command originates from the server; opening the local Find My app does not
    // produce one. Such evidence must bypass self-open suppression, otherwise a command that
    // arrives just after the user opens Find My is silently lost.
    BOOL remoteCommandEvidence = secureStartCorrelated ||
        (hitSignalBStrong && [procLower isEqualToString:@"findmydeviced"]);

    if (shouldTrigger && self.config.ignoreSelfFindMy) {
        BOOL suppressForSelfOpen = NO;
        NSTimeInterval sinceForeground = self.lastSelfFindMyForegroundTime
            ? [now timeIntervalSinceDate:self.lastSelfFindMyForegroundTime] : -1;
        NSTimeInterval sinceBackground = self.lastSelfFindMyBackgroundTime
            ? [now timeIntervalSinceDate:self.lastSelfFindMyBackgroundTime] : -1;
        if (self.selfFindMyForeground) {
            // Keep suppressing while the app is open, with a cap in case the background line was
            // never delivered.
            if (sinceForeground >= 0 && sinceForeground <= kFMASelfOpenForegroundCapSeconds) {
                suppressForSelfOpen = YES;
            }
        } else if (sinceBackground >= 0 && sinceBackground <= kFMASelfOpenBackgroundGraceSeconds) {
            suppressForSelfOpen = YES;
        } else if (self.lastSelfFindMyOpenTime != nil && self.lastSelfFindMyBackgroundTime == nil) {
            // Legacy fallback for captures/markers that never establish a background transition.
            NSTimeInterval sinceSelf = [now timeIntervalSinceDate:self.lastSelfFindMyOpenTime];
            if (sinceSelf >= 0 && sinceSelf <= kFMASelfOpenWindowSeconds) {
                suppressForSelfOpen = YES;
            }
        }
        if (suppressForSelfOpen && !remoteCommandEvidence) {
            shouldTrigger = NO;
            suppressionReason = @"suppressed-self-open";
        }
    }

    if (shouldTrigger) {
        // Cooldown deduplication per track type
        NSDate *lastAlert = self.lastAlertTimeByType[eventTrackType];
        if (lastAlert != nil && self.config.cooldownSeconds > 0) {
            NSTimeInterval elapsed = [now timeIntervalSinceDate:lastAlert];
            if (elapsed >= 0 && elapsed < self.config.cooldownSeconds) {
                shouldTrigger = NO;
                suppressionReason = @"suppressed-cooldown";
            }
        }
    }

    if (shouldTrigger && remoteCommandEvidence) {
        // One locate session retries its command roughly every minute. Keep one alert for the
        // retry burst; a different track type has its own dedupe bucket.
        NSDate *lastRemoteAlert = self.lastRemoteCommandAlertTimeByType[eventTrackType];
        if (lastRemoteAlert != nil) {
            NSTimeInterval elapsed = [now timeIntervalSinceDate:lastRemoteAlert];
            if (elapsed >= 0 && elapsed < kFMARemoteCommandDedupeSeconds) {
                shouldTrigger = NO;
                suppressionReason = @"suppressed-remote-dedupe";
            }
        }
    }

    if (self.config.includeDebugLogs && isSecureLocationsEvent &&
        ([msgLower containsString:@"startlocationmonitoring"] ||
         [msgLower containsString:@"received location command push"])) {
        long long selfMs = self.lastSelfFindMyOpenTime
            ? (long long)([now timeIntervalSinceDate:self.lastSelfFindMyOpenTime] * 1000.0) : -1;
        long long bgMs = self.lastSelfFindMyBackgroundTime
            ? (long long)([now timeIntervalSinceDate:self.lastSelfFindMyBackgroundTime] * 1000.0) : -1;
        NSDate *lastAlertDate = self.lastAlertTimeByType[eventTrackType];
        long long alertMs = lastAlertDate
            ? (long long)([now timeIntervalSinceDate:lastAlertDate] * 1000.0) : -1;
        long long cmdMs = self.lastSecureLocationsCommandTime
            ? (long long)([now timeIntervalSinceDate:self.lastSecureLocationsCommandTime] * 1000.0) : -1;
        os_log_with_type(OS_LOG_DEFAULT, OS_LOG_TYPE_DEFAULT,
                         "FindMyAlert secure type=%{public}@ pushType=%{public}@ push=%d strong=%d start=%d selfMs=%lld fg=%d bgMs=%lld remote=%d alertMs=%lld cmdMs=%lld corr=%d trigger=%d sens=%ld msg=%{public}@",
                         eventTrackType, self.lastPushType ?: @"", hasRecentPush,
                         hitSignalBStrong, hitSecureLocationsStart, selfMs,
                         self.selfFindMyForeground, bgMs, remoteCommandEvidence,
                         alertMs, cmdMs,
                         secureStartCorrelated, shouldTrigger, (long)self.config.sensitivity, msg);
    }

    NSDate *previousAlertTime = nil;
    NSDate *previousRemoteCommandAlertTime = nil;
    if (shouldTrigger) {
        previousAlertTime = self.lastAlertTimeByType[eventTrackType];
        previousRemoteCommandAlertTime = self.lastRemoteCommandAlertTimeByType[eventTrackType];
        self.lastAlertTimeByType[eventTrackType] = now;
        if (remoteCommandEvidence) {
            self.lastRemoteCommandAlertTimeByType[eventTrackType] = now;
        }
        if (hasRecentPush && self.lastPushLine && ![self.lastPushLine isEqualToString:formattedLine]) {            [matched addObject:self.lastPushLine];
        }
        if (hasRecentModerateB && self.lastModerateSignalLine && ![self.lastModerateSignalLine isEqualToString:formattedLine]) {
            [matched addObject:self.lastModerateSignalLine];
        }
        if (hasRecentC && self.lastLocationdSignalLine && ![self.lastLocationdSignalLine isEqualToString:formattedLine]) {
            [matched addObject:self.lastLocationdSignalLine];
        }
        [matched addObject:formattedLine];
    } else {
        [matched addObject:formattedLine];
    }

    FMADetectionResult *result = [[FMADetectionResult alloc] init];
    result.triggered = shouldTrigger;
    result.isRelevantRawLog = relevantRaw;
    result.trackType = eventTrackType;
    result.confidence = confidence;
    result.verdict = shouldTrigger ? @"triggered" : (suppressionReason ?: @"no-trigger");
    result.process = process;
    result.summary = summary;
    result.matchedLines = matched;
    result.timestamp = now;
    result.previousAlertTime = previousAlertTime;
    result.previousRemoteCommandAlertTime = previousRemoteCommandAlertTime;
    result.remoteCommandEvidence = remoteCommandEvidence;
    return result;
}

- (void)noteDeliveryResult:(BOOL)success forResult:(FMADetectionResult *)result {
    // The cooldown/dedupe is recorded when the trigger is decided so that a burst of log lines
    // cannot produce several alerts; if the notification never made it out, undo only this
    // result's entries and let the next retried command try again.
    if (success || result == nil || result.trackType.length == 0) return;
    NSString *type = result.trackType;
    NSDate *currentAlert = self.lastAlertTimeByType[type];
    if (currentAlert != nil && [currentAlert isEqualToDate:result.timestamp]) {
        if (result.previousAlertTime != nil) {
            self.lastAlertTimeByType[type] = result.previousAlertTime;
        } else {
            [self.lastAlertTimeByType removeObjectForKey:type];
        }
    }
    if (result.remoteCommandEvidence) {
        NSDate *currentRemote = self.lastRemoteCommandAlertTimeByType[type];
        if (currentRemote != nil && [currentRemote isEqualToDate:result.timestamp]) {
            if (result.previousRemoteCommandAlertTime != nil) {
                self.lastRemoteCommandAlertTimeByType[type] = result.previousRemoteCommandAlertTime;
            } else {
                [self.lastRemoteCommandAlertTimeByType removeObjectForKey:type];
            }
        }
    }
}

- (NSString *)applyPlaceholdersToTemplate:(NSString *)tpl
                                trackType:(NSString *)trackType
                                  process:(NSString *)process
                                   detail:(NSString *)detail
                                timestamp:(NSDate *)timestamp {
    if (tpl.length == 0) return @"";

    static NSDateFormatter *timeFmt = nil;
    static NSDateFormatter *dateFmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        timeFmt = [[NSDateFormatter alloc] init];
        timeFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        timeFmt.dateFormat = @"HH:mm:ss";

        dateFmt = [[NSDateFormatter alloc] init];
        dateFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        dateFmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });

    NSString *typeDisplay = [FMADetectionEngine displayNameForTrackType:trackType];
    NSString *timeStr = [timeFmt stringFromDate:timestamp];
    NSString *dateStr = [dateFmt stringFromDate:timestamp];

    NSString *out = tpl;
    out = [out stringByReplacingOccurrencesOfString:@"{type}" withString:typeDisplay];
    out = [out stringByReplacingOccurrencesOfString:@"{time}" withString:timeStr ?: @""];
    out = [out stringByReplacingOccurrencesOfString:@"{date}" withString:dateStr ?: @""];
    out = [out stringByReplacingOccurrencesOfString:@"{process}" withString:process ?: @""];
    out = [out stringByReplacingOccurrencesOfString:@"{detail}" withString:detail ?: @""];
    return out;
}

- (void)renderNotificationForType:(NSString *)trackType
                          process:(NSString *)process
                           detail:(NSString *)detail
                        timestamp:(NSDate *)timestamp
                         outTitle:(NSString * _Nonnull * _Nonnull)outTitle
                      outSubtitle:(NSString * _Nonnull * _Nonnull)outSubtitle
                          outBody:(NSString * _Nonnull * _Nonnull)outBody {
    NSDate *ts = timestamp ?: [NSDate date];
    NSString *titleTpl = self.config.notificationTitle ?: @"";
    NSString *subtitleTpl = self.config.notificationSubtitle ?: @"";
    NSString *bodyTpl = self.config.notificationBody ?: @"";

    if (self.config.useSeparateTemplates) {
        if ([trackType isEqualToString:kFMATrackTypeDevice]) {
            if (self.config.deviceTitle.length > 0) titleTpl = self.config.deviceTitle;
            if (self.config.deviceBody.length > 0) bodyTpl = self.config.deviceBody;
        } else if ([trackType isEqualToString:kFMATrackTypeFriends]) {
            if (self.config.friendsTitle.length > 0) titleTpl = self.config.friendsTitle;
            if (self.config.friendsBody.length > 0) bodyTpl = self.config.friendsBody;
        }
    }

    *outTitle = [self applyPlaceholdersToTemplate:titleTpl trackType:trackType process:process detail:detail timestamp:ts];
    *outSubtitle = [self applyPlaceholdersToTemplate:subtitleTpl trackType:trackType process:process detail:detail timestamp:ts];
    *outBody = [self applyPlaceholdersToTemplate:bodyTpl trackType:trackType process:process detail:detail timestamp:ts];
}

@end
