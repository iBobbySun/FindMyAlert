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

    // Strict mode: an explicit device command without a preceding push is not enough.
    FMAConfig *strictCfg = [FMAConfig defaultConfig];
    strictCfg.sensitivity = FMASensitivityStrict;
    strictCfg.cooldownSeconds = 30;
    FMADetectionEngine *strictEngine = [[FMADetectionEngine alloc] initWithConfig:strictCfg];

    FMADetectionResult *r1 = [strictEngine processLogEventWithProcess:@"findmydeviced"
                                                             subsystem:@"com.apple.icloud.findmydeviced"
                                                              category:@"locate"
                                                               message:@"Handling locateCommand from push"
                                                             timestamp:t0];
    assertTrue(r1 != nil && !r1.triggered, "Strict mode does not trigger on findmydeviced alone without a push");

    // Push receipt first, then the explicit device command.
    FMADetectionEngine *strictEngine2 = [[FMADetectionEngine alloc] initWithConfig:strictCfg];
    FMADetectionResult *p1 = [strictEngine2 processLogEventWithProcess:@"findmydeviced"
                                                             subsystem:@"com.apple.icloud.FMCore"
                                                              category:@"APS"
                                                               message:@"Received APS message on topic <private>: <private>"
                                                             timestamp:t0];
    assertTrue(p1 != nil && !p1.triggered, "Strict mode push receipt alone waits for daemon activity");

    FMADetectionResult *p2 = [strictEngine2 processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"locate"
                                                                message:@"locateCommand startLocating"
                                                              timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(p2 != nil && p2.triggered, "Strict mode triggers on push + device command within 15s");
    assertTrue([p2.trackType isEqualToString:kFMATrackTypeDevice], "Strict mode classifies findMyDevice");
    assertTrue([p2.confidence isEqualToString:@"high"], "Strict mode confidence is high");

    // Balanced mode: strong keyword triggers immediately even without a captured push.
    FMAConfig *balCfg = [FMAConfig defaultConfig];
    balCfg.sensitivity = FMASensitivityBalanced;
    FMADetectionEngine *balEngine = [[FMADetectionEngine alloc] initWithConfig:balCfg];
    FMADetectionResult *b1 = [balEngine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"server"
                                                             message:@"publishLocation requested"
                                                           timestamp:t0];
    assertTrue(b1 != nil && b1.triggered, "Balanced mode triggers on strong fmfd keyword");
    assertTrue([b1.trackType isEqualToString:kFMATrackTypeFriends], "Balanced mode classifies findMyFriends");

    // Sensitive mode: ordinary locate activity is enough, at low confidence (push receipts alone
    // are evidence, not alerts).
    FMAConfig *sensCfg = [FMAConfig defaultConfig];
    sensCfg.sensitivity = FMASensitivitySensitive;
    FMADetectionEngine *sensEngine = [[FMADetectionEngine alloc] initWithConfig:sensCfg];
    FMADetectionResult *s1 = [sensEngine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"locate"
                                                             message:@"Location updates received."
                                                           timestamp:t0];
    assertTrue(s1 != nil && s1.triggered, "Sensitive mode triggers on ordinary locate activity");
    assertTrue([s1.trackType isEqualToString:kFMATrackTypeFriends], "Sensitive mode classifies findMyFriends");
}

static void testNoiseFiltering(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700001000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivitySensitive;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *n1 = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@"com.apple.icloud.findmydeviced"
                                                       category:@"beacon"
                                                        message:@"Rotating spbeacon keyroll advertisement"
                                                      timestamp:t0];
    assertTrue(n1 == nil, "Noise filter drops keyroll advertisement lines");

    FMADetectionResult *n2 = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@"com.apple.icloud.findmydeviced"
                                                       category:@"daemon"
                                                        message:@"Sending periodic heartbeat and battery check"
                                                      timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(n2 == nil, "Noise filter drops heartbeat & battery routine logs");

    // Networking/biometry/XPC bookkeeping never carried a locate signal in real-device captures.
    FMADetectionResult *n3 = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@"com.apple.network"
                                                       category:@"connection"
                                                        message:@"nw_channel_create_block_invoke Channel destroyed with key"
                                                      timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(n3 == nil, "System bookkeeping subsystems are noise");

    // ...but an explicit strong keyword still wins over the bookkeeping subsystem filter.
    FMADetectionResult *n4 = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@"com.apple.network"
                                                       category:@"connection"
                                                        message:@"locateCommand received from network callback"
                                                      timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(n4 != nil && n4.triggered, "Strong keywords pass a bookkeeping subsystem");

    // Unsubscribed processes are ignored entirely (apsd is no longer part of the pipeline).
    FMADetectionResult *n5 = [engine processLogEventWithProcess:@"apsd"
                                                      subsystem:@"com.apple.apsd"
                                                       category:@"push"
                                                        message:@"Received incoming push for topic com.apple.icloud.fmip"
                                                      timestamp:[t0 dateByAddingTimeInterval:4.0]];
    assertTrue(n5 == nil && [engine.lastDropReason isEqualToString:@"unwatched-process"],
               "Unsubscribed processes are ignored");
}

static void testSelfOpenSuppressionAndCooldown(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700002000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 30.0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    // User opens FindMy locally.
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.SpringBoard"
                              category:@"app"
                               message:@"Activating foreground application com.apple.findmy"
                             timestamp:t0];

    // 5 seconds later fmfd refreshes -> suppressed while the app is still foreground.
    FMADetectionResult *suppressed = [engine processLogEventWithProcess:@"fmfd"
                                                              subsystem:@"com.apple.icloud.fmfd"
                                                               category:@"locate"
                                                                message:@"publishLocation requested"
                                                              timestamp:[t0 dateByAddingTimeInterval:5.0]];
    assertTrue(suppressed != nil && !suppressed.triggered, "Self-open FindMy suppresses alert while foreground");

    // The app goes to the background; after the short grace the local refresh is not protected.
    // Real-device captures show this transition as "visibility: Unknown" (not "Background").
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"Process"
                               message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Unknown"
                             timestamp:[t0 dateByAddingTimeInterval:6.0]];

    FMADetectionResult *triggered = [engine processLogEventWithProcess:@"fmfd"
                                                             subsystem:@"com.apple.icloud.fmfd"
                                                              category:@"locate"
                                                               message:@"publishLocation requested"
                                                             timestamp:[t0 dateByAddingTimeInterval:20.0]];
    assertTrue(triggered != nil && triggered.triggered, "Alert fires after the FindMy background grace");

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

