import Foundation
import UserNotifications
import UIKit

final class NotificationManager: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    @Published var authorizationStatus: UNAuthorizationStatus = .notDetermined
    @Published var lastTestStatusMessage: String = ""

    private static let deliveredFallbackIdsKey = "com.findmyalert.deliveredFallbackEventIds"
    private static let maxStoredFallbackIds = 200
    private var deliveredFallbackEventIds: [String] = []
    private var deliveredFallbackEventIdSet: Set<String> = []

    override private init() {
        super.init()
        if let saved = UserDefaults.standard.stringArray(forKey: Self.deliveredFallbackIdsKey) {
            deliveredFallbackEventIds = Array(saved.suffix(Self.maxStoredFallbackIds))
            deliveredFallbackEventIdSet = Set(deliveredFallbackEventIds)
        }
        UNUserNotificationCenter.current().delegate = self
        refreshAuthorizationStatus()
    }

    func refreshAuthorizationStatus(completion: ((UNAuthorizationStatus) -> Void)? = nil) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                self.authorizationStatus = settings.authorizationStatus
                completion?(settings.authorizationStatus)
            }
        }
    }

    func requestAuthorization(completion: ((Bool) -> Void)? = nil) {
        let options: UNAuthorizationOptions = [.alert, .sound, .badge]
        UNUserNotificationCenter.current().requestAuthorization(options: options) { granted, _ in
            DispatchQueue.main.async {
                self.refreshAuthorizationStatus()
                completion?(granted)
            }
        }
    }

    func openSystemNotificationSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    func sendLocalTestNotification(config: AlertConfig) {
        let preview = config.renderPreview(
            trackType: "findMyFriends",
            process: "fmfd",
            detail: "本地测试通知"
        )
        sendLocalNotification(
            title: preview.title,
            subtitle: preview.subtitle,
            body: preview.body,
            soundEnabled: config.soundEnabled,
            timeSensitive: config.timeSensitive
        ) { [weak self] error in
            DispatchQueue.main.async {
                if let error = error {
                    self?.lastTestStatusMessage = "App 通知发送失败: \(error.localizedDescription)"
                } else {
                    self?.lastTestStatusMessage = "已发送 App 测试通知"
                }
            }
        }
    }

    func deliverFallbacksIfNeeded(forEvents events: [AlertEvent], config: AlertConfig) {
        // `events` is ordered newest-first; scan recent failed deliveries and relay every
        // undelivered event within the 60 s window in chronological order so back-to-back failures
        // do not silently drop the older alert.
        let now = Date()
        var pending: [AlertEvent] = []
        for event in events {
            if let date = event.parsedDate, abs(now.timeIntervalSince(date)) > 60 {
                continue
            }
            guard !event.deliverySuccess, !deliveredFallbackEventIdSet.contains(event.id) else {
                continue
            }
            pending.append(event)
        }
        guard !pending.isEmpty else { return }

        for event in pending.reversed() {
            deliveredFallbackEventIds.append(event.id)
            deliveredFallbackEventIdSet.insert(event.id)
            sendLocalNotification(
                title: event.deliveredTitle,
                subtitle: event.deliveredSubtitle ?? "",
                body: event.deliveredBody,
                soundEnabled: config.soundEnabled,
                timeSensitive: config.timeSensitive
            )
        }
        if deliveredFallbackEventIds.count > Self.maxStoredFallbackIds {
            deliveredFallbackEventIds = Array(deliveredFallbackEventIds.suffix(Self.maxStoredFallbackIds))
            deliveredFallbackEventIdSet = Set(deliveredFallbackEventIds)
        }
        UserDefaults.standard.set(deliveredFallbackEventIds, forKey: Self.deliveredFallbackIdsKey)
    }

    private func sendLocalNotification(title: String,
                                       subtitle: String,
                                       body: String,
                                       soundEnabled: Bool,
                                       timeSensitive: Bool,
                                       completion: ((Error?) -> Void)? = nil) {
        let content = UNMutableNotificationContent()
        var finalBody = body
        if title.isEmpty && subtitle.isEmpty && finalBody.isEmpty {
            finalBody = "新消息"
        }
        content.title = title
        if !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = finalBody
        if soundEnabled {
            content.sound = .default
        }
        if #available(iOS 15.0, *) {
            content.interruptionLevel = timeSensitive ? .timeSensitive : .active
        }

        let request = UNNotificationRequest(
            identifier: "fma-app-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { error in
            completion?(error)
        }
    }

    // Ensure banner & sound still present while app is in foreground
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if #available(iOS 14.0, *) {
            completionHandler([.banner, .list, .sound])
        } else {
            completionHandler([.alert, .sound])
        }
    }
}
