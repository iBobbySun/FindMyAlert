#import <Foundation/Foundation.h>
#import <assert.h>
#import "../Daemon/DetectionEngine.h"

static void assertTrue(BOOL cond, const char *name) {
    if (!cond) {
        fprintf(stderr, "FAILED: %s\n", name);
        exit(1);
    }
    printf("PASS: %s\n", name);
}

static void testStrictBalancedSensitiveFindMyDevice(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700000000];

    // Strict mode: requires apsd + findmydeviced/locationd
    FMAConfig *strictCfg = [FMAConfig defaultConfig];
    strictCfg.sensitivity = FMASensitivityStrict;
    strictCfg.cooldownSeconds = 30;
    FMADetectionEngine *strictEngine = [[FMADetectionEngine alloc] initWithConfig:strictCfg];

    FMADetectionResult *r1 = [strictEngine processLogEventWithProcess:@"findmydeviced"
                                                             subsystem:@"com.apple.icloud.findmydeviced"
                                                              category:@"locate"
                                                               message:@"Handling locateCommand from push"
                                                             timestamp:t0];
    assertTrue(r1 != nil && !r1.triggered, "Strict mode does not trigger on findmydeviced alone without apsd");

    // Reset with apsd first, then findmydeviced
    FMADetectionEngine *strictEngine2 = [[FMADetectionEngine alloc] initWithConfig:strictCfg];
    FMADetectionResult *p1 = [strictEngine2 processLogEventWithProcess:@"apsd"
                                                              subsystem:@"com.apple.apsd"
                                                               category:@"push"
                                                                message:@"Received incoming push for topic com.apple.icloud.fmip"
                                                              timestamp:t0];
    assertTrue(p1 != nil && !p1.triggered, "Strict mode apsd alone waits for daemon activity");

    FMADetectionResult *p2 = [strictEngine2 processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"locate"
                                                                message:@"locateCommand startLocating"
                                                              timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(p2 != nil && p2.triggered, "Strict mode triggers on apsd + findmydeviced within 15s");
    assertTrue([p2.trackType isEqualToString:kFMATrackTypeDevice], "Strict mode classifies findMyDevice");
    assertTrue([p2.confidence isEqualToString:@"high"], "Strict mode confidence is high");

    // Balanced mode: strong keyword triggers immediately even if apsd wasn't captured
    FMAConfig *balCfg = [FMAConfig defaultConfig];
    balCfg.sensitivity = FMASensitivityBalanced;
    FMADetectionEngine *balEngine = [[FMADetectionEngine alloc] initWithConfig:balCfg];
    FMADetectionResult *b1 = [balEngine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"server"
                                                             message:@"didReceiveMessageForTopic refreshLocation request"
                                                           timestamp:t0];
    assertTrue(b1 != nil && b1.triggered, "Balanced mode triggers on strong fmfd keyword");
    assertTrue([b1.trackType isEqualToString:kFMATrackTypeFriends], "Balanced mode classifies findMyFriends");

    // Sensitive mode: triggers on moderate apsd push alone
    FMAConfig *sensCfg = [FMAConfig defaultConfig];
    sensCfg.sensitivity = FMASensitivitySensitive;
    FMADetectionEngine *sensEngine = [[FMADetectionEngine alloc] initWithConfig:sensCfg];
    FMADetectionResult *s1 = [sensEngine processLogEventWithProcess:@"apsd"
                                                            subsystem:@"com.apple.apsd"
                                                             category:@"push"
                                                              message:@"Incoming message topic com.apple.icloud.fmf"
                                                            timestamp:t0];
    assertTrue(s1 != nil && s1.triggered, "Sensitive mode triggers on apsd Find My push alone");
    assertTrue([s1.trackType isEqualToString:kFMATrackTypeFriends], "Sensitive mode classifies findMyFriends");
}

static void testNoiseFiltering(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700001000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivitySensitive;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *n1 = [engine processLogEventWithProcess:@"findmybeaconingd"
                                                      subsystem:@"com.apple.findmy"
                                                       category:@"beacon"
                                                        message:@"Rotating spbeacon keyroll advertisement"
                                                      timestamp:t0];
    assertTrue(n1 == nil, "Noise filter drops findmybeaconingd keyroll");

    FMADetectionResult *n2 = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@"com.apple.icloud.findmydeviced"
                                                       category:@"daemon"
                                                        message:@"Sending periodic heartbeat and battery check"
                                                      timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(n2 == nil, "Noise filter drops heartbeat & battery routine logs");
}

