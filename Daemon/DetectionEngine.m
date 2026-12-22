#import "DetectionEngine.h"
#import <math.h>
#import <os/log.h>

NSString * const kFMAStateDir = @"/var/mobile/Library/Preferences/FindMyAlert";
NSString * const kFMAConfigPath = @"/var/mobile/Library/Preferences/FindMyAlert/config.json";
NSString * const kFMAEventsPath = @"/var/mobile/Library/Preferences/FindMyAlert/events.jsonl";
NSString * const kFMARawLogsPath = @"/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl";
NSString * const kFMACapturePath = @"/var/mobile/Library/Preferences/FindMyAlert/capture.jsonl";
NSString * const kFMADaemonPidPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.pid";
NSString * const kFMADaemonLockPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.lock";
NSString * const kFMADaemonStatusPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json";

NSString * const kFMABundleIdentifier = @"com.findmyalert.app";
NSString * const kFMADarwinConfigChanged = @"com.findmyalert.app.configChanged";
NSString * const kFMADarwinEventPosted = @"com.findmyalert.app.event";
NSString * const kFMADarwinTestNotify = @"com.findmyalert.app.testNotify";
NSString * const kFMADarwinClearRawLogs = @"com.findmyalert.app.clearRawLogs";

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
    cfg.notifyDevice = YES;
    cfg.notifyFriends = YES;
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
    cfg.notifyDevice = FMABoolOrDefault(dict[@"notifyDevice"], cfg.notifyDevice);
    cfg.notifyFriends = FMABoolOrDefault(dict[@"notifyFriends"], cfg.notifyFriends);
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
        @"notifyDevice": @(self.notifyDevice),
        @"notifyFriends": @(self.notifyFriends),
        @"includeDebugLogs": @(self.includeDebugLogs),
        @"extraKeywords": self.extraKeywords ?: @[]
    };
}

@end

@interface FMADetectionResult ()
/// The cooldown value in place before this result was recorded, so a failed delivery can roll it
/// back and let the next retried command notify.
@property (nonatomic, strong, nullable) NSDate *previousAlertTime;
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
@property (nonatomic, strong, nullable) NSDate *lastFMFLocalClientSessionTime;
@property (nonatomic, strong, nullable) NSDate *lastSecureLocationsCommandTime;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *lastAlertTimeByType;
@end

@implementation FMADetectionEngine

- (instancetype)initWithConfig:(FMAConfig *)config {
    self = [super init];
    if (self) {
        _config = config ?: [FMAConfig defaultConfig];
        _lastAlertTimeByType = [NSMutableDictionary dictionary];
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

static BOOL FMALowerStringContainsLiteral(NSString *haystackLower, NSString *literalLower) {
    if (haystackLower.length == 0 || literalLower.length == 0) return NO;
    return [haystackLower rangeOfString:literalLower options:NSLiteralSearch].location != NSNotFound;
}

static BOOL FMALowerStringContainsAny(NSString *haystackLower, NSArray<NSString *> *lowerNeedles) {
    if (haystackLower.length == 0) return NO;
    for (NSString *needle in lowerNeedles) {
        if (needle.length > 0 && [haystackLower rangeOfString:needle options:NSLiteralSearch].location != NSNotFound) {
            return YES;
        }
    }
    return NO;
}

static NSArray<NSString *> *FMABackgroundTransitionKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"didenterbackground",
            @"setting process visibility to: background",
            @"setting process visibility to: unknown"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMAForegroundTransitionKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"willenterforeground",
            @"didbecomeactive",
            @"setting process visibility to: foreground",
            @"workspace assertion state did change: foreground",
            @"activating foreground application"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMADeviceStrongKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"locatecommand", @"fmdlocate", @"fmdcommandhandlerlocate", @"startlocating",
            @"handleincomingmessage",
            @"didreceivemessagefortopic", @"pushmessage", @"sendcurrentlocation",
            @"playsound", @"lostmode", @"remotelocate", @"fetchlocation"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMAFriendsStrongKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"didreceivemessagefortopic", @"handlepush", @"refreshlocation",
            @"publishlocation", @"sendlocation", @"fetchlocation", @"locationrequest",
            @"startlocating", @"offerlocation", @"fmfserver", @"locaterequest"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMAAllStrongKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableOrderedSet<NSString *> *merged = [NSMutableOrderedSet orderedSetWithArray:FMADeviceStrongKeywords()];
        [merged addObjectsFromArray:FMAFriendsStrongKeywords()];
        keywords = [merged.array copy];
    });
    return keywords;
}