static void testForegroundStateProtectsLocalRefresh(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700025000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    // The old fixed 12s window let a local refresh + unrelated push through after 12 seconds
    // while the app was still foreground. The foreground state must keep it suppressed.
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                             timestamp:[t0 dateByAddingTimeInterval:13.0]];
    FMADetectionResult *suppressed = [engine processLogEventWithProcess:@"fmfd"
                                                              subsystem:@"com.apple.icloud.fmfd"
                                                               category:@"_"
                                                                message:@"Location updates received."
                                                              timestamp:[t0 dateByAddingTimeInterval:14.0]];
    assertTrue(suppressed != nil && !suppressed.triggered, "Foreground state suppresses a local refresh after 12s");
    assertTrue([suppressed.verdict isEqualToString:@"suppressed-self-open"],
               "Foreground suppression is labelled self-open");

    // Once the app is in the background, the same local refresh is no longer protected.
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"Process"
                               message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Background"
                             timestamp:[t0 dateByAddingTimeInterval:15.0]];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                             timestamp:[t0 dateByAddingTimeInterval:30.0]];
    FMADetectionResult *afterBackground = [engine processLogEventWithProcess:@"fmfd"
                                                                   subsystem:@"com.apple.icloud.fmfd"
                                                                    category:@"_"
                                                                     message:@"Location updates received."
                                                                   timestamp:[t0 dateByAddingTimeInterval:31.0]];
    assertTrue(afterBackground != nil && afterBackground.triggered,
               "After background the local refresh is no longer protected");
}

static void testBackgroundGrace(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700025500];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"Process"
                               message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Background"
                             timestamp:t0];
    FMADetectionResult *grace = [engine processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"locate"
                                                           message:@"publishLocation requested"
                                                         timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(grace != nil && !grace.triggered, "Background grace still suppresses for 2.5s");

    FMADetectionResult *after = [engine processLogEventWithProcess:@"fmfd"
                                                        subsystem:@"com.apple.icloud.fmfd"
                                                         category:@"locate"
                                                          message:@"publishLocation requested"
                                                        timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(after != nil && after.triggered, "After the background grace local activity triggers");
}

static void testLifecyclePhrasePrecision(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700029500];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;

    // A background assertion acquired by the running app mentions "background" but is not a
    // transition to the background; it must not end the foreground suppression.
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine processLogEventWithProcess:@"runningboardd"
                             subsystem:@"com.apple.runningboard"
                              category:@"assertion"
                               message:@"Acquiring assertion \"Shared Background Assertion 2 for com.apple.findmy\""
                             timestamp:[t0 dateByAddingTimeInterval:1.0]];
    FMADetectionResult *stillForeground = [engine processLogEventWithProcess:@"fmfd"
                                                                  subsystem:@"com.apple.icloud.fmfd"
                                                                   category:@"locate"
                                                                    message:@"publishLocation requested"
                                                                  timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(stillForeground != nil && !stillForeground.triggered,
               "A background assertion line does not end self-open suppression");

    // The explicit SpringBoard visibility transition does end it.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine2 processLogEventWithProcess:@"SpringBoard"
                              subsystem:@"com.apple.FrontBoard"
                               category:@"Process"
                                message:@"[application<com.apple.findmy>:6246] Setting process visibility to: Background"
                              timestamp:[t0 dateByAddingTimeInterval:1.0]];
    FMADetectionResult *afterBackground = [engine2 processLogEventWithProcess:@"fmfd"
                                                                   subsystem:@"com.apple.icloud.fmfd"
                                                                    category:@"locate"
                                                                     message:@"publishLocation requested"
                                                                   timestamp:[t0 dateByAddingTimeInterval:4.0]];
    assertTrue(afterBackground != nil && afterBackground.triggered,
               "SpringBoard visibility background ends suppression after the grace");
}

static void testVisibilityUnknownEndsSelfOpen(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700029600];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    // Production foreground marker (SpringBoard com.apple.FrontBoard line).
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    FMADetectionResult *suppressed = [engine processLogEventWithProcess:@"fmfd"
                                                              subsystem:@"com.apple.icloud.fmfd"
                                                               category:@"locate"
                                                                message:@"publishLocation requested"
                                                              timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(suppressed != nil && !suppressed.triggered, "Foreground state suppresses a local refresh");

    // Real-device capture: leaving the app logs "Setting process visibility to: Unknown".
    FMADetectionResult *marker = [engine processLogEventWithProcess:@"SpringBoard"
                                                          subsystem:@"com.apple.FrontBoard"
                                                           category:@"Process"
                                                            message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Unknown"
                                                          timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(marker == nil && [engine.lastDropReason isEqualToString:@"self-background-marker"],
               "Visibility Unknown is reported as a background marker");

    FMADetectionResult *after = [engine processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"locate"
                                                           message:@"publishLocation requested"
                                                         timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(after != nil && after.triggered,
               "Visibility Unknown ends the self-open suppression after the grace");
}

static void testAssertionReleaseDoesNotReenterForeground(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700029700];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"Process"
                               message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Unknown"
                             timestamp:[t0 dateByAddingTimeInterval:1.0]];

    // Releasing the foreground assertion must not flip the app back to foreground; otherwise
    // alerts stay suppressed for up to the 600 s cap after the app is closed.
    FMADetectionResult *release = [engine processLogEventWithProcess:@"SpringBoard"
                                                           subsystem:@"com.apple.FrontBoard"
                                                            category:@"ProcessWorkspace"
                                                             message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = NO)."
                                                           timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(release == nil && ![engine.lastDropReason isEqualToString:@"self-open-marker"],
               "Assertion release line is not a foreground marker");

    FMADetectionResult *after = [engine processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"locate"
                                                           message:@"publishLocation requested"
                                                         timestamp:[t0 dateByAddingTimeInterval:6.0]];
    assertTrue(after != nil && after.triggered,
               "Alert fires after closing FindMy even when an assertion release line follows");
}

static void testForegroundStateCap(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700026000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;

    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                             timestamp:[t0 dateByAddingTimeInterval:598.0]];
    FMADetectionResult *withinCap = [engine processLogEventWithProcess:@"fmfd"
                                                             subsystem:@"com.apple.icloud.fmfd"
                                                              category:@"_"
                                                               message:@"Location updates received."
                                                             timestamp:[t0 dateByAddingTimeInterval:599.0]];
    assertTrue(withinCap != nil && !withinCap.triggered, "Foreground suppression stays within the 10 minute cap");

    // A missing background line must not suppress forever.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [engine2 processLogEventWithProcess:@"fmfd"
                              subsystem:@"com.apple.icloud.fmfd"
                               category:@"_"
                                message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                              timestamp:[t0 dateByAddingTimeInterval:600.0]];
    FMADetectionResult *afterCap = [engine2 processLogEventWithProcess:@"fmfd"
                                                             subsystem:@"com.apple.icloud.fmfd"
                                                              category:@"_"
                                                               message:@"Location updates received."
                                                             timestamp:[t0 dateByAddingTimeInterval:601.0]];
    assertTrue(afterCap != nil && afterCap.triggered, "Foreground suppression expires at the 10 minute cap");
}

