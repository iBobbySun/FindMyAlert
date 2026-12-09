#import "DetectionEngine.h"

NSString * const kFMAStateDir = @"/var/mobile/Library/Preferences/FindMyAlert";
NSString * const kFMAConfigPath = @"/var/mobile/Library/Preferences/FindMyAlert/config.json";
NSString * const kFMAEventsPath = @"/var/mobile/Library/Preferences/FindMyAlert/events.jsonl";
NSString * const kFMARawLogsPath = @"/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl";
NSString * const kFMADaemonPidPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.pid";
NSString * const kFMADaemonStatusPath = @"/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json";

NSString * const kFMABundleIdentifier = @"com.findmyalert.app";
NSString * const kFMADarwinConfigChanged = @"com.findmyalert.app.configChanged";
NSString * const kFMADarwinEventPosted = @"com.findmyalert.app.event";
NSString * const kFMADarwinTestNotify = @"com.findmyalert.app.testNotify";

NSString * const kFMATrackTypeDevice = @"findMyDevice";
NSString * const kFMATrackTypeFriends = @"findMyFriends";
NSString * const kFMATrackTypeGeneric = @"findMyGeneric";

static const NSTimeInterval kFMASelfOpenWindowSeconds = 12.0;
static const NSTimeInterval kFMAPushCorrelationWindowSeconds = 15.0;
static const NSTimeInterval kFMALocationCorrelationWindowSeconds = 10.0;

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
    cfg.deviceTitle = @"查找设备定位提醒";
    cfg.deviceBody = @"检测到「查找我的 iPhone」正在定位你的设备（{time}）";
    cfg.friendsTitle = @"好友查岗提醒";
    cfg.friendsBody = @"检测到「查找朋友」正在获取你的位置（{time}）";
    cfg.soundEnabled = YES;
    cfg.timeSensitive = YES;
    cfg.systemAlertFallback = NO;
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 30.0;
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
        @"ignoreSelfFindMy": @(self.ignoreSelfFindMy),
        @"includeDebugLogs": @(self.includeDebugLogs),
        @"extraKeywords": self.extraKeywords ?: @[]
    };
}

@end

@implementation FMADetectionResult
@end

