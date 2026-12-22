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
                controller.deliverPendingFallbackIfNeeded()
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
            // Take the signatures before reading: if the daemon appends between the read and the
            // stat, recording the newer signature would make the next poll skip those lines.
            let eventsSig = Self.fileSignature(FMAPaths.eventsPath)
            let rawSig = Self.fileSignature(FMAPaths.rawLogsPath)
            let loadedEvents = AlertEvent.loadAll()
            let loadedRaw = RawLogEntry.loadRecent()
            self.eventsSignature = eventsSig
            self.rawSignature = rawSig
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
                self.snapshot = running ? snapshot : nil
                if let events = loadedEvents { self.events = events }
                if let raw = loadedRaw { self.rawLogs = raw }
                self.deliverPendingFallbackIfNeeded()
            }
        }
    }

    /// Relays recently failed daemon deliveries as local notifications. Called from the Darwin
    /// observer, from polling and from app launch/foreground refresh: Darwin notifications are
    /// not queued for a suspended or exited App, so foregrounding must also trigger the relay.
    private func deliverPendingFallbackIfNeeded() {
        guard !events.isEmpty else { return }
        NotificationManager.shared.deliverFallbacksIfNeeded(forEvents: events, config: config)
    }

    private static func readStatusSnapshot() -> DaemonSnapshot? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: FMAPaths.daemonStatusPath)) else {
            return nil
        }
        return try? JSONDecoder().decode(DaemonSnapshot.self, from: data)
    }

    private static func isDaemonRunning(snapshot: DaemonSnapshot?) -> Bool {
        guard let pid = snapshot?.pid, pid > 1 else { return false }
        let processID = pid_t(pid)
        guard kill(processID, 0) == 0 || errno == EPERM else { return false }
        // The PID may have been reused by an unrelated process after a crash or reboot; only
        // count it as the daemon when the executable name matches. KERN_PROCARGS2 requires root or
        // matching UID and often returns EPERM from the mobile App against the root daemon, so
        // fall back to KERN_PROC_PID (kp_proc.p_comm, truncated to MAXCOMLEN = 16 bytes) which is
        // readable across UIDs.
        if let name = processExecutableName(pid: processID) {
            return name == "FindMyAlertDaemon"
        }
        if let comm = processCommName(pid: processID) {
            return comm == "FindMyAlertDaemon" || comm == "FindMyAlertDaemo"
        }
        return true
    }

    /// Reads kp_proc.p_comm for a PID via KERN_PROC_PID (readable by non-root processes).
    private static func processCommName(pid: pid_t) -> String? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        let rc = sysctl(&mib, 4, &info, &size, nil, 0)
        guard rc == 0, size >= MemoryLayout<kinfo_proc>.size else { return nil }
        let commSize = MemoryLayout.size(ofValue: info.kp_proc.p_comm)
        return withUnsafePointer(to: info.kp_proc.p_comm) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: commSize) { cStr in
                let name = String(cString: cStr)
                return name.isEmpty ? nil : name
            }
        }
    }

    /// Last path component of the executable for a PID via KERN_PROCARGS2, matching the check
    /// RootHelper performs. Returns nil when the process info cannot be read.
    private static func processExecutableName(pid: pid_t) -> String? {
        var maxArgSize: Int32 = 4096
        var mibArgMax: [Int32] = [CTL_KERN, KERN_ARGMAX]
        var size = MemoryLayout<Int32>.size
        if sysctl(&mibArgMax, 2, &maxArgSize, &size, nil, 0) != 0 ||
            maxArgSize <= Int32(MemoryLayout<Int32>.size) {
            maxArgSize = 4096
        }

        let capacity = Int(maxArgSize)
        var buffer = [UInt8](repeating: 0, count: capacity)
        var argLen = capacity
        var mibArgs: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        let rc = buffer.withUnsafeMutableBytes { raw -> Int32 in
            sysctl(&mibArgs, 3, raw.baseAddress, &argLen, nil, 0)
        }
        guard rc == 0, argLen > MemoryLayout<Int32>.size else { return nil }
        // Layout: int argc, executable path (NUL-terminated), then padding and argv/env strings.
        var end = MemoryLayout<Int32>.size
        while end < argLen && buffer[end] != 0 { end += 1 }
        let start = MemoryLayout<Int32>.size
        guard end > start, let path = String(bytes: buffer[start..<end], encoding: .utf8) else { return nil }
        return URL(fileURLWithPath: path).lastPathComponent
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
            let rc = fmaSpawnRoot(self.rootHelperPath, ["roothide-status", self.daemonBinaryPath], &outStr, nil)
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
