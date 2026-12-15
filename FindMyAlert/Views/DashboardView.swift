import SwiftUI
import UserNotifications

struct DashboardView: View {
    @EnvironmentObject var controller: DaemonController
    @EnvironmentObject var notificationManager: NotificationManager

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 16) {
                    permissionBannerIfNeeded
                    heroStatusCard
                    metricsGrid
                    roothideAutoStartCard
                    quickTestCard

                    if !controller.actionFeedback.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill")
                                .foregroundColor(.indigo)
                            Text(controller.actionFeedback)
                                .font(.footnote)
                                .foregroundColor(.primary)
                            Spacer()
                        }
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground))
                        .cornerRadius(12)
                    }

                    if let lastErr = controller.snapshot?.lastError, !lastErr.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("守护进程提示")
                                    .font(.caption.bold())
                                    .foregroundColor(.orange)
                                Text(lastErr)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background(Color(.secondarySystemGroupedBackground))
                        .cornerRadius(12)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("find my")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { controller.refreshAll() }) {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder
    private var permissionBannerIfNeeded: some View {
        if notificationManager.authorizationStatus == .denied {
            HStack(spacing: 12) {
                Image(systemName: "bell.slash.fill")
                    .font(.title2)
                    .foregroundColor(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("系统通知权限未开启")
                        .font(.subheadline.bold())
                    Text("请前往系统设置允许「find my」发送通知")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("去设置") {
                    notificationManager.openSystemNotificationSettings()
                }
                .font(.caption.bold())
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.red)
                .foregroundColor(.white)
                .cornerRadius(8)
            }
            .padding()
            .background(Color.red.opacity(0.1))
            .cornerRadius(14)
        } else if notificationManager.authorizationStatus == .notDetermined {
            HStack(spacing: 12) {
                Image(systemName: "bell.badge.fill")
                    .font(.title2)
                    .foregroundColor(.indigo)
                VStack(alignment: .leading, spacing: 2) {
                    Text("需要通知权限")
                        .font(.subheadline.bold())
                    Text("授权后即可在后台实时接收查岗报警通知")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("授权") {
                    notificationManager.requestAuthorization()
                }
                .font(.caption.bold())
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.indigo)
                .foregroundColor(.white)
                .cornerRadius(8)
            }
            .padding()
            .background(Color.indigo.opacity(0.1))
            .cornerRadius(14)
        }
    }

    private var heroStatusCard: some View {
        VStack(spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(controller.isRunning ? Color.green : Color.gray)
                            .frame(width: 10, height: 10)
                        Text(controller.isRunning ? "实时监控运行中" : "监控未启动")
                            .font(.headline)
                    }
                    Text(statusSubtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: controller.isRunning ? "antenna.radiowaves.left.and.right" : "moon.zzz.fill")
                    .font(.system(size: 32))
                    .foregroundColor(controller.isRunning ? .green : .secondary)
            }

            HStack(spacing: 12) {
                Button(action: {
                    if controller.isRunning {
                        controller.stopDaemon()
                    } else {
                        controller.startDaemon()
                    }
                }) {
                    HStack {
                        if controller.isBusy {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        } else {
                            Image(systemName: controller.isRunning ? "stop.fill" : "play.fill")
                        }
                        Text(controller.isRunning ? "停止监控" : "启动后台监控")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(controller.isRunning ? Color.red : Color.indigo)
                    .foregroundColor(.white)
                    .cornerRadius(12)
                }
                .disabled(controller.isBusy)

                if controller.isRunning {
                    Button(action: { controller.restartDaemon() }) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.headline)
                            .frame(width: 46, height: 46)
                            .background(Color(.tertiarySystemGroupedBackground))
                            .foregroundColor(.primary)
                            .cornerRadius(12)
                    }
                    .disabled(controller.isBusy)
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }

    private var statusSubtitle: String {
        if !controller.isRunning {
            return "点击下方按钮启动独立 Root 守护进程监听 Find My 日志"
        }
        let streamState = controller.snapshot?.streamState
        let streamText: String
        if streamState == "receiving" {
            streamText = "日志流正常"
        } else if streamState == "error" {
            streamText = "日志流异常"
        } else if streamState == "connecting" {
            streamText = "日志流连接中"
        } else {
            // Snapshots from older daemons only carry the boolean.
            streamText = (controller.snapshot?.streamActive == true) ? "日志流正常" : "日志流连接中"
        }
        var extra = ""
        if let dropped = controller.snapshot?.droppedEvents, dropped > 0 {
            extra = " · 丢事件 \(dropped)"
        }
        return "PID \(controller.daemonPid) · \(streamText)\(extra)"
    }

    private var metricsGrid: some View {
        HStack(spacing: 12) {
            metricBox(
                title: "已分析日志",
                value: "\(controller.snapshot?.eventsProcessed ?? 0)",
                icon: "doc.text.magnifyingglass",
                color: .blue
            )
            metricBox(
                title: "触发查岗报警",
                value: "\(controller.events.count)",
                icon: "exclamationmark.shield.fill",
                color: .orange
            )
            metricBox(
                title: "检测灵敏度",
                value: DetectionSensitivity(rawValue: controller.config.sensitivity)?.title ?? "标准",
                icon: "slider.horizontal.3",
                color: .purple
            )
        }
    }

    private func metricBox(title: String, value: String, icon: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: icon)
                .foregroundColor(color)
                .font(.subheadline)
            Text(value)
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private var roothideAutoStartCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Dopamine roothide 开机自启", systemImage: "bolt.shield.fill")
                    .font(.subheadline.bold())
                Spacer()
                Text(controller.roothideStatus.detected ? (controller.roothideStatus.isStale ? "需更新" : (controller.roothideStatus.installed ? "已安装" : "未安装")) : "未检测到 jbroot")
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(controller.roothideStatus.isStale ? Color.orange.opacity(0.15) : (controller.roothideStatus.installed ? Color.green.opacity(0.15) : Color.secondary.opacity(0.15)))
                    .foregroundColor(controller.roothideStatus.isStale ? .orange : (controller.roothideStatus.installed ? .green : .secondary))
                    .cornerRadius(6)
            }

            Text("在越狱状态下可将监控守护进程注册到 roothide LaunchDaemons，实现重启越狱或注销后自动后台运行，无需打开 App。注意：在 TrollStore 中卸载 App 前，请先卸载开机自启。")
                .font(.caption)
                .foregroundColor(.secondary)

            if controller.roothideStatus.isStale {
                Text(controller.roothideStatus.installed
                     ? "检测到开机自启配置已失效，或守护进程不是当前版本，请点击下方更新。"
                     : "检测到开机自启路径已失效，请点击下方卸载并重新安装。")
                    .font(.caption)
                    .foregroundColor(.orange)
            }

            if controller.roothideStatus.detected {
                HStack(spacing: 10) {
                    if controller.roothideStatus.installed && controller.roothideStatus.isStale {
                        Button(action: { controller.installRoothideLaunchDaemon() }) {
                            Text("更新开机自启")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.indigo)
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                        .disabled(controller.isBusy)
                        Button(action: { controller.uninstallRoothideLaunchDaemon() }) {
                            Text("卸载")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .background(Color.orange)
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                        .disabled(controller.isBusy)
                    } else {
                        Button(action: {
                            if controller.roothideStatus.installed {
                                controller.uninstallRoothideLaunchDaemon()
                            } else {
                                controller.installRoothideLaunchDaemon()
                            }
                        }) {
                            Text(controller.roothideStatus.installed ? "卸载开机自启" : "安装 LaunchDaemon 自启")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(controller.roothideStatus.installed ? Color.orange : Color.indigo)
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                        .disabled(controller.isBusy)
                    }
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }

    private var quickTestCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("通知通道验证")
                .font(.subheadline.bold())
            Text("当前预览：\(controller.config.renderPreview().title) — \(controller.config.renderPreview().body)")
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)

            HStack(spacing: 10) {
                Button(action: {
                    notificationManager.sendLocalTestNotification(config: controller.config)
                }) {
                    Label("App 本地测试", systemImage: "bell.fill")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color(.tertiarySystemGroupedBackground))
                        .foregroundColor(.primary)
                        .cornerRadius(10)
                }

                Button(action: {
                    controller.sendDaemonTestNotification()
                }) {
                    Label("守护进程测试", systemImage: "paperplane.fill")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(Color.indigo.opacity(0.15))
                        .foregroundColor(.indigo)
                        .cornerRadius(10)
                }
                .disabled(controller.isBusy)
            }

            if !notificationManager.lastTestStatusMessage.isEmpty {
                Text(notificationManager.lastTestStatusMessage)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(.secondarySystemGroupedBackground))
        .cornerRadius(16)
    }
}
