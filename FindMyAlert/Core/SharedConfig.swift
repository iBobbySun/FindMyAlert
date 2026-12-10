import Foundation

enum FMAPaths {
    static let stateDir = "/var/mobile/Library/Preferences/FindMyAlert"
    static let configPath = "/var/mobile/Library/Preferences/FindMyAlert/config.json"
    static let eventsPath = "/var/mobile/Library/Preferences/FindMyAlert/events.jsonl"
    static let rawLogsPath = "/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl"
    static let capturePath = "/var/mobile/Library/Preferences/FindMyAlert/capture.jsonl"
    static let daemonPidPath = "/var/mobile/Library/Preferences/FindMyAlert/daemon.pid"
    static let daemonStatusPath = "/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json"
    static let daemonLogPath = "/var/mobile/Library/Preferences/FindMyAlert/daemon.log"

    static let bundleId = "com.findmyalert.app"
    static let darwinConfigChanged = "com.findmyalert.app.configChanged"
    static let darwinEventPosted = "com.findmyalert.app.event"
    static let darwinTestNotify = "com.findmyalert.app.testNotify"
}

enum DetectionSensitivity: Int, Codable, CaseIterable, Identifiable {
    case strict = 0
    case balanced = 1
    case sensitive = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .strict: return "严格防误报"
        case .balanced: return "标准推荐"
        case .sensitive: return "高灵敏度"
        }
    }

    var description: String {
        switch self {
        case .strict: return "需同时匹配 APNs 推送唤醒与明确的定位指令，误报极低"
        case .balanced: return "匹配推送链或强定位指令即报警，兼顾准确率与灵敏度"
        case .sensitive: return "捕获任一查找相关推送或定位调用即报警，适合调试"
        }
    }
}

struct NotificationPreset: Identifiable {
    let id: String
    let name: String
    let badge: String
    let title: String
    let subtitle: String
    let body: String
}