static void testRemoteCommandBypassesSelfOpen(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700027000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;

    // Device locate command arriving 1s after the user opens FindMy: it is remote evidence.
    FMADetectionEngine *deviceEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [deviceEngine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    FMADetectionResult *device = [deviceEngine processLogEventWithProcess:@"findmydeviced"
                                                               subsystem:@"com.apple.icloud.findmydeviced"
                                                                category:@"_"
                                                                 message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                               timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(device != nil && device.triggered, "Remote device command bypasses self-open suppression");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice],
               "Remote device command keeps its device classification");

    // The Secure Locations contact chain is also remote evidence.
    FMADetectionEngine *friendsEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [friendsEngine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    [friendsEngine processLogEventWithProcess:@"findmydeviced"
                                   subsystem:@"com.apple.icloud.findmydeviced"
                                    category:@"secureLocations"
                                     message:@"Received Location Command Push <private>"
                                   timestamp:[t0 dateByAddingTimeInterval:1.0]];
    FMADetectionResult *friends = [friendsEngine processLogEventWithProcess:@"findmydeviced"
                                                                 subsystem:@"com.apple.icloud.findmydeviced"
                                                                  category:@"secureLocations"
                                                                   message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                                 timestamp:[t0 dateByAddingTimeInterval:1.1]];
    assertTrue(friends != nil && friends.triggered, "Secure Locations chain bypasses self-open suppression");
    assertTrue([friends.trackType isEqualToString:kFMATrackTypeFriends],
               "Secure Locations chain keeps its friends classification");
}

static void testRemoteCommandUsesConfiguredCooldown(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700028000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = NO;
    cfg.cooldownSeconds = 30.0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *first = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"_"
                                                           message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                         timestamp:t0];
    assertTrue(first != nil && first.triggered, "First remote command triggers");

    FMADetectionResult *second = [engine processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.icloud.findmydeviced"
                                                           category:@"_"
                                                            message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                          timestamp:[t0 dateByAddingTimeInterval:20.0]];
    assertTrue(second != nil && !second.triggered, "A remote command inside the configured cooldown is suppressed");
    assertTrue([second.verdict isEqualToString:@"suppressed-cooldown"],
               "Remote repeat suppression uses the cooldown verdict");

    FMADetectionResult *third = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"_"
                                                           message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:31.0]];
    assertTrue(third != nil && third.triggered, "A remote command after the configured cooldown triggers again");

    // A zero cooldown means every remote command can notify.
    FMAConfig *noCooldownCfg = [FMAConfig defaultConfig];
    noCooldownCfg.sensitivity = FMASensitivityBalanced;
    noCooldownCfg.ignoreSelfFindMy = NO;
    noCooldownCfg.cooldownSeconds = 0;
    FMADetectionEngine *noCooldownEngine = [[FMADetectionEngine alloc] initWithConfig:noCooldownCfg];
    FMADetectionResult *a = [noCooldownEngine processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"_"
                                                                message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                              timestamp:t0];
    FMADetectionResult *b = [noCooldownEngine processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"_"
                                                                message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                              timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(a.triggered && b.triggered, "Zero cooldown allows repeated remote commands");
}

static void testDeliveryFailureAllowsRetry(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700029000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = NO;
    cfg.cooldownSeconds = 30.0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *first = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"_"
                                                           message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                         timestamp:t0];
    assertTrue(first != nil && first.triggered, "First remote command triggers before delivery");
    [engine noteDeliveryResult:NO forResult:first];

    FMADetectionResult *retry = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"_"
                                                           message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(retry != nil && retry.triggered, "A failed delivery allows the next command to retry");

    // A successful delivery leaves the cooldown in place.
    FMADetectionEngine *okEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *ok = [okEngine processLogEventWithProcess:@"findmydeviced"
                                                       subsystem:@"com.apple.icloud.findmydeviced"
                                                        category:@"_"
                                                         message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                       timestamp:t0];
    [okEngine noteDeliveryResult:YES forResult:ok];
    FMADetectionResult *blocked = [okEngine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.icloud.findmydeviced"
                                                             category:@"_"
                                                              message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                            timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(blocked != nil && !blocked.triggered, "A successful delivery keeps the cooldown");
    assertTrue([blocked.verdict isEqualToString:@"suppressed-cooldown"],
               "Successful-delivery suppression is labelled cooldown");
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
    assertTrue([body isEqualToString:@"查找设备 - locateCommand"], "Per-type device body substitutes {type} and {detail}");

    [engine renderNotificationForType:kFMATrackTypeFriends
                              process:@"fmfd"
                               detail:@"publishLocation"
                            timestamp:t0
                             outTitle:&title
                          outSubtitle:&subtitle
                              outBody:&body];
    assertTrue([title isEqualToString:@"好友[fmfd]"], "Per-type friends title substitutes {process}");
    assertTrue([body hasPrefix:@"查找联系人 @ "] && ![body containsString:@"{time}"], "Per-type friends body substitutes {time}");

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
    assertTrue(apsdSetup == nil, "apsd lines are ignored (not subscribed)");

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
                                                                  message:@"FMDCommandHandlerLocate locateCommand <token>"
                                                                timestamp:t0];
    assertTrue(device != nil && device.triggered, "Balanced: locateCommand is a strong device signal");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice], "locateCommand classifies findMyDevice");

    FMADetectionEngine *friendsEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *friends = [friendsEngine processLogEventWithProcess:@"fmfd"
                                                                  subsystem:@"com.apple.icloud.fmfd"
                                                                   category:@"command"
                                                                    message:@"Updating refresh command(offerLocation, contextApp:{})"
                                                                  timestamp:t0];
    assertTrue(friends != nil && friends.triggered, "Balanced: offerLocation is a strong friends signal");
    assertTrue([friends.trackType isEqualToString:kFMATrackTypeFriends], "offerLocation classifies findMyFriends");
}