static void testSelfOpenSuppressionAndCooldown(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700002000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 30.0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    // User opens FindMy locally
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.SpringBoard"
                              category:@"app"
                               message:@"Activating foreground application com.apple.findmy"
                             timestamp:t0];

    // 5 seconds later fmfd refreshes -> suppressed
    FMADetectionResult *suppressed = [engine processLogEventWithProcess:@"fmfd"
                                                              subsystem:@"com.apple.icloud.fmfd"
                                                               category:@"locate"
                                                                message:@"publishLocation requested"
                                                              timestamp:[t0 dateByAddingTimeInterval:5.0]];
    assertTrue(suppressed != nil && !suppressed.triggered, "Self-open FindMy suppresses alert within 12s");

    // 20 seconds later fmfd refreshes -> triggers!
    FMADetectionResult *triggered = [engine processLogEventWithProcess:@"fmfd"
                                                             subsystem:@"com.apple.icloud.fmfd"
                                                              category:@"locate"
                                                               message:@"publishLocation requested"
                                                             timestamp:[t0 dateByAddingTimeInterval:20.0]];
    assertTrue(triggered != nil && triggered.triggered, "Alert fires after self-open window expires");

    // 10 seconds later (within 30s cooldown) -> deduplicated
    FMADetectionResult *dedup = [engine processLogEventWithProcess:@"findmylocateagent"
                                                         subsystem:@"com.apple.findmy"
                                                          category:@"locate"
                                                           message:@"fetchLocation requested"
                                                         timestamp:[t0 dateByAddingTimeInterval:30.0]];
    assertTrue(dedup != nil && !dedup.triggered, "Cooldown deduplicates repeat findMyFriends alert within 30s");

    // Different type (findMyDevice) still triggers independently
    FMADetectionResult *diffType = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.icloud.findmydeviced"
                                                             category:@"locate"
                                                              message:@"sendCurrentLocation for remoteLocate"
                                                            timestamp:[t0 dateByAddingTimeInterval:31.0]];
    assertTrue(diffType != nil && diffType.triggered, "Cooldown is per-track-type so findMyDevice still triggers");

    // After 30s cooldown expires -> friends triggers again
    FMADetectionResult *afterCd = [engine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"locate"
                                                             message:@"publishLocation requested"
                                                           timestamp:[t0 dateByAddingTimeInterval:55.0]];
    assertTrue(afterCd != nil && afterCd.triggered, "findMyFriends triggers again after 30s cooldown");
}

static void testCustomNotificationRendering(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700003000];

    // 1. Fixed disguised text (no placeholders)
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.notificationTitle = @"顺丰速运";
    cfg.notificationSubtitle = @"派件提醒";
    cfg.notificationBody = @"您的快递已到达菜鸟驿站，请凭取件码及时领取。";
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    NSString *title = nil, *subtitle = nil, *body = nil;
    [engine renderNotificationForType:kFMATrackTypeFriends
                              process:@"fmfd"
                               detail:@"refreshLocation"
                            timestamp:t0
                             outTitle:&title
                          outSubtitle:&subtitle
                              outBody:&body];
    assertTrue([title isEqualToString:@"顺丰速运"], "Fixed custom title renders verbatim");
    assertTrue([subtitle isEqualToString:@"派件提醒"], "Fixed custom subtitle renders verbatim");
    assertTrue([body isEqualToString:@"您的快递已到达菜鸟驿站，请凭取件码及时领取。"], "Fixed custom body renders verbatim");

    // 2. Placeholder rendering + per-type templates
    cfg.useSeparateTemplates = YES;
    cfg.deviceTitle = @"设备[{process}]";
    cfg.deviceBody = @"{type} - {detail}";
    cfg.friendsTitle = @"好友[{process}]";
    cfg.friendsBody = @"{type} @ {time}";

    [engine renderNotificationForType:kFMATrackTypeDevice
                              process:@"findmydeviced"
                               detail:@"locateCommand"
                            timestamp:t0
                             outTitle:&title
                          outSubtitle:&subtitle
                              outBody:&body];
    assertTrue([title isEqualToString:@"设备[findmydeviced]"], "Per-type device title substitutes {process}");
    assertTrue([body isEqualToString:@"查找我的 iPhone - locateCommand"], "Per-type device body substitutes {type} and {detail}");

    [engine renderNotificationForType:kFMATrackTypeFriends
                              process:@"fmfd"
                               detail:@"publishLocation"
                            timestamp:t0
                             outTitle:&title
                          outSubtitle:&subtitle
                              outBody:&body];
    assertTrue([title isEqualToString:@"好友[fmfd]"], "Per-type friends title substitutes {process}");
    assertTrue([body hasPrefix:@"查找朋友 @ "] && ![body containsString:@"{time}"], "Per-type friends body substitutes {time}");

    // 3. Empty custom title stays empty (not forced to 查岗提醒)
    cfg.useSeparateTemplates = NO;
    cfg.notificationTitle = @"";
    cfg.notificationSubtitle = @"";
    cfg.notificationBody = @"您有新的物流通知";
    [engine renderNotificationForType:kFMATrackTypeFriends
                              process:@"fmfd"
                               detail:@"refreshLocation"
                            timestamp:t0
                             outTitle:&title
                          outSubtitle:&subtitle
                              outBody:&body];
    assertTrue([title isEqualToString:@""], "Empty custom title remains empty");
}

