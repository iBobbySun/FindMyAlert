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
        case "findMyDevice": return "查找我的 iPhone"
        case "findMyFriends": return "查找朋友"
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

    var parsedDate: Date? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: timestamp) { return d }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: timestamp)
    }

    var formattedTime: String {
        guard let d = parsedDate else { return timestamp }
        let fmt = DateFormatter()
        fmt.dateFormat = "MM-dd HH:mm:ss"
        return fmt.string(from: d)
    }

    static func loadAll() -> [AlertEvent] {
        guard let text = try? String(contentsOfFile: FMAPaths.eventsPath, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var items: [AlertEvent] = []
        items.reserveCapacity(lines.count)
        for line in lines {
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

    var formattedTime: String {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = isoFrac.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp)
        guard let d = date else { return timestamp }
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        return fmt.string(from: d)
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
    let eventsProcessed: UInt64
    let alertsTriggered: UInt64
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

    static let empty = RoothideStatus(detected: false, jbroot: "", installed: false)
}
