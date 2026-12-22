import Foundation

private func assertEqual<T: Equatable>(_ lhs: T, _ rhs: T, _ name: String) {
    if lhs != rhs {
        fputs("FAILED: \(name)\n  swift=\(lhs)\n  objc =\(rhs)\n", stderr)
        exit(1)
    }
    print("PASS: \(name)")
}

private func assertTrue(_ cond: Bool, _ name: String) {
    if !cond {
        fputs("FAILED: \(name)\n", stderr)
        exit(1)
    }
    print("PASS: \(name)")
}

@main
enum ConfigParityTest {
    static func main() {
        testPathAndIdentifierParity()
        testDefaultConfigParity()
        testLegacyMigrationParity()
        testRenderParity()
        print("ALL CONFIG PARITY TESTS PASSED")
    }

    static func testPathAndIdentifierParity() {
        assertEqual(FMAPaths.stateDir, kFMAStateDir, "stateDir parity")
        assertEqual(FMAPaths.configPath, kFMAConfigPath, "configPath parity")
        assertEqual(FMAPaths.eventsPath, kFMAEventsPath, "eventsPath parity")
        assertEqual(FMAPaths.rawLogsPath, kFMARawLogsPath, "rawLogsPath parity")
        assertEqual(FMAPaths.capturePath, kFMACapturePath, "capturePath parity")
        assertEqual(FMAPaths.daemonPidPath, kFMADaemonPidPath, "daemonPidPath parity")
        assertEqual(FMAPaths.daemonStatusPath, kFMADaemonStatusPath, "daemonStatusPath parity")
        assertEqual(FMAPaths.daemonLogPath, kFMADaemonLogPath, "daemonLogPath parity")
        assertEqual(FMAPaths.bundleId, kFMABundleIdentifier, "bundleId parity")
        assertEqual(FMAPaths.darwinConfigChanged, kFMADarwinConfigChanged, "darwinConfigChanged parity")
        assertEqual(FMAPaths.darwinEventPosted, kFMADarwinEventPosted, "darwinEventPosted parity")
        assertEqual(FMAPaths.darwinTestNotify, kFMADarwinTestNotify, "darwinTestNotify parity")
        assertEqual(FMAPaths.darwinClearRawLogs, kFMADarwinClearRawLogs, "darwinClearRawLogs parity")
    }

    static func testDefaultConfigParity() {
        let swiftCfg = AlertConfig()
        let objcCfg = FMAConfig.default()

        assertEqual(swiftCfg.notificationTitle, objcCfg.notificationTitle, "default notificationTitle parity")
        assertEqual(swiftCfg.notificationSubtitle, objcCfg.notificationSubtitle, "default notificationSubtitle parity")
        assertEqual(swiftCfg.notificationBody, objcCfg.notificationBody, "default notificationBody parity")
        assertEqual(swiftCfg.useSeparateTemplates, objcCfg.useSeparateTemplates, "default useSeparateTemplates parity")
        assertEqual(swiftCfg.deviceTitle, objcCfg.deviceTitle, "default deviceTitle parity")
        assertEqual(swiftCfg.deviceBody, objcCfg.deviceBody, "default deviceBody parity")
        assertEqual(swiftCfg.friendsTitle, objcCfg.friendsTitle, "default friendsTitle parity")
        assertEqual(swiftCfg.friendsBody, objcCfg.friendsBody, "default friendsBody parity")
        assertEqual(swiftCfg.soundEnabled, objcCfg.soundEnabled, "default soundEnabled parity")
        assertEqual(swiftCfg.timeSensitive, objcCfg.timeSensitive, "default timeSensitive parity")
        assertEqual(swiftCfg.systemAlertFallback, objcCfg.systemAlertFallback, "default systemAlertFallback parity")
        assertEqual(swiftCfg.sensitivity, objcCfg.sensitivity.rawValue, "default sensitivity parity")
        assertEqual(swiftCfg.cooldownSeconds, objcCfg.cooldownSeconds, "default cooldownSeconds parity")
        assertEqual(swiftCfg.captureUntil, objcCfg.captureUntil, "default captureUntil parity")
        assertEqual(swiftCfg.ignoreSelfFindMy, objcCfg.ignoreSelfFindMy, "default ignoreSelfFindMy parity")
        assertEqual(swiftCfg.notifyDevice, objcCfg.notifyDevice, "default notifyDevice parity")
        assertEqual(swiftCfg.notifyFriends, objcCfg.notifyFriends, "default notifyFriends parity")
        assertEqual(swiftCfg.includeDebugLogs, objcCfg.includeDebugLogs, "default includeDebugLogs parity")
        assertEqual(swiftCfg.extraKeywords, objcCfg.extraKeywords, "default extraKeywords parity")
    }