static void testBugFixesRegression(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700004000];
    FMAConfig *defCfg = [FMAConfig defaultConfig];
    assertTrue(defCfg.includeDebugLogs == NO, "Default includeDebugLogs is NO");

    // apsd enabled topics setup line must NOT trigger even in sensitive mode
    FMAConfig *sensCfg = [FMAConfig defaultConfig];
    sensCfg.sensitivity = FMASensitivitySensitive;
    FMADetectionEngine *sensEngine = [[FMADetectionEngine alloc] initWithConfig:sensCfg];
    FMADetectionResult *apsdSetup = [sensEngine processLogEventWithProcess:@"apsd"
                                                                 subsystem:@"com.apple.apsd"
                                                                  category:@"connection"
                                                                   message:@"Setting enabled topics: (com.apple.icloud.fmip, com.apple.icloud.fmf)"
                                                                 timestamp:t0];
    assertTrue(apsdSetup == nil || !apsdSetup.triggered, "apsd enabled topics setup does not false-trigger in sensitive mode");

    // SpringBoard deactivate/inactive must NOT suppress subsequent fmfd alert
    FMAConfig *balCfg = [FMAConfig defaultConfig];
    balCfg.sensitivity = FMASensitivityBalanced;
    balCfg.ignoreSelfFindMy = YES;
    FMADetectionEngine *balEngine = [[FMADetectionEngine alloc] initWithConfig:balCfg];
    [balEngine processLogEventWithProcess:@"SpringBoard"
                                subsystem:@"com.apple.SpringBoard"
                                 category:@"app"
                                  message:@"Deactivating application com.apple.findmy (inactive)"
                                timestamp:t0];
    FMADetectionResult *alert = [balEngine processLogEventWithProcess:@"fmfd"
                                                            subsystem:@"com.apple.icloud.fmfd"
                                                             category:@"locate"
                                                              message:@"publishLocation requested"
                                                            timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(alert != nil && alert.triggered, "Inactive/deactivate SpringBoard event does not suppress fmfd alert");
}

static void testDaemonPushReceiptCorrelation(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700005000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 30;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    // fmfd logs the APNs receipt itself on iOS; it is push evidence, not an alert by itself.
    FMADetectionResult *push = [engine processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"aps"
                                                           message:@"Received APS message (topic: com.apple.icloud.fmfd.aps) : {}"
                                                         timestamp:t0];
    assertTrue(push != nil && !push.triggered, "Balanced: fmfd APS receipt alone does not trigger");

    FMADetectionResult *locate = [engine processLogEventWithProcess:@"fmfd"
                                                          subsystem:@"com.apple.icloud.fmfd"
                                                           category:@"locate"
                                                            message:@"Sending locate for friends: <handle>"
                                                          timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(locate != nil && locate.triggered, "Balanced: fmfd APS receipt + locate activity triggers");
    assertTrue([locate.trackType isEqualToString:kFMATrackTypeFriends], "APS receipt correlation classifies findMyFriends");
}

static void testCalibratedDaemonKeywords(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700006000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;

    FMADetectionEngine *deviceEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *device = [deviceEngine processLogEventWithProcess:@"findmydeviced"
                                                                subsystem:@"com.apple.icloud.findmydeviced"
                                                                 category:@"framework"
                                                                  message:@"Framework: startLocationMonitoringWith <token> forcePublish 1"
                                                                timestamp:t0];
    assertTrue(device != nil && device.triggered, "Balanced: startLocationMonitoring is a strong device signal");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice], "startLocationMonitoring classifies findMyDevice");

    FMADetectionEngine *friendsEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *friends = [friendsEngine processLogEventWithProcess:@"fmfd"
                                                                  subsystem:@"com.apple.icloud.fmfd"
                                                                   category:@"command"
                                                                    message:@"Updating refresh command(offerLocation, contextApp:{})"
                                                                  timestamp:t0];
    assertTrue(friends != nil && friends.triggered, "Balanced: offerLocation is a strong friends signal");
    assertTrue([friends.trackType isEqualToString:kFMATrackTypeFriends], "offerLocation classifies findMyFriends");
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        testStrictBalancedSensitiveFindMyDevice();
        testNoiseFiltering();
        testSelfOpenSuppressionAndCooldown();
        testCustomNotificationRendering();
        testBugFixesRegression();
        testDaemonPushReceiptCorrelation();
        testCalibratedDaemonKeywords();
        printf("ALL DETECTION ENGINE TESTS PASSED\n");
    }
    return 0;
}