static void testFindMyAppBackgroundLogDoesNotSuppress(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700007000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;

    // A routine SpringBoard line that mentions the app (process state, not a transition) must
    // not count as the user opening Find My.
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.SpringBoard"
                              category:@"Common"
                               message:@"Application process state changed for com.apple.findmy: <SBApplicationProcessState: pid: 7727; taskState: Running; visibility: Foreground>"
                             timestamp:t0];
    FMADetectionResult *alert = [engine processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"locate"
                                                           message:@"publishLocation requested"
                                                         timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(alert != nil && alert.triggered, "Routine Find My mention does not suppress a remote lookup alert");

    // An explicit foreground activation still suppresses the self-open window.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    FMADetectionResult *suppressed = [engine2 processLogEventWithProcess:@"fmfd"
                                                               subsystem:@"com.apple.icloud.fmfd"
                                                                category:@"locate"
                                                                 message:@"publishLocation requested"
                                                               timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(suppressed != nil && !suppressed.triggered, "Foreground FindMy activation still suppresses self-open window");
}

static void testCrossTypePushDoesNotCorrelate(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700009000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;

    // A findmydeviced push must not validate an fmfd local refresh.
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *localRefresh = [engine processLogEventWithProcess:@"fmfd"
                                                               subsystem:@"com.apple.icloud.fmfd"
                                                                category:@"_"
                                                                 message:@"Location updates received."
                                                               timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(localRefresh != nil && !localRefresh.triggered, "Device push does not correlate with a friends location activity");

    // An fmfd push followed by an fmfd refresh is a real remote contact lookup.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"fmfd"
                              subsystem:@"com.apple.icloud.fmfd"
                               category:@"_"
                                message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                              timestamp:t0];
    FMADetectionResult *remote = [engine2 processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"_"
                                                             message:@"Location updates received."
                                                           timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(remote != nil && remote.triggered, "Friends push correlates with a friends location activity");
    assertTrue([remote.trackType isEqualToString:kFMATrackTypeFriends], "Cross-type correlation keeps friends classification");
}

static void testLocalFindMyClientRefreshDoesNotTrigger(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700010000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                             timestamp:t0];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Added client session: <private>"
                             timestamp:[t0 dateByAddingTimeInterval:3.0]];
    FMADetectionResult *refresh = [engine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"_"
                                                             message:@"Location updates received."
                                                           timestamp:[t0 dateByAddingTimeInterval:3.01]];
    assertTrue(refresh != nil && !refresh.triggered, "Local FindMy client activity is ignored even after an fmfd push");
}

static void testSecureLocationsContactClassification(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700011000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;

    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *push = [engine processLogEventWithProcess:@"findmydeviced"
                                                        subsystem:@"com.apple.icloud.findmydeviced"
                                                         category:@"secureLocations"
                                                          message:@"Received Location Command Push <private>"
                                                        timestamp:t0];
    assertTrue(push != nil && !push.triggered, "Secure Locations command push alone waits for monitoring activity");

    FMADetectionResult *start = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"secureLocations"
                                                           message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:0.5]];
    assertTrue(start != nil && start.triggered, "Secure Locations monitoring triggers an alert");
    assertTrue([start.trackType isEqualToString:kFMATrackTypeFriends], "Secure Locations monitoring classifies findMyFriends");
    assertTrue([start.confidence isEqualToString:@"high"], "Secure Locations correlation is high confidence");

    // A regular device locate command must still classify as findMyDevice.
    FMADetectionEngine *deviceEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *device = [deviceEngine processLogEventWithProcess:@"findmydeviced"
                                                               subsystem:@"com.apple.icloud.findmydeviced"
                                                                category:@"_"
                                                                 message:@"FMDCommandHandlerLocate locateCommand"
                                                               timestamp:t0];
    assertTrue(device != nil && device.triggered, "Device locate command still triggers");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice], "Device locate command classifies findMyDevice");
}

static void testPushDeliveryLogsAreEvidenceOnly(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700012000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *callback = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.apsd"
                                                             category:@"connection"
                                                              message:@"<private> calling <private> connection:didReceiveMessageForTopic:"
                                                            timestamp:t0];
    assertTrue(callback != nil && !callback.triggered, "APS delivery callback alone is evidence");

    FMADetectionResult *trace = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.apsd"
                                                          category:@"PUSHTRACE"
                                                           message:@"APSXPCDeliverMessageEvent: Created APSIncomingMessage. UUID: (null)"
                                                         timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(trace != nil && !trace.triggered, "APS PUSHTRACE log alone is evidence");

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.findmydeviced"
                              category:@"secureLocations"
                               message:@"Received Location Command Push <private>"
                             timestamp:[t0 dateByAddingTimeInterval:2.0]];
    FMADetectionResult *start = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"secureLocations"
                                                           message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:2.1]];
    assertTrue(start != nil && start.triggered, "Push evidence + Secure Locations start triggers");
    assertTrue([start.trackType isEqualToString:kFMATrackTypeFriends], "Push evidence + Secure Locations start classifies findMyFriends");
}

static void testLocationManagerCallbackDoesNotTrigger(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700013000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *callback = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.locationd.Core"
                                                             category:@"Client"
                                                              message:@"{\"msg\":\"#CLLocationManager invoking #delegate\", \"selector\":\"locationManager:didUpdateLocations:\"}"
                                                            timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(callback == nil, "findmydeviced location manager callback is ignored");
}

static void testSecureLocationsStartRequiresPush(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700014000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *configRestart = [engine processLogEventWithProcess:@"findmydeviced"
                                                                subsystem:@"com.apple.icloud.findmydeviced"
                                                                 category:@"secureLocations"
                                                                  message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                                timestamp:t0];
    assertTrue(configRestart != nil && !configRestart.triggered, "Secure Locations config restart does not trigger without a command push");

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.findmydeviced"
                              category:@"secureLocations"
                               message:@"Received Location Command Push <private>"
                             timestamp:[t0 dateByAddingTimeInterval:1.0]];
    FMADetectionResult *start = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"secureLocations"
                                                           message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:1.1]];
    assertTrue(start != nil && start.triggered, "Secure Locations start triggers with a command push");
    assertTrue([start.trackType isEqualToString:kFMATrackTypeFriends], "Secure Locations start with push classifies findMyFriends");
}