    static func testLegacyMigrationParity() {
        let legacyDict: [String: Any] = [
            "deviceTitle": FMA_LEGACY_DEVICE_TITLE,
            "deviceBody": FMA_LEGACY_DEVICE_BODY,
            "friendsTitle": FMA_LEGACY_FRIENDS_TITLE,
            "friendsBody": FMA_LEGACY_FRIENDS_BODY
        ]
        let jsonData = try! JSONSerialization.data(withJSONObject: legacyDict, options: [])
        var swiftCfg = try! JSONDecoder().decode(AlertConfig.self, from: jsonData)
        let migrated = swiftCfg.migrateLegacyDefaults()
        let objcCfg = FMAConfig(from: legacyDict)

        assertTrue(migrated, "Swift migrateLegacyDefaults reports changed for pre-1.0.3 strings")
        assertEqual(swiftCfg.deviceTitle, objcCfg.deviceTitle, "migrated deviceTitle parity")
        assertEqual(swiftCfg.deviceBody, objcCfg.deviceBody, "migrated deviceBody parity")
        assertEqual(swiftCfg.friendsTitle, objcCfg.friendsTitle, "migrated friendsTitle parity")
        assertEqual(swiftCfg.friendsBody, objcCfg.friendsBody, "migrated friendsBody parity")

        // User-customized templates must be preserved by both sides.
        let customDict: [String: Any] = [
            "deviceTitle": "自定义设备标题",
            "deviceBody": "自定义设备正文",
            "friendsTitle": "自定义联系人标题",
            "friendsBody": "自定义联系人正文"
        ]
        let customData = try! JSONSerialization.data(withJSONObject: customDict, options: [])
        var customSwift = try! JSONDecoder().decode(AlertConfig.self, from: customData)
        let customMigrated = customSwift.migrateLegacyDefaults()
        let customObjc = FMAConfig(from: customDict)

        assertTrue(!customMigrated, "Swift migrateLegacyDefaults preserves custom templates")
        assertEqual(customSwift.deviceTitle, customObjc.deviceTitle, "custom deviceTitle parity")
        assertEqual(customSwift.deviceBody, customObjc.deviceBody, "custom deviceBody parity")
        assertEqual(customSwift.friendsTitle, customObjc.friendsTitle, "custom friendsTitle parity")
        assertEqual(customSwift.friendsBody, customObjc.friendsBody, "custom friendsBody parity")
    }

    static func testRenderParity() {
        let fixedDate = Date(timeIntervalSince1970: 1765000123)
        let cases: [(String, String, String, Bool)] = [
            (kFMATrackTypeDevice, "findmydeviced", "locateCommand", false),
            (kFMATrackTypeFriends, "fmfd", "refreshLocation", false),
            (kFMATrackTypeGeneric, "findmylocateagent", "genericLocate", false),
            (kFMATrackTypeDevice, "findmydeviced", "locateCommand", true),
            (kFMATrackTypeFriends, "fmfd", "refreshLocation", true),
            (kFMATrackTypeGeneric, "findmylocateagent", "genericLocate", true),
        ]

        for (trackType, process, detail, separate) in cases {
            var swiftCfg = AlertConfig()
            swiftCfg.useSeparateTemplates = separate
            swiftCfg.notificationSubtitle = "[{process}] {date}"
            let swiftRendered = swiftCfg.renderPreview(
                trackType: trackType,
                process: process,
                detail: detail,
                date: fixedDate
            )

            let objcCfg = FMAConfig.default()
            objcCfg.useSeparateTemplates = separate
            objcCfg.notificationSubtitle = "[{process}] {date}"
            let engine = FMADetectionEngine(config: objcCfg)

            var objcTitle: NSString = ""
            var objcSubtitle: NSString = ""
            var objcBody: NSString = ""
            engine.renderNotification(
                forType: trackType,
                process: process,
                detail: detail,
                timestamp: fixedDate,
                outTitle: &objcTitle,
                outSubtitle: &objcSubtitle,
                outBody: &objcBody
            )

            let label = "\(trackType) separate=\(separate)"
            assertEqual(swiftRendered.title, objcTitle as String, "render title parity (\(label))")
            assertEqual(swiftRendered.subtitle, objcSubtitle as String, "render subtitle parity (\(label))")
            assertEqual(swiftRendered.body, objcBody as String, "render body parity (\(label))")
        }

        // Verify all 5 placeholders render identically in one custom template.
        var allPlaceholdersSwift = AlertConfig()
        allPlaceholdersSwift.notificationTitle = "{type}|{process}"
        allPlaceholdersSwift.notificationSubtitle = "{time}"
        allPlaceholdersSwift.notificationBody = "{date} :: {detail}"
        let sw = allPlaceholdersSwift.renderPreview(
            trackType: kFMATrackTypeDevice,
            process: "findmydeviced",
            detail: "startLocationMonitoring",
            date: fixedDate
        )

        let allPlaceholdersObjc = FMAConfig.default()
        allPlaceholdersObjc.notificationTitle = "{type}|{process}"
        allPlaceholdersObjc.notificationSubtitle = "{time}"
        allPlaceholdersObjc.notificationBody = "{date} :: {detail}"
        let engine = FMADetectionEngine(config: allPlaceholdersObjc)
        var t: NSString = ""
        var s: NSString = ""
        var b: NSString = ""
        engine.renderNotification(
            forType: kFMATrackTypeDevice,
            process: "findmydeviced",
            detail: "startLocationMonitoring",
            timestamp: fixedDate,
            outTitle: &t,
            outSubtitle: &s,
            outBody: &b
        )
        assertEqual(sw.title, t as String, "all-placeholders title parity")
        assertEqual(sw.subtitle, s as String, "all-placeholders subtitle parity")
        assertEqual(sw.body, b as String, "all-placeholders body parity")
    }
}
