#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSString * const kFMAStateDir;
FOUNDATION_EXPORT NSString * const kFMAConfigPath;
FOUNDATION_EXPORT NSString * const kFMAEventsPath;
FOUNDATION_EXPORT NSString * const kFMARawLogsPath;
FOUNDATION_EXPORT NSString * const kFMACapturePath;
FOUNDATION_EXPORT NSString * const kFMADaemonPidPath;
FOUNDATION_EXPORT NSString * const kFMADaemonLockPath;
FOUNDATION_EXPORT NSString * const kFMADaemonStatusPath;
FOUNDATION_EXPORT NSString * const kFMADaemonLogPath;

FOUNDATION_EXPORT NSString * const kFMABundleIdentifier;
FOUNDATION_EXPORT NSString * const kFMADarwinConfigChanged;
FOUNDATION_EXPORT NSString * const kFMADarwinEventPosted;
FOUNDATION_EXPORT NSString * const kFMADarwinTestNotify;
FOUNDATION_EXPORT NSString * const kFMADarwinClearRawLogs;

FOUNDATION_EXPORT NSString * const kFMATrackTypeDevice;
FOUNDATION_EXPORT NSString * const kFMATrackTypeFriends;
FOUNDATION_EXPORT NSString * const kFMATrackTypeGeneric;

typedef NS_ENUM(NSInteger, FMASensitivity) {
    FMASensitivityStrict = 0,
    FMASensitivityBalanced = 1,
    FMASensitivitySensitive = 2
};

@interface FMAConfig : NSObject

@property (nonatomic, copy) NSString *notificationTitle;
@property (nonatomic, copy) NSString *notificationSubtitle;
@property (nonatomic, copy) NSString *notificationBody;
@property (nonatomic, assign) BOOL useSeparateTemplates;
@property (nonatomic, copy) NSString *deviceTitle;
@property (nonatomic, copy) NSString *deviceBody;
@property (nonatomic, copy) NSString *friendsTitle;
@property (nonatomic, copy) NSString *friendsBody;
@property (nonatomic, assign) BOOL soundEnabled;
@property (nonatomic, assign) BOOL timeSensitive;
@property (nonatomic, assign) BOOL systemAlertFallback;
@property (nonatomic, assign) FMASensitivity sensitivity;
@property (nonatomic, assign) NSTimeInterval cooldownSeconds;
/// Epoch seconds until which the daemon records a calibration capture; 0 when off.
@property (nonatomic, assign) NSTimeInterval captureUntil;
@property (nonatomic, assign) BOOL ignoreSelfFindMy;
/// Per-type notification switches (both default to YES). A disabled type is still classified
/// but never triggers, and it does not consume the cooldown slot, so re-enabling it takes
/// effect on the next event.
@property (nonatomic, assign) BOOL notifyDevice;
@property (nonatomic, assign) BOOL notifyFriends;
@property (nonatomic, assign) BOOL includeDebugLogs;
@property (nonatomic, copy) NSArray<NSString *> *extraKeywords;

+ (instancetype)defaultConfig;
+ (instancetype)loadFromFile:(NSString *)path;
+ (instancetype)configFromDictionary:(NSDictionary *)dict;
- (NSDictionary *)toDictionary;

@end

@interface FMADetectionResult : NSObject

@property (nonatomic, assign) BOOL triggered;
@property (nonatomic, assign) BOOL isRelevantRawLog;
@property (nonatomic, copy) NSString *trackType;
@property (nonatomic, copy) NSString *confidence;
/// How this event was handled: triggered / suppressed-self-open / suppressed-cooldown /
/// no-trigger / push-evidence / no-hit. Used by the calibration capture.
@property (nonatomic, copy) NSString *verdict;
@property (nonatomic, copy) NSString *process;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic, copy) NSArray<NSString *> *matchedLines;
@property (nonatomic, strong) NSDate *timestamp;

@end

@interface FMADetectionEngine : NSObject

@property (nonatomic, strong) FMAConfig *config;
/// Why the last call returned nil (empty when it returned a result): noise / aps-noise /
/// self-open-marker / self-background-marker / unwatched-process / irrelevant / invalid-process.
/// Used by the capture.
@property (nonatomic, copy, readonly) NSString *lastDropReason;

- (instancetype)initWithConfig:(FMAConfig *)config;

/// Called by the daemon after a notification delivery attempt. A failed delivery rolls back the
/// cooldown and remote-command dedupe recorded for this result, so the next retried command can
/// notify instead of being blocked by a notification that never appeared.
- (void)noteDeliveryResult:(BOOL)success forResult:(FMADetectionResult *)result;

- (nullable FMADetectionResult *)processLogEventWithProcess:(NSString *)process
                                                  subsystem:(nullable NSString *)subsystem
                                                   category:(nullable NSString *)category
                                                    message:(nullable NSString *)message
                                                  timestamp:(nullable NSDate *)timestamp;

- (void)renderNotificationForType:(NSString *)trackType
                          process:(NSString *)process
                           detail:(NSString *)detail
                        timestamp:(NSDate *)timestamp
                         outTitle:(NSString * _Nonnull * _Nonnull)outTitle
                      outSubtitle:(NSString * _Nonnull * _Nonnull)outSubtitle
                          outBody:(NSString * _Nonnull * _Nonnull)outBody;

+ (NSString *)displayNameForTrackType:(NSString *)trackType;

@end

NS_ASSUME_NONNULL_END
