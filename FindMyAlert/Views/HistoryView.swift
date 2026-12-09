import SwiftUI

struct HistoryView: View {
    @EnvironmentObject var controller: DaemonController
    @State private var selectedFilter: String = "all"
    @State private var selectedEvent: AlertEvent? = nil

    private var filteredEvents: [AlertEvent] {
        if selectedFilter == "all" {
            return controller.events
        }
        return controller.events.filter { $0.trackType == selectedFilter }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                Picker("筛选类型", selection: $selectedFilter) {
                    Text("全部").tag("all")
                    Text("查找设备").tag("findMyDevice")
                    Text("查找朋友").tag("findMyFriends")
                    Text("其他").tag("findMyGeneric")
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal)
                .padding(.vertical, 8)

                if filteredEvents.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.shield")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text("暂无查岗记录")
                            .font(.headline)
                            .foregroundColor(.secondary)
                        Text("当监控到远程「查找我的 iPhone」或「查找朋友」位置请求时，将记录在此处。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 36)
                    }
                    Spacer()
                } else {
                    List(filteredEvents) { event in
                        Button(action: { selectedEvent = event }) {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(event.trackDisplayName)
                                        .font(.caption.bold())
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(event.trackType == "findMyDevice" ? Color.orange.opacity(0.15) : Color.indigo.opacity(0.15))
                                        .foregroundColor(event.trackType == "findMyDevice" ? .orange : .indigo)
                                        .cornerRadius(6)

                                    Text(event.process)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(.secondary)

                                    Spacer()

                                    Text(event.formattedTime)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }

                                Text(event.deliveredTitle)
                                    .font(.subheadline.bold())
                                    .foregroundColor(.primary)

                                Text(event.deliveredBody)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)

                                HStack(spacing: 6) {
                                    Image(systemName: event.deliverySuccess ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                        .font(.caption2)
                                        .foregroundColor(event.deliverySuccess ? .green : .orange)
                                    Text(event.deliverySuccess ? "通知已发送" : "守护进程直发异常（App 在前台时接力补发）")
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listStyle(InsetGroupedListStyle())
                }
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("查岗记录")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    if !controller.events.isEmpty {
                        Button("清空") {
                            controller.clearEvents()
                        }
                        .foregroundColor(.red)
                    }
                }
            }
            .sheet(item: $selectedEvent) { ev in
                EventDetailSheet(event: ev)
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct EventDetailSheet: View {
    let event: AlertEvent
    @Environment(\.presentationMode) var presentationMode

    var body: some View {
        NavigationView {
            List {
                Section(header: Text("事件概要")) {
                    detailRow("检测类型", event.trackDisplayName)
                    detailRow("发生时间", event.formattedTime)
                    detailRow("触发进程", event.process)
                    detailRow("置信度", event.confidenceDisplayName)
                    detailRow("摘要", event.summary)
                }

                Section(header: Text("已推送的通知文案")) {
                    detailRow("标题", event.deliveredTitle)
                    if let sub = event.deliveredSubtitle, !sub.isEmpty {
                        detailRow("副标题", sub)
                    }
                    detailRow("正文", event.deliveredBody)
                    detailRow("投递状态", event.deliverySuccess ? "成功" : "失败 (\(event.deliveryError ?? ""))")
                }

                Section(header: Text("命中的系统日志特征")) {
                    ForEach(Array(event.matchedLines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("查岗详情")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") {
                        presentationMode.wrappedValue.dismiss()
                    }
                }
            }
        }
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .multilineTextAlignment(.trailing)
        }
    }
}
