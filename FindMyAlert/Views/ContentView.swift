import SwiftUI

struct ContentView: View {
    @EnvironmentObject var controller: DaemonController

    var body: some View {
        TabView {
            DashboardView()
                .tabItem {
                    Label("监控", systemImage: "shield.lefthalf.filled")
                }

            NotificationSettingsView()
                .tabItem {
                    Label("通知设置", systemImage: "bell.badge.fill")
                }

            HistoryView()
                .tabItem {
                    Label("查岗记录", systemImage: "clock.arrow.circlepath")
                }

            LiveLogView()
                .tabItem {
                    Label("实时日志", systemImage: "terminal.fill")
                }
        }
        .accentColor(.indigo)
    }
}
