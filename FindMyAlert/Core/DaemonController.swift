import Foundation
import Combine
import Darwin

final class DaemonController: ObservableObject {
    static let shared = DaemonController()

    @Published var config: AlertConfig
    @Published var isRunning: Bool = false
    @Published var daemonPid: Int = 0
    @Published var snapshot: DaemonSnapshot? = nil
    @Published var events: [AlertEvent] = []
    @Published var rawLogs: [RawLogEntry] = []
    @Published var roothideStatus: RoothideStatus = .empty
    @Published var isBusy: Bool = false
    @Published var actionFeedback: String = ""

    private let workQueue = DispatchQueue(label: "com.findmyalert.app.controller", qos: .userInitiated)
    private var pollTimer: Timer?
    private var observerRegistered = false
    private var cancellables = Set<AnyCancellable>()
    /// File signatures (size + mtime) of the records last decoded; an unchanged file is not
    /// parsed again on the next poll tick.
    private var eventsSignature = ""
    private var rawSignature = ""
    private let pollInterval: TimeInterval = 5.0

    private var rootHelperPath: String {
        Bundle.main.url(forAuxiliaryExecutable: "FindMyAlertRootHelper")?.path
        ?? Bundle.main.bundlePath + "/FindMyAlertRootHelper"
    }

    private var daemonBinaryPath: String {
        Bundle.main.url(forAuxiliaryExecutable: "FindMyAlertDaemon")?.path
        ?? Bundle.main.bundlePath + "/FindMyAlertDaemon"
    }