static void testInternalCoreLocationCallbacksAreIgnored(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700015000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivitySensitive;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *aps = [engine processLogEventWithProcess:@"findmydeviced"
                                                      subsystem:@""
                                                       category:@""
                                                        message:@"APS message received"
                                                      timestamp:t0];
    assertTrue(aps == nil, "findmydeviced APS activity log is ignored");

    FMADetectionResult *cl = [engine processLogEventWithProcess:@"findmydeviced"
                                                     subsystem:@""
                                                      category:@""
                                                       message:@"CL: CLLocationManager"
                                                     timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(cl == nil, "findmydeviced CoreLocation activity log is ignored");

    FMADetectionResult *handler = [engine processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.icloud.FMCore"
                                                           category:@"APS"
                                                            message:@"Checking for a handler for the APS message from 1 registered delegates"
                                                          timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(handler == nil, "APS handler activity log is ignored");
}

static void testSecureLocationsStartSurvivesGenericPushOverwrite(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700016000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.findmydeviced"
                              category:@"secureLocations"
                               message:@"Received Location Command Push <private>"
                             timestamp:[t0 dateByAddingTimeInterval:0.001]];
    // A late generic APS callback may set lastPushType back to device; the dedicated
    // Secure Locations command timestamp must still validate the following start.
    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:[t0 dateByAddingTimeInterval:0.002]];
    FMADetectionResult *start = [engine processLogEventWithProcess:@"findmydeviced"
                                                         subsystem:@"com.apple.icloud.findmydeviced"
                                                          category:@"secureLocations"
                                                           message:@"DAEMON API - startLocationMonitoringWithContext <private>"
                                                         timestamp:[t0 dateByAddingTimeInterval:0.003]];
    assertTrue(start != nil && start.triggered, "Secure Locations start survives a later generic device push");
    assertTrue([start.trackType isEqualToString:kFMATrackTypeFriends], "Secure Locations start stays findMyFriends after a generic push");
}

static void testLocationSupportConnectionIsIgnored(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700017000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *connection = [engine processLogEventWithProcess:@"findmydeviced"
                                                             subsystem:@"com.apple.LocationSupport"
                                                              category:@"Connection"
                                                               message:@"{\"msg\":\"CLConnection::sendMessage\", \"event\":\"activity\", \"name\":\"LocationManager/kCLConnectionMessageRegistration\"}"
                                                             timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(connection == nil, "findmydeviced LocationSupport connection log is ignored");
}

static void testDeviceLocationsCategoryIsIgnored(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700018000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *location = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.icloud.findmydeviced"
                                                             category:@"locations"
                                                              message:@"<private> Received location with Position Type = (4), Accuracy = <private>, Latitude = <private>, Longitude = <private>, Timestamp = Wed Dec  9 21:49:41 2026"
                                                            timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(location == nil, "findmydeviced locations category is ignored");
}

static void testDeviceExtensionsCategoryIsIgnored(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700019000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *extension = [engine processLogEventWithProcess:@"findmydeviced"
                                                             subsystem:@"com.apple.icloud.findmydeviced"
                                                              category:@"extensions"
                                                               message:@"readLostModeAccessoriesList total = 0 accessories = <private>"
                                                             timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(extension == nil, "findmydeviced extensions category is ignored");
}

static void testDeviceLocateCommandAndInternalNoise(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700020000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;

    // The real remote device locate command must be strong even without a nearby push.
    FMADetectionEngine *commandEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *command = [commandEngine processLogEventWithProcess:@"findmydeviced"
                                                                 subsystem:@"com.apple.icloud.findmydeviced"
                                                                  category:@"_"
                                                                   message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                                 timestamp:t0];
    assertTrue(command != nil && command.triggered, "FMDCommandHandlerLocate is a strong device signal");
    assertTrue([command.trackType isEqualToString:kFMATrackTypeDevice], "FMDCommandHandlerLocate classifies findMyDevice");

    // Internal APS / CoreLocation activity must not trigger.
    FMADetectionEngine *noiseEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [noiseEngine processLogEventWithProcess:@"findmydeviced"
                                 subsystem:@"com.apple.icloud.FMCore"
                                  category:@"APS"
                                   message:@"Received APS message on topic <private>: <private>"
                                 timestamp:t0];
    FMADetectionResult *pushIntent = [noiseEngine processLogEventWithProcess:@"findmydeviced"
                                                                  subsystem:@"com.apple.icloud.findmydeviced"
                                                                   category:@"_"
                                                                    message:@"Handling push without intent <private>"
                                                                  timestamp:[t0 dateByAddingTimeInterval:0.1]];
    assertTrue(pushIntent == nil, "Handling push without intent is ignored");

    FMADetectionEngine *geoEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [geoEngine processLogEventWithProcess:@"findmydeviced"
                                subsystem:@"com.apple.icloud.FMCore"
                                 category:@"APS"
                                  message:@"Received APS message on topic <private>: <private>"
                                timestamp:t0];
    FMADetectionResult *geo = [geoEngine processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.icloud.findmydeviced"
                                                           category:@"_"
                                                            message:@"CLLocation+FMGeoLocatable unhandled location type 13"
                                                          timestamp:[t0 dateByAddingTimeInterval:0.1]];
    assertTrue(geo == nil, "FMGeoLocatable internal log is ignored");
}

static void testDeviceModerateAndDefaultsLogsDoNotTrigger(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700021000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;

    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"findmydeviced"
                             subsystem:@"com.apple.icloud.FMCore"
                              category:@"APS"
                               message:@"Received APS message on topic <private>: <private>"
                             timestamp:t0];
    FMADetectionResult *moderate = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.icloud.findmydeviced"
                                                             category:@"_"
                                                              message:@"Some internal location activity"
                                                            timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(moderate == nil || !moderate.triggered, "Device moderate-only log does not trigger");

    FMADetectionResult *defaults = [engine processLogEventWithProcess:@"findmydeviced"
                                                            subsystem:@"com.apple.defaults"
                                                             category:@"User Defaults"
                                                              message:@"found no value for key lastCommandId in CFPrefsSearchListSource"
                                                            timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(defaults == nil, "findmydeviced defaults log is ignored");
}

static void testPushActivityOrdering(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700022000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 0;

    // A push receipt arriving after unrelated activity stays evidence-only; it cannot validate
    // activity that happened before it, and receipts never alert by themselves.
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Location updates received."
                             timestamp:t0];
    FMADetectionResult *late = [engine processLogEventWithProcess:@"fmfd"
                                                        subsystem:@"com.apple.icloud.fmfd"
                                                         category:@"_"
                                                          message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                                                        timestamp:[t0 dateByAddingTimeInterval:8.0]];
    assertTrue(late != nil && !late.triggered, "Balanced: activity 8s before the push does not trigger");
    assertTrue([late.verdict isEqualToString:@"push-evidence"], "A late push receipt stays evidence");

    // Activity that follows the push is correlated, at medium confidence.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"fmfd"
                              subsystem:@"com.apple.icloud.fmfd"
                               category:@"_"
                                message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                              timestamp:t0];
    FMADetectionResult *after = [engine2 processLogEventWithProcess:@"fmfd"
                                                          subsystem:@"com.apple.icloud.fmfd"
                                                           category:@"_"
                                                            message:@"Location updates received."
                                                          timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(after != nil && after.triggered, "Balanced: activity after the push triggers");
    assertTrue([after.confidence isEqualToString:@"medium"], "Balanced: push + ordinary activity is medium confidence");

    // Receipts delivered after the activity do not turn it into an alert (receipts are evidence
    // only), even when the two lines arrive close together.
    FMADetectionEngine *engine3 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine3 processLogEventWithProcess:@"fmfd"
                              subsystem:@"com.apple.icloud.fmfd"
                               category:@"_"
                                message:@"Location updates received."
                              timestamp:t0];
    FMADetectionResult *near = [engine3 processLogEventWithProcess:@"fmfd"
                                                         subsystem:@"com.apple.icloud.fmfd"
                                                          category:@"_"
                                                           message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                                                         timestamp:[t0 dateByAddingTimeInterval:1.5]];
    assertTrue(near != nil && !near.triggered, "Balanced: a receipt after the activity stays evidence");

    // Strict has the same shape.
    FMAConfig *strictCfg = [FMAConfig defaultConfig];
    strictCfg.sensitivity = FMASensitivityStrict;
    strictCfg.cooldownSeconds = 0;
    FMADetectionEngine *strictEngine = [[FMADetectionEngine alloc] initWithConfig:strictCfg];
    [strictEngine processLogEventWithProcess:@"fmfd"
                                  subsystem:@"com.apple.icloud.fmfd"
                                   category:@"_"
                                    message:@"Location updates received."
                                  timestamp:t0];
    FMADetectionResult *strictLate = [strictEngine processLogEventWithProcess:@"fmfd"
                                                                   subsystem:@"com.apple.icloud.fmfd"
                                                                    category:@"_"
                                                                     message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                                                                   timestamp:[t0 dateByAddingTimeInterval:1.5]];
    assertTrue(strictLate != nil && !strictLate.triggered, "Strict: nearby prior activity alone does not trigger");
}