static NSArray<NSString *> *FMANoiseKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"heartbeat", @"keyroll", @"spbeacon", @"beaconing", @"airtag",
            @"bluetooth", @"btle", @"battery", @"cleanup", @"expire",
            @"offlinefinding", @"crowdsourced", @"accessory", @"ba_", @"advertisement",
            @"active transactions", @"got ba status", @"cleaning up", @"keep-alive-on-dirty"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMAPushReceiptKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[
            @"received aps message", @"received message for topic",
            @"didreceivemessagefortopic", @"aps message on topic",
            @"pushmessage", @"handlepush",
            @"apsxpcdelivermessageevent", @"created apsincomingmessage"
        ];
    });
    return keywords;
}

static NSArray<NSString *> *FMAModerateKeywords(void) {
    static NSArray<NSString *> *keywords = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keywords = @[@"locate", @"location", @"startupdatinglocation"];
    });
    return keywords;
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

    BOOL isSpringBoardOrRbd = ([process caseInsensitiveCompare:@"SpringBoard"] == NSOrderedSame ||
                               [process caseInsensitiveCompare:@"runningboardd"] == NSOrderedSame);
    BOOL isFindMyDeviced = (!isSpringBoardOrRbd &&
                            [process caseInsensitiveCompare:@"findmydeviced"] == NSOrderedSame);
    BOOL isFmfd = (!isSpringBoardOrRbd && !isFindMyDeviced &&
                   [process caseInsensitiveCompare:@"fmfd"] == NSOrderedSame);
    BOOL isFindMyLocateAgent = (!isSpringBoardOrRbd && !isFindMyDeviced && !isFmfd &&
                                [process caseInsensitiveCompare:@"findmylocateagent"] == NSOrderedSame);
    BOOL isFindMyDaemon = (isFindMyDeviced || isFmfd || isFindMyLocateAgent);

    if (!isSpringBoardOrRbd && !isFindMyDaemon) {
        self.lastDropReason = @"unwatched-process";
        return nil;
    }

    NSDate *now = timestamp ?: [NSDate date];
    NSString *subLower = subsystem.length > 0 ? subsystem.lowercaseString : @"";
    NSString *catLower = category.length > 0 ? category.lowercaseString : @"";
    NSString *msg = message ?: @"";
    NSString *msgLower = msg.length > 0 ? msg.lowercaseString : @"";

    // Self-open FindMy state. The Find My app process itself is not subscribed (its lifecycle is
    // covered by SpringBoard's com.apple.FrontBoard lines); only SpringBoard / runningboardd
    // lines that mention the app can change the state. A fixed "opened N seconds ago" window
    // could not tell "still open" from "opened recently", so explicit transitions are tracked
    // instead; routine lines that mention the app do not change the state.
    if (isSpringBoardOrRbd) {
        if (FMALowerStringContainsLiteral(msgLower, @"com.apple.findmy") ||
            FMALowerStringContainsLiteral(subLower, @"com.apple.findmy") ||
            FMALowerStringContainsLiteral(catLower, @"com.apple.findmy")) {
            NSString *combinedLower = [NSString stringWithFormat:@"%@ %@ %@", subLower, catLower, msgLower];
            // Precise lifecycle phrases. A raw "background" / "foreground" substring is too broad here:
            // SpringBoard logs things like "Shared Background Assertion 2 for com.apple.findmy" and the
            // Find My app logs routine networking lines that mention these words without a transition.
            // Real-device captures (iOS 15.4) show the Find My app going to the background as
            // "Setting process visibility to: Unknown" (not "Background"), so both end the self-open state.
            if (FMALowerStringContainsAny(combinedLower, FMABackgroundTransitionKeywords())) {
                self.selfFindMyForeground = NO;
                self.lastSelfFindMyBackgroundTime = now;
                self.lastDropReason = @"self-background-marker";
                return nil;
            }
            // SpringBoard also logs assertion releases that mention "ForegroundFocal" with
            // acquireAssertion = NO; those end the foreground assertion and must not be treated as a
            // foreground transition. Excluding the release form is safer than requiring = YES because
            // real-device lines may omit the acquireAssertion suffix entirely.
            BOOL isAssertionRelease = (FMALowerStringContainsLiteral(combinedLower, @"acquireassertion = no") ||
                                       FMALowerStringContainsLiteral(combinedLower, @"acquireassertion=no"));
            if (!isAssertionRelease && FMALowerStringContainsAny(combinedLower, FMAForegroundTransitionKeywords())) {
                self.selfFindMyForeground = YES;
                self.lastSelfFindMyForegroundTime = now;
                self.lastSelfFindMyOpenTime = now;
                self.lastDropReason = @"self-open-marker";
                return nil;
            }
            // A com.apple.findmy line without a lifecycle verb (socket shutdown, assertions) is not
            // a state change; drop as an unwatched process.
        }
        self.lastDropReason = @"unwatched-process";
        return nil;
    }

    BOOL hasExtraKeyword = (self.config.extraKeywords.count > 0 &&
                            [FMADetectionEngine string:msgLower containsAny:self.config.extraKeywords]);

    // Internal CoreLocation / defaults / extensions bookkeeping is dropped by default so routine
    // callbacks (such as readLostModeAccessoriesList under extensions) do not trigger false alerts;
    // user-configured extraKeywords still win over this filter. Checked before the strong-keyword
    // scan so routine locationd/CLConnection chatter exits cheaply.
    BOOL isInternalLocationCallback = !hasExtraKeyword &&
        ([subLower hasPrefix:@"com.apple.locationd"] ||
         [subLower hasPrefix:@"com.apple.locationsupport"] ||
         [subLower hasPrefix:@"com.apple.defaults"] ||
         [catLower isEqualToString:@"locations"] ||
         [catLower isEqualToString:@"extensions"] ||
         [msgLower hasPrefix:@"cl:"] ||
         [msgLower hasPrefix:@"clconnection"] ||
         FMALowerStringContainsLiteral(msgLower, @"cllocationmanager") ||
         FMALowerStringContainsLiteral(msgLower, @"clconnection::") ||
         FMALowerStringContainsLiteral(msgLower, @"fmgeolocatable") ||
         FMALowerStringContainsLiteral(msgLower, @"unhandled location type") ||
         FMALowerStringContainsLiteral(msgLower, @"received location with position type"));
    if (isInternalLocationCallback) {
        self.lastDropReason = @"noise";
        return nil;
    }

    // Explicit strong remote locate commands bypass benign noise filtering
    BOOL hasExplicitStrong = FMALowerStringContainsAny(msgLower, FMAAllStrongKeywords());

    // Find My daemons emit a steady stream of system bookkeeping under networking, biometry,
    // XPC activity, container and security subsystems. Real-device captures (8 minutes idle)
    // showed these never carry a locate signal while filling the "recent relevant logs" view;
    // explicit strong keywords and user extra keywords still win over this filter.
    BOOL isSystemBookkeeping = !hasExplicitStrong && !hasExtraKeyword &&
        ([subLower hasPrefix:@"com.apple.network"] ||
         [subLower hasPrefix:@"com.apple.biometrickit"] ||
         [subLower hasPrefix:@"com.apple.xpc.activity"] ||
         [subLower hasPrefix:@"com.apple.cfnetwork"] ||
         [subLower hasPrefix:@"com.apple.containermanager"] ||
         [subLower hasPrefix:@"com.apple.securityd"] ||
         [subLower hasPrefix:@"com.apple.iokit"]);
    if (isSystemBookkeeping) {
        self.lastDropReason = @"noise";
        return nil;
    }

    // Noise filtering for routine background heartbeats / AirTag beaconing
    if (!hasExplicitStrong && !hasExtraKeyword) {
        NSArray<NSString *> *noiseKeywords = FMANoiseKeywords();
        if (FMALowerStringContainsAny(msgLower, noiseKeywords) ||
            FMALowerStringContainsAny(subLower, noiseKeywords) ||
            FMALowerStringContainsAny(catLower, noiseKeywords)) {
            self.lastDropReason = @"noise";
            return nil;
        }
    }

    // Determine whether this log line is relevant enough for Raw Log display
    BOOL relevantRaw = YES;

    // FMCore emits extra APS activity lines alongside the real APS receipt. They are not
    // locate signals; dropping them also prevents them from overwriting the more specific
    // Secure Locations push type recorded a few milliseconds earlier.
    BOOL isApsHandlingNoise =
        (FMALowerStringContainsLiteral(msgLower, @"aps message received") ||
         FMALowerStringContainsLiteral(msgLower, @"push message received") ||
         FMALowerStringContainsLiteral(msgLower, @"handling push without intent") ||
         FMALowerStringContainsLiteral(msgLower, @"checking for a handler") ||
         FMALowerStringContainsLiteral(msgLower, @"found delegate with matching topic"));
    if (isApsHandlingNoise) {
        self.lastDropReason = @"aps-noise";
        return nil;
    }

    NSString *formattedLine = [NSString stringWithFormat:@"[%@] %@", process, msg];

    // APS delivery callbacks are push evidence only. They arrive for every Find My push and
    // must not fire a device alert by themselves; the follow-up locate / Secure Locations log
    // decides whether this is a device lookup or a contact lookup.
    BOOL isPushReceiptLog = FMALowerStringContainsAny(msgLower, FMAPushReceiptKeywords());
    BOOL isPushOnlyLog = isPushReceiptLog || [subLower hasPrefix:@"com.apple.apsd"];
    if (isPushOnlyLog) {
        NSString *pushType = isFindMyDeviced
            ? kFMATrackTypeDevice
            : kFMATrackTypeFriends;
        self.lastPushTime = now;
        self.lastPushType = pushType;
        self.lastPushLine = formattedLine;
    }

    BOOL isSecureLocationsEvent = (isFindMyDeviced &&
        (FMALowerStringContainsLiteral(msgLower, @"securelocation") ||
         FMALowerStringContainsLiteral(subLower, @"securelocation") ||
         FMALowerStringContainsLiteral(catLower, @"securelocation") ||
         FMALowerStringContainsLiteral(msgLower, @"startlocationmonitoring") ||
         FMALowerStringContainsLiteral(msgLower, @"received location command push") ||
         FMALowerStringContainsLiteral(msgLower, @"received location payload push")));

    // fmfd logs "Added client session" when the local Find My app connects. The refresh that
    // follows belongs to the app's own UI refresh, not to a remote locate request.
    if (isFmfd && FMALowerStringContainsLiteral(msgLower, @"added client session")) {
        self.lastFMFLocalClientSessionTime = now;
    }

    BOOL hitSignalBStrong = NO;
    BOOL hitBuiltInDeviceStrong = NO;
    BOOL hitSignalBModerate = NO;
    BOOL hitSecureLocationsStart = NO;
    NSString *eventTrackType = kFMATrackTypeGeneric;
    NSString *summary = @"";

    // Signal: Find My daemon locating activity
    if (isFindMyDeviced) {
        if (!isPushOnlyLog) {
            if (isSecureLocationsEvent) {
                // iOS 15.4 routes Find My "People / 联系人" requests through findmydeviced's
                // Secure Locations path instead of fmfd. Classify those logs as a contact lookup.
                eventTrackType = kFMATrackTypeFriends;
                if (FMALowerStringContainsLiteral(msgLower, @"received location command push") ||
                    FMALowerStringContainsLiteral(msgLower, @"received location payload push")) {
                    self.lastPushTime = now;
                    self.lastPushType = kFMATrackTypeFriends;
                    self.lastPushLine = formattedLine;
                    self.lastSecureLocationsCommandTime = now;
                }
                if (FMALowerStringContainsLiteral(msgLower, @"startlocationmonitoring")) {
                    hitSignalBStrong = YES;
                    hitSecureLocationsStart = YES;
                    summary = @"findmydeviced 启动联系人位置监控";
                } else if (hasExtraKeyword) {
                    hitSignalBStrong = YES;
                    summary = @"findmydeviced 命中自定义关键词";
                }
            } else {
                eventTrackType = kFMATrackTypeDevice;
                // Device alerts require an explicit locate/command keyword. Internal location
                // bookkeeping (defaults lookups, CLLocation callbacks, "Handling push...") also
                // contains words like "location"/"command" and must not trigger by itself.
                BOOL matchedDeviceStrong = hasExplicitStrong &&
                    FMALowerStringContainsAny(msgLower, FMADeviceStrongKeywords());
                if (matchedDeviceStrong || hasExtraKeyword) {
                    hitSignalBStrong = YES;
                    hitBuiltInDeviceStrong = matchedDeviceStrong;
                    summary = matchedDeviceStrong
                        ? @"findmydeviced 执行远程定位指令"
                        : @"findmydeviced 命中自定义关键词";
                }
            }
        }
    } else if (isFmfd || isFindMyLocateAgent) {
        if (!isPushOnlyLog) {
            eventTrackType = kFMATrackTypeFriends;
            // Only location activity counts as a moderate signal: refresh / push / command
            // describe message bookkeeping and fired on nearly every fmfd line.
            BOOL hasRecentLocalClientSession = (self.lastFMFLocalClientSessionTime != nil &&
                                                [now timeIntervalSinceDate:self.lastFMFLocalClientSessionTime] >= 0 &&
                                                [now timeIntervalSinceDate:self.lastFMFLocalClientSessionTime] <= 3.0);
            BOOL matchedFriendsStrong = hasExplicitStrong &&
                FMALowerStringContainsAny(msgLower, FMAFriendsStrongKeywords());
            if (matchedFriendsStrong || hasExtraKeyword) {
                hitSignalBStrong = YES;
                summary = [NSString stringWithFormat:@"%@ 响应位置共享查询", process];
            } else if (!hasRecentLocalClientSession &&
                       FMALowerStringContainsAny(msgLower, FMAModerateKeywords())) {
                hitSignalBModerate = YES;
                summary = [NSString stringWithFormat:@"%@ 定位活动", process];
            }
        }
    }
    if (!hitSignalBStrong && !hitSignalBModerate) {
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
            } else if (hasRecentPush && hitSignalBModerate) {
                // Push + ordinary activity is real evidence, but not command-level evidence.
                shouldTrigger = YES;
                confidence = @"medium";
            } else if (hitSignalBStrong && (!hitSecureLocationsStart || hasRecentPush)) {
                shouldTrigger = YES;
                confidence = @"high";
            }
            break;
        }
        case FMASensitivitySensitive: {
            shouldTrigger = YES;
            confidence = (hitSignalBStrong || (hasRecentPush && hitSignalBModerate)) ? @"high" : @"low";
            break;
        }
    }

    // Resolve best track type from correlated push if current type is generic
    if ([eventTrackType isEqualToString:kFMATrackTypeGeneric] && self.lastPushType.length > 0 && hasRecentPush) {
        eventTrackType = self.lastPushType;
    }

    // A remote locate command originates from the server; opening the local Find My app does not
    // produce one. Such evidence must bypass self-open suppression, otherwise a command that
    // arrives just after the user opens Find My is silently lost. User-supplied extraKeywords may
    // match local routine lines and must still respect self-open suppression.
    BOOL remoteCommandEvidence = secureStartCorrelated ||
        (hitBuiltInDeviceStrong && isFindMyDeviced);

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

    // Per-type notification switches. A disabled type is classified normally but never
    // notifies. Deciding this before the cooldown also means a suppressed event does not
    // occupy the cooldown slot, so re-enabling the type takes effect on the next event.
    // A generic type is not suppressed: with the current classification every trigger is
    // device or friends, and a future generic signal should not be silently swallowed.
    if (shouldTrigger) {
        BOOL typeDisabled =
            ([eventTrackType isEqualToString:kFMATrackTypeDevice] && !self.config.notifyDevice) ||
            ([eventTrackType isEqualToString:kFMATrackTypeFriends] && !self.config.notifyFriends);
        if (typeDisabled) {
            shouldTrigger = NO;
            suppressionReason = @"suppressed-disabled-type";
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

    if (self.config.includeDebugLogs && isSecureLocationsEvent &&
        (FMALowerStringContainsLiteral(msgLower, @"startlocationmonitoring") ||
         FMALowerStringContainsLiteral(msgLower, @"received location command push"))) {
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
    if (shouldTrigger) {
        previousAlertTime = self.lastAlertTimeByType[eventTrackType];
        self.lastAlertTimeByType[eventTrackType] = now;
        if (hasRecentPush && self.lastPushLine && ![self.lastPushLine isEqualToString:formattedLine]) {
            [matched addObject:self.lastPushLine];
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