    private init() {
        self.config = AlertConfig.load()
        $config
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.saveConfig()
            }
            .store(in: &cancellables)
        refreshAll()
        startPolling()
        registerDarwinObserver()
    }

    deinit {
        pollTimer?.invalidate()
    }

    func registerDarwinObserver() {
        guard !observerRegistered else { return }
        observerRegistered = true
        let observerPtr = Unmanaged.passUnretained(self).toOpaque()
        fmaRegisterDarwinNotificationObserver(observerPtr, FMAPaths.darwinEventPosted) { _, observer, _, _, _ in
            let controller = Unmanaged<DaemonController>.fromOpaque(observer).takeUnretainedValue()
            controller.reloadLogsAndEvents {
                if let latest = controller.events.first {
                    NotificationManager.shared.deliverFallbackIfNeeded(forLatestEvent: latest, config: controller.config)
                }
            }
        }
    }

    func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.refreshStatusAndLogs()
        }
    }

    /// The timer only matters while the app is on screen; it is paused when the app goes to the
    /// background and restarted by `resumePolling`.
    func pausePolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func resumePolling() {
        if pollTimer == nil {
            startPolling()
        }
    }

    func saveConfig() {
        config.save(notifyDaemon: true)
    }

    /// Starts a bounded calibration capture: the daemon records every delivered log line of the
    /// watched processes together with the engine's verdict until the deadline or line limit.
    func startCapture(minutes: Double = 10) {
        config.captureUntil = Date().timeIntervalSince1970 + minutes * 60
        saveConfig()
        refreshAfterConfigChange()
    }

    func stopCapture() {
        config.captureUntil = 0
        saveConfig()
        refreshAfterConfigChange()
    }

    private func refreshAfterConfigChange() {
        // The daemon applies the new config from the Darwin notification; re-read its status
        // shortly afterwards so captureActive / captureLines reflect the change.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.refreshStatusAndLogs()
        }
    }

    func refreshAll() {
        refreshStatusAndLogs()
        refreshRoothideStatus()
    }

    func reloadLogsAndEvents(completion: (() -> Void)? = nil) {
        workQueue.async {
            let loadedEvents = AlertEvent.loadAll()
            let loadedRaw = RawLogEntry.loadRecent()
            self.eventsSignature = Self.fileSignature(FMAPaths.eventsPath)
            self.rawSignature = Self.fileSignature(FMAPaths.rawLogsPath)
            DispatchQueue.main.async {
                self.events = loadedEvents
                self.rawLogs = loadedRaw
                completion?()
            }
        }
    }

    func refreshStatusAndLogs() {
        workQueue.async {
            // The status file is app-readable, so polling no longer spawns the root helper; the
            // helper is only used for actions now.
            let snapshot = Self.readStatusSnapshot()
            let running = Self.isDaemonRunning(snapshot: snapshot)

            let eventsSignature = Self.fileSignature(FMAPaths.eventsPath)
            let rawSignature = Self.fileSignature(FMAPaths.rawLogsPath)
            let eventsChanged = eventsSignature != self.eventsSignature
            let rawChanged = rawSignature != self.rawSignature
            let loadedEvents = eventsChanged ? AlertEvent.loadAll() : nil
            let loadedRaw = rawChanged ? RawLogEntry.loadRecent() : nil
            if eventsChanged { self.eventsSignature = eventsSignature }
            if rawChanged { self.rawSignature = rawSignature }

            DispatchQueue.main.async {
                self.isRunning = running
                self.daemonPid = running ? (snapshot?.pid ?? 0) : 0
                self.snapshot = snapshot
                if let events = loadedEvents { self.events = events }
                if let raw = loadedRaw { self.rawLogs = raw }
            }
        }
    }

    private static func readStatusSnapshot() -> DaemonSnapshot? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: FMAPaths.daemonStatusPath)) else {
            return nil
        }
        return try? JSONDecoder().decode(DaemonSnapshot.self, from: data)
    }

    private static func isDaemonRunning(snapshot: DaemonSnapshot?) -> Bool {
        guard let pid = snapshot?.pid, pid > 1 else { return false }
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
    }

    private static func fileSignature(_ path: String) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return "missing"
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(size):\(mtime)"
    }

    func startDaemon() {
        saveConfig()
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            var outStr: NSString?
            var errStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["start", self.daemonBinaryPath], &outStr, &errStr)
            let msg: String
            if rc == 0 {
                msg = "后台监控守护进程已启动"
            } else {
                msg = "启动失败 (\(rc)): \((outStr as String?) ?? "") \((errStr as String?) ?? "")"
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.actionFeedback = msg
                self.refreshStatusAndLogs()
            }
        }
    }

    func stopDaemon() {
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            var outStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["stop"], &outStr, nil)
            DispatchQueue.main.async {
                self.isBusy = false
                self.actionFeedback = rc == 0 ? "后台监控已停止" : "停止失败 (\(rc))"
                self.refreshStatusAndLogs()
            }
        }
    }

    func restartDaemon() {
        saveConfig()
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            _ = fmaSpawnRoot(self.rootHelperPath, ["stop"], nil, nil)
            var outStr: NSString?
            var errStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["start", self.daemonBinaryPath], &outStr, &errStr)
            DispatchQueue.main.async {
                self.isBusy = false
                self.actionFeedback = rc == 0 ? "守护进程已重启" : "重启失败 (\(rc)): \((errStr as String?) ?? "")"
                self.refreshStatusAndLogs()
            }
        }
    }

    func sendDaemonTestNotification() {
        saveConfig()
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            var outStr: NSString?
            var errStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["test-notify", self.daemonBinaryPath], &outStr, &errStr)
            var message = ""
            if let str = outStr as String?, let data = str.data(using: .utf8),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let delivery = dict["delivery"] as? [String: Any] {
                let ok = (delivery["success"] as? Bool) ?? false
                let err = (delivery["error"] as? String) ?? ""
                message = ok ? "守护进程测试通知已成功提交到系统通知中心" : "守护进程通知失败: \(err)"
            } else {
                message = rc == 0 ? "测试通知已触发" : "执行失败 (\(rc)): \((errStr as String?) ?? "")"
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.actionFeedback = message
                self.refreshStatusAndLogs()
            }
        }
    }

    func refreshRoothideStatus() {
        workQueue.async {
            var outStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["roothide-status"], &outStr, nil)
            if rc == 0, let str = outStr as String?, let data = str.data(using: .utf8),
               let status = try? JSONDecoder().decode(RoothideStatus.self, from: data) {
                DispatchQueue.main.async {
                    self.roothideStatus = status
                }
            }
        }
    }

    func installRoothideLaunchDaemon() {
        saveConfig()
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            var outStr: NSString?
            var errStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["roothide-install", self.daemonBinaryPath], &outStr, &errStr)
            DispatchQueue.main.async {
                self.isBusy = false
                if rc == 0 {
                    self.actionFeedback = "已安装 Dopamine roothide 开机自启守护服务"
                } else {
                    self.actionFeedback = "安装自启失败: \((outStr as String?) ?? "") \((errStr as String?) ?? "")"
                }
                self.refreshAll()
            }
        }
    }

    func uninstallRoothideLaunchDaemon() {
        isBusy = true
        actionFeedback = ""
        workQueue.async {
            var outStr: NSString?
            let rc = fmaSpawnRoot(self.rootHelperPath, ["roothide-uninstall"], &outStr, nil)
            DispatchQueue.main.async {
                self.isBusy = false
                self.actionFeedback = rc == 0 ? "已卸载开机自启并停止服务" : "卸载失败 (\(rc))"
                self.refreshAll()
            }
        }
    }

    func clearEvents() {
        workQueue.async {
            _ = fmaSpawnRoot(self.rootHelperPath, ["clear-events"], nil, nil)
            DispatchQueue.main.async {
                self.events = []
            }
        }
    }

    func clearRawLogs() {
        workQueue.async {
            _ = fmaSpawnRoot(self.rootHelperPath, ["clear-raw"], nil, nil)
            DispatchQueue.main.async {
                self.rawLogs = []
            }
        }
    }
}