@interface FMADetectionEngine ()
@property (nonatomic, strong, nullable) NSDate *lastSelfFindMyOpenTime;
@property (nonatomic, strong, nullable) NSDate *lastPushTime;
@property (nonatomic, copy, nullable) NSString *lastPushType;
@property (nonatomic, copy, nullable) NSString *lastPushLine;
@property (nonatomic, strong, nullable) NSDate *lastModerateSignalTime;
@property (nonatomic, copy, nullable) NSString *lastModerateSignalType;
@property (nonatomic, copy, nullable) NSString *lastModerateSignalLine;
@property (nonatomic, strong, nullable) NSDate *lastLocationdSignalTime;
@property (nonatomic, copy, nullable) NSString *lastLocationdSignalType;
@property (nonatomic, copy, nullable) NSString *lastLocationdSignalLine;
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
        return @"查找我的 iPhone";
    }
    if ([trackType isEqualToString:kFMATrackTypeFriends]) {
        return @"查找朋友";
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
    if (process.length == 0) return nil;
    NSDate *now = timestamp ?: [NSDate date];
    NSString *procLower = process.lowercaseString;
    NSString *subLower = (subsystem ?: @"").lowercaseString;
    NSString *catLower = (category ?: @"").lowercaseString;
    NSString *msg = message ?: @"";
    NSString *msgLower = msg.lowercaseString;
    NSString *combinedLower = [NSString stringWithFormat:@"%@ %@ %@", subLower, catLower, msgLower];

    // Self-open FindMy detection (used for suppression when user opens Find My app locally)
    if ([procLower isEqualToString:@"findmy"]) {
        self.lastSelfFindMyOpenTime = now;
        return nil;
    }
    BOOL hasNegativeLifecycle = [FMADetectionEngine string:combinedLower containsAny:@[@"inactive", @"deactivate", @"background", @"suspend", @"terminate", @"didenterbackground"]];
    BOOL hasPositiveLifecycle = [FMADetectionEngine string:combinedLower containsAny:@[@"foreground", @"launching", @"launch", @"activating", @"activate", @"willenterforeground", @"becameactive"]];
    if (([procLower isEqualToString:@"springboard"] || [procLower isEqualToString:@"runningboardd"]) &&
        [combinedLower containsString:@"com.apple.findmy"] &&
        !hasNegativeLifecycle &&
        hasPositiveLifecycle) {
        self.lastSelfFindMyOpenTime = now;
        return nil;
    }

    BOOL isFindMyDaemon = ([procLower isEqualToString:@"findmydeviced"] ||
                           [procLower isEqualToString:@"fmfd"] ||
                           [procLower isEqualToString:@"findmylocateagent"] ||
                           [procLower isEqualToString:@"findmybeaconingd"]);
    BOOL isApsd = [procLower isEqualToString:@"apsd"];
    BOOL isLocationd = [procLower isEqualToString:@"locationd"];

    if (!isFindMyDaemon && !isApsd && !isLocationd) {
        return nil;
    }

    // Explicit strong remote locate commands bypass benign noise filtering
    NSArray<NSString *> *deviceStrongKeywords = @[
        @"locatecommand", @"fmdlocate", @"startlocating", @"startlocationmonitoring",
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
    BOOL isNoisyRoutine = !hasExplicitStrong && !hasExtraKeyword &&
                          ([procLower isEqualToString:@"findmybeaconingd"] ||
                           [FMADetectionEngine string:combinedLower containsAny:noiseKeywords]);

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
        return nil;
    }

    NSString *formattedLine = [NSString stringWithFormat:@"[%@] %@", process, msg];

    // Remote push receipt logged by the Find My daemons themselves. On iOS the APS delivery for
    // Find My is often logged by fmfd / findmydeviced (not only by apsd), for example:
    //   "Received APS message (topic: com.apple.icloud.fmfd.aps) : {...}"
    // Treat it as push evidence so a subsequent locate/refresh activity within the correlation
    // window can trigger an alert.
    if (isFindMyDaemon) {
        NSArray<NSString *> *pushReceiptKeywords = @[
            @"received aps message", @"received message for topic",
            @"didreceivemessagefortopic", @"aps message on topic",
            @"pushmessage", @"handlepush"
        ];
        if ([FMADetectionEngine string:msgLower containsAny:pushReceiptKeywords]) {
            NSString *pushType = [procLower isEqualToString:@"findmydeviced"]
                ? kFMATrackTypeDevice
                : kFMATrackTypeFriends;
            self.lastPushTime = now;
            self.lastPushType = pushType;
            self.lastPushLine = formattedLine;
        }
    }

    BOOL hitSignalA = NO;
    BOOL hitSignalBStrong = NO;
    BOOL hitSignalBModerate = NO;
    BOOL hitSignalC = NO;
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
        eventTrackType = kFMATrackTypeDevice;
        NSArray<NSString *> *moderateKeywords = @[@"locate", @"location", @"currentlocation", @"command", @"push", @"aps"];
        if ([FMADetectionEngine string:msgLower containsAny:deviceStrongKeywords] || hasExtraKeyword) {
            hitSignalBStrong = YES;
            summary = @"findmydeviced 执行远程定位指令";
        } else if ([FMADetectionEngine string:msgLower containsAny:moderateKeywords]) {
            hitSignalBModerate = YES;
            self.lastModerateSignalTime = now;
            self.lastModerateSignalType = eventTrackType;
            self.lastModerateSignalLine = formattedLine;
            summary = @"findmydeviced 定位活动";
        }
    } else if ([procLower isEqualToString:@"fmfd"] || [procLower isEqualToString:@"findmylocateagent"]) {
        eventTrackType = kFMATrackTypeFriends;
        NSArray<NSString *> *moderateKeywords = @[@"locate", @"location", @"startupdatinglocation", @"refresh", @"push", @"command"];
        if ([FMADetectionEngine string:msgLower containsAny:friendsStrongKeywords] || hasExtraKeyword) {
            hitSignalBStrong = YES;
            summary = [NSString stringWithFormat:@"%@ 响应位置共享查询", process];
        } else if ([FMADetectionEngine string:msgLower containsAny:moderateKeywords]) {
            hitSignalBModerate = YES;
            self.lastModerateSignalTime = now;
            self.lastModerateSignalType = eventTrackType;
            self.lastModerateSignalLine = formattedLine;
            summary = [NSString stringWithFormat:@"%@ 定位活动", process];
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
            rawOnly.process = process;
            rawOnly.summary = @"";
            rawOnly.matchedLines = @[formattedLine];
            rawOnly.timestamp = now;
            return rawOnly;
        }
        return nil;
    }

    // Correlate recent signals across the sliding window
    BOOL hasRecentPush = (self.lastPushTime != nil &&
                          [now timeIntervalSinceDate:self.lastPushTime] >= 0 &&
                          [now timeIntervalSinceDate:self.lastPushTime] <= kFMAPushCorrelationWindowSeconds);
    BOOL hasRecentModerateB = (self.lastModerateSignalTime != nil &&
                               [now timeIntervalSinceDate:self.lastModerateSignalTime] >= 0 &&
                               [now timeIntervalSinceDate:self.lastModerateSignalTime] <= kFMALocationCorrelationWindowSeconds);
    BOOL hasRecentC = (self.lastLocationdSignalTime != nil &&
                       [now timeIntervalSinceDate:self.lastLocationdSignalTime] >= 0 &&
                       [now timeIntervalSinceDate:self.lastLocationdSignalTime] <= kFMALocationCorrelationWindowSeconds);

    BOOL shouldTrigger = NO;
    NSString *confidence = @"medium";
    NSMutableArray<NSString *> *matched = [NSMutableArray array];

    switch (self.config.sensitivity) {
        case FMASensitivityStrict: {
            if (hasRecentPush && (hitSignalBStrong || hitSignalBModerate || hitSignalC)) {
                shouldTrigger = YES;
                confidence = @"high";
            } else if (hitSignalA && (hasRecentModerateB || hasRecentC)) {
                shouldTrigger = YES;
                confidence = @"high";
            }
            break;
        }
        case FMASensitivityBalanced: {
            if (hasRecentPush && (hitSignalBStrong || hitSignalBModerate || hitSignalC)) {
                shouldTrigger = YES;
                confidence = @"high";
            } else if (hitSignalA && (hasRecentModerateB || hasRecentC)) {
                shouldTrigger = YES;
                confidence = @"high";
            } else if (hitSignalBStrong) {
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

    if (shouldTrigger) {
        // Check self-open suppression
        if (self.config.ignoreSelfFindMy && self.lastSelfFindMyOpenTime != nil) {
            NSTimeInterval sinceSelf = [now timeIntervalSinceDate:self.lastSelfFindMyOpenTime];
            if (sinceSelf >= 0 && sinceSelf <= kFMASelfOpenWindowSeconds) {
                shouldTrigger = NO;
            }
        }
    }

    if (shouldTrigger) {
        // Cooldown deduplication per track type
        NSDate *lastAlert = self.lastAlertTimeByType[eventTrackType];
        if (lastAlert != nil && self.config.cooldownSeconds > 0) {
            NSTimeInterval elapsed = [now timeIntervalSinceDate:lastAlert];
            if (elapsed >= 0 && elapsed < self.config.cooldownSeconds) {
                shouldTrigger = NO;
            }
        }
    }

    if (shouldTrigger) {
        self.lastAlertTimeByType[eventTrackType] = now;
        if (hasRecentPush && self.lastPushLine && ![self.lastPushLine isEqualToString:formattedLine]) {
            [matched addObject:self.lastPushLine];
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
    result.process = process;
    result.summary = summary;
    result.matchedLines = matched;
    result.timestamp = now;
    return result;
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
