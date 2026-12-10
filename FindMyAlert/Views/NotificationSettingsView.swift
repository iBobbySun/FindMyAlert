import SwiftUI

struct NotificationSettingsView: View {
    @EnvironmentObject var controller: DaemonController
    @EnvironmentObject var notificationManager: NotificationManager
    @State private var savedToast = false

    private let placeholders = [
        ("{type}", "定位类型"),
        ("{time}", "时间"),
        ("{date}", "日期时间"),
        ("{process}", "进程名"),
        ("{detail}", "日志摘要")
    ]

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("实时通知横幅预览")) {
                    bannerPreview
                        .listRowInsets(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
                }

                Section(
                    header: Text("接收哪些查岗类型"),
                    footer: Text("关闭的类型仍会在「实时日志」里显示相关日志，只是不再推送通知；开关修改后立即生效。")
                ) {
                    Toggle("接收「查找设备」通知", isOn: $controller.config.notifyDevice)
                    Toggle("接收「查找联系人」通知", isOn: $controller.config.notifyFriends)
                    if !controller.config.notifyDevice && !controller.config.notifyFriends {
                        Label("两种类型都已关闭，将不会收到任何查岗通知", systemImage: "bell.slash.fill")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }

                Section(header: Text("快捷伪装 / 预设模板")) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(AlertConfig.presets) { preset in
                                Button(action: {
                                    controller.config.notificationTitle = preset.title
                                    controller.config.notificationSubtitle = preset.subtitle
                                    controller.config.notificationBody = preset.body
                                    controller.config.useSeparateTemplates = false
                                    controller.saveConfig()
                                    showSavedToast()
                                }) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 4) {
                                            Text(preset.name)
                                                .font(.caption.bold())
                                            Text(preset.badge)
                                                .font(.system(size: 10, weight: .semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 2)
                                                .background(Color.indigo.opacity(0.15))
                                                .foregroundColor(.indigo)
                                                .cornerRadius(4)
                                        }
                                        Text(preset.title)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    .padding(10)
                                    .background(Color(.tertiarySystemGroupedBackground))
                                    .cornerRadius(10)
                                }
                                .buttonStyle(PlainButtonStyle())
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(
                    header: Text("自定义通知内容"),
                    footer: Text("支持输入任意固定伪装文案（不带占位符即原样发送），或点击下方变量标签插入动态信息。")
                ) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("通知标题")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("例如：查岗提醒 / 顺丰速运", text: $controller.config.notificationTitle)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("副标题（可选）")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextField("留空则不显示副标题", text: $controller.config.notificationSubtitle)
                            .textFieldStyle(RoundedBorderTextFieldStyle())
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("通知正文")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        TextEditor(text: $controller.config.notificationBody)
                            .frame(minHeight: 72)
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("点击插入变量到正文末尾：")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(placeholders, id: \.0) { token, label in
                                    Button(action: {
                                        controller.config.notificationBody += token
                                    }) {
                                        Text("\(token) \(label)")
                                            .font(.caption2.bold())
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 5)
                                            .background(Color.indigo.opacity(0.12))
                                            .foregroundColor(.indigo)
                                            .cornerRadius(6)
                                    }
                                    .buttonStyle(PlainButtonStyle())
                                }
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section(
                    header: Text("按查岗类型分别指定文案"),
                    footer: Text("iOS 15 起「查找朋友」已并入「查找」App，不再有独立 App；这里按「设备」和「联系人」两种定位来源区分。")
                ) {
                    Toggle("区分「设备」与「联系人」文案", isOn: $controller.config.useSeparateTemplates)
                    if controller.config.useSeparateTemplates {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("设备定位 — 标题 / 正文")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("设备定位标题", text: $controller.config.deviceTitle)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                            TextField("设备定位正文", text: $controller.config.deviceBody)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("联系人定位 — 标题 / 正文")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField("联系人定位标题", text: $controller.config.friendsTitle)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                            TextField("联系人定位正文", text: $controller.config.friendsBody)
                                .textFieldStyle(RoundedBorderTextFieldStyle())
                        }
                    }
                }

                Section(header: Text("提醒方式")) {
                    Toggle("通知提示音", isOn: $controller.config.soundEnabled)
                    Toggle("时效性通知 (Time Sensitive)", isOn: $controller.config.timeSensitive)
                    Toggle("追加锁屏系统弹窗 (CFUserNotification)", isOn: $controller.config.systemAlertFallback)
                }

                Section {
                    Button(action: {
                        controller.saveConfig()
                        showSavedToast()
                    }) {
                        HStack {
                            Spacer()
                            Label(savedToast ? "已保存并同步到守护进程" : "保存通知设置", systemImage: savedToast ? "checkmark.circle.fill" : "square.and.arrow.down.fill")
                                .font(.headline)
                            Spacer()
                        }
                    }
                    .foregroundColor(savedToast ? .green : .indigo)

                    Button(action: {
                        controller.saveConfig()
                        notificationManager.sendLocalTestNotification(config: controller.config)
                    }) {
                        HStack {
                            Spacer()
                            Label("发送 App 测试通知", systemImage: "bell.badge.fill")
                            Spacer()
                        }
                    }

                    Button(action: {
                        controller.sendDaemonTestNotification()
                    }) {
                        HStack {
                            Spacer()
                            Label("由后台守护进程发送测试通知", systemImage: "paperplane.fill")
                            Spacer()
                        }
                    }
                    .disabled(controller.isBusy)
                }

                if !controller.actionFeedback.isEmpty || !notificationManager.lastTestStatusMessage.isEmpty {
                    Section(header: Text("执行结果")) {
                        if !notificationManager.lastTestStatusMessage.isEmpty {
                            Text(notificationManager.lastTestStatusMessage)
                                .font(.caption)
                        }
                        if !controller.actionFeedback.isEmpty {
                            Text(controller.actionFeedback)
                                .font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("通知内容定制")
        }
        .navigationViewStyle(.stack)
    }

    private var bannerPreview: some View {
        let rendered = controller.config.renderPreview(
            trackType: "findMyFriends",
            process: "fmfd",
            detail: "refreshLocation"
        )
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.indigo)
                    .frame(width: 20, height: 20)
                    .overlay(
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 11))
                            .foregroundColor(.white)
                    )
                Text("find my")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                Spacer()
                Text("现在")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if !rendered.title.isEmpty {
                Text(rendered.title)
                    .font(.subheadline.bold())
            }

            if !rendered.subtitle.isEmpty {
                Text(rendered.subtitle)
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
            }

            if !rendered.body.isEmpty {
                Text(rendered.body)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if rendered.title.isEmpty && rendered.subtitle.isEmpty {
                Text("（未设置通知内容）")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(Color(.tertiarySystemGroupedBackground))
        .cornerRadius(14)
    }

    private func showSavedToast() {
        savedToast = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            savedToast = false
        }
    }
}
