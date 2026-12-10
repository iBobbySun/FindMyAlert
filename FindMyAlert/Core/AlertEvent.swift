import Foundation

struct AlertEvent: Codable, Identifiable, Equatable {
    let id: String
    let timestamp: String
    let trackType: String
    let confidence: String
    let process: String
    let summary: String
    let matchedLines: [String]
    let deliveredTitle: String
    let deliveredSubtitle: String?
    let deliveredBody: String
    let deliverySuccess: Bool
    let deliveryMethod: String
    let deliveryError: String?

    var trackDisplayName: String {
        switch trackType {
        case "findMyDevice": return "查找设备"
        case "findMyFriends": return "查找联系人"
        default: return "查找位置"
        }
    }

    var confidenceDisplayName: String {
        switch confidence {
        case "high": return "高置信度"
        case "medium": return "中置信度"
        case "low": return "低置信度"
        default: return confidence
        }
    }

    private static let isoFracFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt
    }()

    private static let isoPlainFormatter: ISO8601DateFormatter = {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt
    }()

    private static let eventTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        return fmt
    }()

    static func parseISO(_ value: String) -> Date? {
        isoFracFormatter.date(from: value) ?? isoPlainFormatter.date(from: value)
    }

    var parsedDate: Date? {
        AlertEvent.parseISO(timestamp)
    }

    var formattedTime: String {
        guard let d = parsedDate else { return timestamp }
        return AlertEvent.eventTimeFormatter.string(from: d)
    }

    static func loadAll() -> [AlertEvent] {
        guard let text = try? String(contentsOfFile: FMAPaths.eventsPath, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var items: [AlertEvent] = []
        let recent = lines.suffix(500)
        items.reserveCapacity(recent.count)
        for line in recent {
            if let data = line.data(using: .utf8),
               let ev = try? decoder.decode(AlertEvent.self, from: data) {
                items.append(ev)
            }
        }
        return items.reversed()
    }
}

struct RawLogEntry: Codable, Identifiable, Equatable {
    let id: String
    let timestamp: String
    let process: String
    let subsystem: String
    let category: String
    let message: String

    private static let rawTimeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt
    }()

    var formattedTime: String {
        guard let d = AlertEvent.parseISO(timestamp) else { return timestamp }
        return RawLogEntry.rawTimeFormatter.string(from: d)
    }

    static func loadRecent() -> [RawLogEntry] {
        guard let text = try? String(contentsOfFile: FMAPaths.rawLogsPath, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var items: [RawLogEntry] = []
        for line in lines.suffix(200) {
            if let data = line.data(using: .utf8),
               let entry = try? decoder.decode(RawLogEntry.self, from: data) {
                items.append(entry)
            }
        }
        return items.reversed()
    }
}

struct DaemonSnapshot: Codable, Equatable {
    let pid: Int
    let startedAt: String
    let updatedAt: String
    let streamActive: Bool
    /// connecting / receiving / error. Optional so snapshots written by older daemons still decode.
    let streamState: String?
    /// Calibration capture progress; optional for snapshots from older daemons.
    let captureActive: Bool?
    let captureLines: Int?
    let eventsProcessed: UInt64
    let alertsTriggered: UInt64
    let droppedEvents: UInt64?
    let lastEventAt: String?
    let lastError: String
    let lastDeliveryResult: String
}

struct DaemonStatusResponse: Codable {
    let running: Bool
    let pid: Int
    let snapshot: DaemonSnapshot?
}

struct RoothideStatus: Codable, Equatable {
    let detected: Bool
    let jbroot: String
    let installed: Bool
    let stale: Bool?

    var isStale: Bool { stale ?? false }

    static let empty = RoothideStatus(detected: false, jbroot: "", installed: false, stale: false)
}
