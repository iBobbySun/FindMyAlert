import Foundation
import SwiftUI
import UIKit

struct LiveLogView: View {
    @EnvironmentObject var controller: DaemonController
    @State private var newKeyword: String = ""
    @State private var processFilter: String = "all"
    @State private var showShareSheet = false

    private var captureActive: Bool {
        controller.snapshot?.captureActive == true
    }

    private var captureLines: Int {
        controller.snapshot?.captureLines ?? 0
    }

    private var captureRemainingText: String {
        let remaining = controller.config.captureUntil - Date().timeIntervalSince1970
        guard remaining > 0 else { return "" }
        return " · 剩余 \(Int(ceil(remaining / 60))) 分钟"
    }

    private var captureFileExists: Bool {
        FileManager.default.fileExists(atPath: FMAPaths.capturePath)
    }

    private var filteredLogs: [RawLogEntry] {
        if processFilter == "all" {
            return controller.rawLogs
        }
        return controller.rawLogs.filter { $0.process.lowercased() == processFilter.lowercased() }
    }

    var body: some View {
        NavigationView {
            List {
                Section(
                    header: Text("检测灵敏度与降噪"),
                    footer: Text(DetectionSensitivity(rawValue: controller.config.sensitivity)?.description ?? "")
                ) {
                    Picker("灵敏度", selection: $controller.config.sensitivity) {
                        ForEach(DetectionSensitivity.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(SegmentedPickerStyle())

                    Stepper(value: $controller.config.cooldownSeconds, in: 0...300, step: 10) {
                        HStack {
                            Text("同类型防抖冷却")
                            Spacer()
                            Text("\(Int(controller.config.cooldownSeconds)) 秒")
                                .foregroundColor(.secondary)
                        }
                    }

                    Toggle("本机打开「查找」App 时自动忽略 (12s)", isOn: $controller.config.ignoreSelfFindMy)
                    Toggle("包含 Debug 级系统日志（排障时开启，较耗电）", isOn: $controller.config.includeDebugLogs)
                }

                Section(
                    header: Text("自定义补充关键词"),
                    footer: Text("当日志中出现自定义关键词时立即视为命中，可用于适配不同系统的细微日志差异。")
                ) {
                    HStack {
                        TextField("输入日志关键词，如 locateDevice", text: $newKeyword)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                        Button("添加") {
                            let trimmed = newKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty, !controller.config.extraKeywords.contains(trimmed) else { return }
                            controller.config.extraKeywords.append(trimmed)
                            newKeyword = ""
                            controller.saveConfig()
                        }
                    }

                    ForEach(controller.config.extraKeywords, id: \.self) { kw in
                        Text(kw)
                            .font(.system(.subheadline, design: .monospaced))
                    }
                    .onDelete { idx in
                        controller.config.extraKeywords.remove(atOffsets: idx)
                        controller.saveConfig()
                    }
                }

                Section(
                    header: Text("实机日志捕获（校准规则）"),
                    footer: Text("捕获会记录所有订阅进程的日志行（包括被过滤掉的）和每行的处理结果，最多 10 分钟或 20000 行；开始新捕获会覆盖上一次的文件。导出后在 Mac 上用 Tools/ReplayCapture 回放。")
                ) {
                    if captureActive {
                        Text("捕获中：已记录 \(captureLines) 行\(captureRemainingText)")
                            .font(.caption)
                            .foregroundColor(.orange)
                        Button("停止捕获") {
                            controller.stopCapture()
                        }
                    } else {
                        Button("开始 10 分钟全量捕获") {
                            controller.startCapture()
                        }
                    }

                    if captureFileExists {
                        Button("分享捕获文件") {
                            showShareSheet = true
                        }
                    }
                }

                Section(header: HStack {
                    Text("实时相关日志 (最近 \(filteredLogs.count) 条)")
                    Spacer()
                    if !controller.rawLogs.isEmpty {
                        Button("清空") {
                            controller.clearRawLogs()
                        }
                        .font(.caption)
                        .foregroundColor(.red)
                    }
                }) {
                    Picker("进程过滤", selection: $processFilter) {
                        Text("全部").tag("all")
                        Text("apsd").tag("apsd")
                        Text("fmfd").tag("fmfd")
                        Text("findmydeviced").tag("findmydeviced")
                        Text("locationd").tag("locationd")
                    }
                    .pickerStyle(SegmentedPickerStyle())

                    if filteredLogs.isEmpty {
                        Text(controller.isRunning ? "暂无相关日志，待后台捕获 Find My 事件后自动展示…" : "守护进程未启动，请先在监控页启动监控。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(filteredLogs) { log in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(log.process)
                                        .font(.caption2.bold().monospaced())
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.indigo.opacity(0.15))
                                        .foregroundColor(.indigo)
                                        .cornerRadius(4)
                                    if !log.category.isEmpty {
                                        Text(log.category)
                                            .font(.caption2)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text(log.formattedTime)
                                        .font(.caption2.monospaced())
                                        .foregroundColor(.secondary)
                                }
                                Text(log.message)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("规则与实时日志")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: { controller.reloadLogsAndEvents() }) {
                        Image(systemName: "arrow.clockwise")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: [URL(fileURLWithPath: FMAPaths.capturePath)])
        }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