static void testStrictRequiresExplicitCommands(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700023000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityStrict;
    cfg.cooldownSeconds = 0;

    // A push followed by ordinary fmfd activity is no longer enough for strict.
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine processLogEventWithProcess:@"fmfd"
                             subsystem:@"com.apple.icloud.fmfd"
                              category:@"_"
                               message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                             timestamp:t0];
    FMADetectionResult *moderateOnly = [engine processLogEventWithProcess:@"fmfd"
                                                               subsystem:@"com.apple.icloud.fmfd"
                                                                category:@"_"
                                                                 message:@"Location updates received."
                                                               timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(moderateOnly != nil && !moderateOnly.triggered, "Strict: push + ordinary activity does not trigger");

    // A push followed by explicit command evidence still fires at high confidence.
    FMADetectionEngine *engine2 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine2 processLogEventWithProcess:@"fmfd"
                              subsystem:@"com.apple.icloud.fmfd"
                               category:@"_"
                                message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                              timestamp:t0];
    FMADetectionResult *command = [engine2 processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"_"
                                                             message:@"Updating refresh command(offerLocation, contextApp:{})"
                                                           timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(command != nil && command.triggered, "Strict: push + explicit command triggers");
    assertTrue([command.confidence isEqualToString:@"high"], "Strict: explicit command is high confidence");

    // Device locate commands keep working.
    FMADetectionEngine *engine3 = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [engine3 processLogEventWithProcess:@"findmydeviced"
        subsystem:@"com.apple.icloud.FMCore"
         category:@"APS"
          message:@"Received APS message on topic <private>: <private>"
        timestamp:t0];
    FMADetectionResult *device = [engine3 processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.icloud.findmydeviced"
                                                           category:@"_"
                                                            message:@"FMDCommandHandlerLocate locateCommand <token>"
                                                          timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(device != nil && device.triggered, "Strict: device locate command after a push triggers");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice], "Strict: device locate keeps its classification");
}

static void testCaptureVerdicts(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700024000];
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.cooldownSeconds = 30;
    cfg.ignoreSelfFindMy = YES;

    // Noise and self-open markers report why they were dropped.
    FMADetectionEngine *noiseEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *noise = [noiseEngine processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"daemon"
                                                                message:@"Sending periodic heartbeat and battery check"
                                                              timestamp:t0];
    assertTrue(noise == nil && [noiseEngine.lastDropReason isEqualToString:@"noise"], "Noise drop reason is reported");

    FMADetectionEngine *markerEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *marker = [markerEngine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    assertTrue(marker == nil && [markerEngine.lastDropReason isEqualToString:@"self-open-marker"],
               "Self-open marker drop reason is reported");

    // A push receipt is labelled as push evidence.
    FMADetectionEngine *pushEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *push = [pushEngine processLogEventWithProcess:@"fmfd"
                                                            subsystem:@"com.apple.icloud.fmfd"
                                                             category:@"_"
                                                              message:@"Received APS message (topic: com.apple.mobileme.fmf3) : "
                                                            timestamp:t0];
    assertTrue(push != nil && [push.verdict isEqualToString:@"push-evidence"], "Push receipt is labelled push evidence");

    // A moderate line without any push is a signal, but not a trigger.
    FMADetectionEngine *modEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *moderate = [modEngine processLogEventWithProcess:@"fmfd"
                                                               subsystem:@"com.apple.icloud.fmfd"
                                                                category:@"_"
                                                                 message:@"Location updates received."
                                                               timestamp:t0];
    assertTrue(moderate != nil && [moderate.verdict isEqualToString:@"no-trigger"], "Moderate line without a push is no-trigger");

    // A trigger that the cooldown suppresses carries the suppression reason.
    FMADetectionEngine *cooldownEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    FMADetectionResult *first = [cooldownEngine processLogEventWithProcess:@"fmfd"
                                                                subsystem:@"com.apple.icloud.fmfd"
                                                                 category:@"_"
                                                                  message:@"publishLocation requested"
                                                                timestamp:t0];
    assertTrue(first != nil && [first.verdict isEqualToString:@"triggered"], "Triggered event is labelled triggered");
    FMADetectionResult *second = [cooldownEngine processLogEventWithProcess:@"fmfd"
                                                                 subsystem:@"com.apple.icloud.fmfd"
                                                                  category:@"_"
                                                                   message:@"sendLocation requested"
                                                                 timestamp:[t0 dateByAddingTimeInterval:5.0]];
    assertTrue(second != nil && [second.verdict isEqualToString:@"suppressed-cooldown"], "Cooldown suppression is labelled");

    // A trigger inside the self-open window carries the self-open reason.
    FMADetectionEngine *selfEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [selfEngine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];
    FMADetectionResult *selfSuppressed = [selfEngine processLogEventWithProcess:@"fmfd"
                                                                    subsystem:@"com.apple.icloud.fmfd"
                                                                     category:@"_"
                                                                      message:@"publishLocation requested"
                                                                    timestamp:[t0 dateByAddingTimeInterval:3.0]];
    assertTrue(selfSuppressed != nil && [selfSuppressed.verdict isEqualToString:@"suppressed-self-open"],
               "Self-open suppression is labelled");
}