struct AlertConfig: Codable, Equatable {
    var notificationTitle: String = "查岗提醒"
    var notificationSubtitle: String = ""
    var notificationBody: String = "检测到「{type}」正在获取你的位置（{time}）"
    var useSeparateTemplates: Bool = false
    var deviceTitle: String = "设备定位提醒"
    var deviceBody: String = "检测到「查找」App 正在定位你的设备（{time}）"
    var friendsTitle: String = "联系人定位提醒"
    var friendsBody: String = "检测到「查找」App 正在通过联系人获取你的位置（{time}）"
    var soundEnabled: Bool = true
    var timeSensitive: Bool = true
    var systemAlertFallback: Bool = false
    var sensitivity: Int = DetectionSensitivity.balanced.rawValue
    var cooldownSeconds: Double = 30
    var ignoreSelfFindMy: Bool = true
    /// Per-type notification switches. A disabled type is still evaluated (and shown in the live
    /// log), it just never notifies.
    var notifyDevice: Bool = true
    var notifyFriends: Bool = true
    var includeDebugLogs: Bool = false
    var extraKeywords: [String] = []
    /// Epoch seconds until which the daemon records a calibration capture; 0 when off.
    var captureUntil: Double = 0

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AlertConfig()
        notificationTitle = try container.decodeIfPresent(String.self, forKey: .notificationTitle) ?? defaults.notificationTitle
        notificationSubtitle = try container.decodeIfPresent(String.self, forKey: .notificationSubtitle) ?? defaults.notificationSubtitle
        notificationBody = try container.decodeIfPresent(String.self, forKey: .notificationBody) ?? defaults.notificationBody
        useSeparateTemplates = try container.decodeIfPresent(Bool.self, forKey: .useSeparateTemplates) ?? defaults.useSeparateTemplates
        deviceTitle = try container.decodeIfPresent(String.self, forKey: .deviceTitle) ?? defaults.deviceTitle
        deviceBody = try container.decodeIfPresent(String.self, forKey: .deviceBody) ?? defaults.deviceBody
        friendsTitle = try container.decodeIfPresent(String.self, forKey: .friendsTitle) ?? defaults.friendsTitle
        friendsBody = try container.decodeIfPresent(String.self, forKey: .friendsBody) ?? defaults.friendsBody
        soundEnabled = try container.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? defaults.soundEnabled
        timeSensitive = try container.decodeIfPresent(Bool.self, forKey: .timeSensitive) ?? defaults.timeSensitive
        systemAlertFallback = try container.decodeIfPresent(Bool.self, forKey: .systemAlertFallback) ?? defaults.systemAlertFallback
        sensitivity = try container.decodeIfPresent(Int.self, forKey: .sensitivity) ?? defaults.sensitivity
        cooldownSeconds = try container.decodeIfPresent(Double.self, forKey: .cooldownSeconds) ?? defaults.cooldownSeconds
        captureUntil = try container.decodeIfPresent(Double.self, forKey: .captureUntil) ?? defaults.captureUntil
        ignoreSelfFindMy = try container.decodeIfPresent(Bool.self, forKey: .ignoreSelfFindMy) ?? defaults.ignoreSelfFindMy
        notifyDevice = try container.decodeIfPresent(Bool.self, forKey: .notifyDevice) ?? defaults.notifyDevice
        notifyFriends = try container.decodeIfPresent(Bool.self, forKey: .notifyFriends) ?? defaults.notifyFriends
        includeDebugLogs = try container.decodeIfPresent(Bool.self, forKey: .includeDebugLogs) ?? defaults.includeDebugLogs
        extraKeywords = try container.decodeIfPresent([String].self, forKey: .extraKeywords) ?? defaults.extraKeywords
    }

    static let presets: [NotificationPreset] = [
        NotificationPreset(
            id: "default",
            name: "默认查岗提醒",
            badge: "直观",
            title: "查岗提醒",
            subtitle: "",
            body: "检测到「{type}」正在获取你的位置（{time}）"
        ),
        NotificationPreset(
            id: "express",
            name: "快递驿站伪装",
            badge: "隐蔽",
            title: "驿站取件通知",
            subtitle: "菜鸟驿站",
            body: "您的包裹已到站，请凭取件码 8-2-1042 及时前往驿站领取。"
        ),
        NotificationPreset(
            id: "meeting",
            name: "日程会议伪装",
            badge: "隐蔽",
            title: "日程提醒",
            subtitle: "15分钟后开始",
            body: "项目进度同步会议即将开始，请提前准备相关资料。"
        ),
        NotificationPreset(
            id: "system",
            name: "系统同步伪装",
            badge: "低调",
            title: "系统维护提示",
            subtitle: "",
            body: "iCloud 后台同步已完成（{time}），无需额外操作。"
        )
    ]

    static func ensureDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: FMAPaths.stateDir) {
            try? fm.createDirectory(atPath: FMAPaths.stateDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // Only the app (mobile) and the root daemon need this directory.
        chmod(FMAPaths.stateDir, 0o700)
    }

    static func load() -> AlertConfig {
        ensureDirectory()
        guard FileManager.default.fileExists(atPath: FMAPaths.configPath) else {
            let def = AlertConfig()
            def.save(notifyDaemon: false)
            return def
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: FMAPaths.configPath)),
              var decoded = try? JSONDecoder().decode(AlertConfig.self, from: data) else {
            // Preserve user's existing file on disk instead of overwriting on partial decode failures
            return AlertConfig()
        }
        if decoded.migrateLegacyDefaults() {
            decoded.save(notifyDaemon: false)
        }
        return decoded
    }

    /// Migrate the pre-1.0.3 default copy to the neutral "查找" App wording.
    /// Exact matches only, so user-customized templates are preserved.
    mutating func migrateLegacyDefaults() -> Bool {
        var changed = false
        if deviceTitle == "查找设备定位提醒" {
            deviceTitle = "设备定位提醒"
            changed = true
        }
        if deviceBody == "检测到「查找我的 iPhone」正在定位你的设备（{time}）" {
            deviceBody = "检测到「查找」App 正在定位你的设备（{time}）"
            changed = true
        }
        if friendsTitle == "好友查岗提醒" {
            friendsTitle = "联系人定位提醒"
            changed = true
        }
        if friendsBody == "检测到「查找朋友」正在获取你的位置（{time}）" {
            friendsBody = "检测到「查找」App 正在通过联系人获取你的位置（{time}）"
            changed = true
        }
        return changed
    }

    func save(notifyDaemon: Bool = true) {
        AlertConfig.ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(self) {
            try? data.write(to: URL(fileURLWithPath: FMAPaths.configPath), options: .atomic)
            chmod(FMAPaths.configPath, 0o600)
        }
        if notifyDaemon {
            fmaPostDarwinNotification(FMAPaths.darwinConfigChanged)
        }
    }

    func renderPreview(trackType: String = "findMyFriends",
                       process: String = "fmfd",
                       detail: String = "refreshLocation",
                       date: Date = Date()) -> (title: String, subtitle: String, body: String) {
        var titleTpl = notificationTitle
        let subTpl = notificationSubtitle
        var bodyTpl = notificationBody

        if useSeparateTemplates {
            if trackType == "findMyDevice" {
                if !deviceTitle.isEmpty { titleTpl = deviceTitle }
                if !deviceBody.isEmpty { bodyTpl = deviceBody }
            } else if trackType == "findMyFriends" {
                if !friendsTitle.isEmpty { titleTpl = friendsTitle }
                if !friendsBody.isEmpty { bodyTpl = friendsBody }
            }
        }

        return (
            replacePlaceholders(titleTpl, trackType: trackType, process: process, detail: detail, date: date),
            replacePlaceholders(subTpl, trackType: trackType, process: process, detail: detail, date: date),
            replacePlaceholders(bodyTpl, trackType: trackType, process: process, detail: detail, date: date)
        )
    }

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return fmt
    }()

    private func replacePlaceholders(_ template: String,
                                     trackType: String,
                                     process: String,
                                     detail: String,
                                     date: Date) -> String {
        guard !template.isEmpty else { return "" }
        let typeDisplay: String
        switch trackType {
        case "findMyDevice": typeDisplay = "查找设备"
        case "findMyFriends": typeDisplay = "查找联系人"
        default: typeDisplay = "查找位置"
        }

        return template
            .replacingOccurrences(of: "{type}", with: typeDisplay)
            .replacingOccurrences(of: "{time}", with: AlertConfig.timeFormatter.string(from: date))
            .replacingOccurrences(of: "{date}", with: AlertConfig.dateFormatter.string(from: date))
            .replacingOccurrences(of: "{process}", with: process)
            .replacingOccurrences(of: "{detail}", with: detail)
    }
}