static void testLegacyConfigTextMigration(void) {
    NSDictionary *legacy = @{
        @"deviceTitle": @"查找设备定位提醒",
        @"deviceBody": @"检测到「查找我的 iPhone」正在定位你的设备（{time}）",
        @"friendsTitle": @"好友查岗提醒",
        @"friendsBody": @"检测到「查找朋友」正在获取你的位置（{time}）"
    };
    FMAConfig *cfg = [FMAConfig configFromDictionary:legacy];
    assertTrue([cfg.deviceTitle isEqualToString:@"设备定位提醒"], "Legacy device title migrates");
    assertTrue([cfg.deviceBody containsString:@"「查找」App"], "Legacy device body migrates");
    assertTrue([cfg.friendsTitle isEqualToString:@"联系人定位提醒"], "Legacy friends title migrates");
    assertTrue([cfg.friendsBody containsString:@"「查找」App"], "Legacy friends body migrates");

    NSDictionary *custom = @{@"deviceBody": @"我的自定义文案 {time}"};
    FMAConfig *customCfg = [FMAConfig configFromDictionary:custom];
    assertTrue([customCfg.deviceBody isEqualToString:@"我的自定义文案 {time}"], "Custom template is not migrated");
}

static void testNotificationTypeSwitches(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700030000];

    // Device disabled, friends enabled: a device locate command is still classified but must not
    // trigger.
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = NO;
    cfg.cooldownSeconds = 30.0;
    cfg.notifyDevice = NO;
    cfg.notifyFriends = YES;
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    FMADetectionResult *device = [engine processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.icloud.findmydeviced"
                                                           category:@"_"
                                                            message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                          timestamp:t0];
    assertTrue(device != nil && !device.triggered, "A disabled device type does not trigger");
    assertTrue([device.trackType isEqualToString:kFMATrackTypeDevice],
               "The suppressed device event keeps its classification");
    assertTrue([device.verdict isEqualToString:@"suppressed-disabled-type"],
               "Disabled type suppression uses its own verdict");

    FMADetectionResult *friends = [engine processLogEventWithProcess:@"fmfd"
                                                           subsystem:@"com.apple.icloud.fmfd"
                                                            category:@"server"
                                                             message:@"publishLocation requested"
                                                           timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(friends != nil && friends.triggered, "The enabled friends type still triggers");

    // The suppressed device event must not occupy the device cooldown slot: re-enabling the
    // type should notify on the very next event, not wait for the cooldown to expire.
    engine.config.notifyDevice = YES;
    FMADetectionResult *deviceAfterEnable = [engine processLogEventWithProcess:@"findmydeviced"
                                                                     subsystem:@"com.apple.icloud.findmydeviced"
                                                                      category:@"_"
                                                                       message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                                     timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(deviceAfterEnable != nil && deviceAfterEnable.triggered,
               "Re-enabling a type notifies immediately (no cooldown slot consumed)");

    // Mirror case: friends disabled, device enabled.
    FMAConfig *friendsOffCfg = [FMAConfig defaultConfig];
    friendsOffCfg.sensitivity = FMASensitivityBalanced;
    friendsOffCfg.ignoreSelfFindMy = NO;
    friendsOffCfg.cooldownSeconds = 0;
    friendsOffCfg.notifyDevice = YES;
    friendsOffCfg.notifyFriends = NO;
    FMADetectionEngine *friendsOff = [[FMADetectionEngine alloc] initWithConfig:friendsOffCfg];

    FMADetectionResult *friendsSuppressed = [friendsOff processLogEventWithProcess:@"fmfd"
                                                                        subsystem:@"com.apple.icloud.fmfd"
                                                                         category:@"server"
                                                                          message:@"publishLocation requested"
                                                                        timestamp:t0];
    assertTrue(friendsSuppressed != nil && !friendsSuppressed.triggered,
               "A disabled friends type does not trigger");
    assertTrue([friendsSuppressed.trackType isEqualToString:kFMATrackTypeFriends],
               "The suppressed friends event keeps its classification");
    assertTrue([friendsSuppressed.verdict isEqualToString:@"suppressed-disabled-type"],
               "Disabled friends suppression uses its own verdict");

    FMADetectionResult *deviceOn = [friendsOff processLogEventWithProcess:@"findmydeviced"
                                                               subsystem:@"com.apple.icloud.findmydeviced"
                                                                category:@"_"
                                                                 message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                               timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(deviceOn != nil && deviceOn.triggered, "The enabled device type still triggers");

    // Config defaults and round trip: missing keys keep both types enabled; explicit values
    // survive parsing and serialization.
    FMAConfig *defaultsCfg = [FMAConfig configFromDictionary:@{}];
    assertTrue(defaultsCfg.notifyDevice && defaultsCfg.notifyFriends,
               "Config without the new keys defaults to notifying both types");
    FMAConfig *parsed = [FMAConfig configFromDictionary:@{@"notifyDevice": @NO, @"notifyFriends": @YES}];
    assertTrue(!parsed.notifyDevice && parsed.notifyFriends, "Per-type switches parse from JSON");
    NSDictionary *roundTrip = [[FMAConfig configFromDictionary:@{@"notifyDevice": @NO}] toDictionary];
    assertTrue([roundTrip[@"notifyDevice"] boolValue] == NO &&
               [roundTrip[@"notifyFriends"] boolValue] == YES,
               "The switch keys are written back to the config dictionary");
}

static void testExtraKeywordsRulesAndSuppression(void) {
    NSDate *t0 = [NSDate dateWithTimeIntervalSince1970:1700031000];

    // 1. extraKeywords on findmydeviced must still obey self-open foreground suppression
    // (only built-in remote locate commands bypass it).
    FMAConfig *cfg = [FMAConfig defaultConfig];
    cfg.sensitivity = FMASensitivityBalanced;
    cfg.ignoreSelfFindMy = YES;
    cfg.cooldownSeconds = 0;
    cfg.extraKeywords = @[@"customProbe", @"CLConnection"];
    FMADetectionEngine *engine = [[FMADetectionEngine alloc] initWithConfig:cfg];

    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"ProcessWorkspace"
                               message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                             timestamp:t0];

    FMADetectionResult *suppressed = [engine processLogEventWithProcess:@"findmydeviced"
                                                              subsystem:@"com.apple.icloud.findmydeviced"
                                                               category:@"_"
                                                                message:@"routine customProbe line"
                                                              timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(suppressed != nil && !suppressed.triggered,
               "extraKeywords hit on findmydeviced is suppressed while FindMy is foreground");
    assertTrue([suppressed.verdict isEqualToString:@"suppressed-self-open"],
               "extraKeywords foreground suppression uses suppressed-self-open verdict");

    // Built-in remote locate command still bypasses foreground suppression.
    FMADetectionResult *builtIn = [engine processLogEventWithProcess:@"findmydeviced"
                                                           subsystem:@"com.apple.icloud.findmydeviced"
                                                            category:@"_"
                                                             message:@"Using handler FMDCommandHandlerLocate for command type <private>"
                                                           timestamp:[t0 dateByAddingTimeInterval:2.0]];
    assertTrue(builtIn != nil && builtIn.triggered,
               "Built-in remote locate command still bypasses foreground suppression");

    // Once FindMy leaves foreground and grace expires, extraKeywords triggers normally.
    [engine processLogEventWithProcess:@"SpringBoard"
                             subsystem:@"com.apple.FrontBoard"
                              category:@"Process"
                               message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Unknown"
                             timestamp:[t0 dateByAddingTimeInterval:3.0]];
    FMADetectionResult *afterBg = [engine processLogEventWithProcess:@"findmydeviced"
                                                           subsystem:@"com.apple.icloud.findmydeviced"
                                                            category:@"_"
                                                             message:@"routine customProbe line"
                                                           timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(afterBg != nil && afterBg.triggered,
               "extraKeywords triggers on findmydeviced after leaving foreground");
    assertTrue([afterBg.trackType isEqualToString:kFMATrackTypeDevice],
               "extraKeywords on plain findmydeviced classifies findMyDevice");

    // 2. extraKeywords bypasses internal location callback noise filtering.
    FMADetectionResult *locHit = [engine processLogEventWithProcess:@"findmydeviced"
                                                          subsystem:@"com.apple.locationd.Core"
                                                           category:@"Client"
                                                            message:@"CLConnection::sendMessage customProbe"
                                                          timestamp:[t0 dateByAddingTimeInterval:12.0]];
    assertTrue(locHit != nil && locHit.triggered,
               "extraKeywords bypasses internal locationd/CLConnection noise filtering");

    // 3. extraKeywords inside Secure Locations classifies findMyFriends and obeys self-open.
    FMADetectionEngine *slEngine = [[FMADetectionEngine alloc] initWithConfig:cfg];
    [slEngine processLogEventWithProcess:@"SpringBoard"
                               subsystem:@"com.apple.FrontBoard"
                                category:@"ProcessWorkspace"
                                 message:@"[application<com.apple.findmy>:7727] Workspace assertion state did change: ForegroundFocal (acquireAssertion = YES)."
                               timestamp:t0];
    FMADetectionResult *slSuppressed = [slEngine processLogEventWithProcess:@"findmydeviced"
                                                                  subsystem:@"com.apple.icloud.findmydeviced"
                                                                   category:@"secureLocations"
                                                                    message:@"customProbe inside secureLocations"
                                                                  timestamp:[t0 dateByAddingTimeInterval:1.0]];
    assertTrue(slSuppressed != nil && !slSuppressed.triggered &&
               [slSuppressed.verdict isEqualToString:@"suppressed-self-open"],
               "extraKeywords inside secureLocations respects foreground suppression");

    [slEngine processLogEventWithProcess:@"SpringBoard"
                               subsystem:@"com.apple.FrontBoard"
                                category:@"Process"
                                 message:@"[application<com.apple.findmy>:7727] Setting process visibility to: Unknown"
                               timestamp:[t0 dateByAddingTimeInterval:2.0]];
    FMADetectionResult *slTriggered = [slEngine processLogEventWithProcess:@"findmydeviced"
                                                                 subsystem:@"com.apple.icloud.findmydeviced"
                                                                  category:@"secureLocations"
                                                                   message:@"customProbe inside secureLocations"
                                                                 timestamp:[t0 dateByAddingTimeInterval:10.0]];
    assertTrue(slTriggered != nil && slTriggered.triggered,
               "extraKeywords inside secureLocations triggers outside foreground");
    assertTrue([slTriggered.trackType isEqualToString:kFMATrackTypeFriends],
               "extraKeywords inside secureLocations classifies findMyFriends");
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        testStrictBalancedSensitiveFindMyDevice();
        testNoiseFiltering();
        testSelfOpenSuppressionAndCooldown();
        testForegroundStateProtectsLocalRefresh();
        testBackgroundGrace();
        testLifecyclePhrasePrecision();
        testVisibilityUnknownEndsSelfOpen();
        testAssertionReleaseDoesNotReenterForeground();
        testForegroundStateCap();
        testRemoteCommandBypassesSelfOpen();
        testRemoteCommandUsesConfiguredCooldown();
        testDeliveryFailureAllowsRetry();
        testCustomNotificationRendering();
        testBugFixesRegression();
        testDaemonPushReceiptCorrelation();
        testCalibratedDaemonKeywords();
        testFindMyAppBackgroundLogDoesNotSuppress();
        testCrossTypePushDoesNotCorrelate();
        testLocalFindMyClientRefreshDoesNotTrigger();
        testSecureLocationsContactClassification();
        testPushDeliveryLogsAreEvidenceOnly();
        testLocationManagerCallbackDoesNotTrigger();
        testSecureLocationsStartRequiresPush();
        testInternalCoreLocationCallbacksAreIgnored();
        testSecureLocationsStartSurvivesGenericPushOverwrite();
        testLocationSupportConnectionIsIgnored();
        testDeviceLocationsCategoryIsIgnored();
        testDeviceExtensionsCategoryIsIgnored();
        testDeviceLocateCommandAndInternalNoise();
        testDeviceModerateAndDefaultsLogsDoNotTrigger();
        testPushActivityOrdering();
        testStrictRequiresExplicitCommands();
        testCaptureVerdicts();
        testLegacyConfigTextMigration();
        testNotificationTypeSwitches();
        testExtraKeywordsRulesAndSuppression();
        printf("ALL DETECTION ENGINE TESTS PASSED\n");
    }
    return 0;
}
