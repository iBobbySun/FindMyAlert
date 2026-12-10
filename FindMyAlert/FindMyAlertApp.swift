import SwiftUI

@main
struct FindMyAlertApp: App {
    @StateObject private var controller = DaemonController.shared
    @StateObject private var notificationManager = NotificationManager.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .environmentObject(notificationManager)
                .onAppear {
                    notificationManager.refreshAuthorizationStatus { status in
                        if status == .notDetermined {
                            notificationManager.requestAuthorization()
                        }
                    }
                    controller.refreshAll()
                }
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .active:
                        notificationManager.refreshAuthorizationStatus()
                        controller.resumePolling()
                        controller.refreshAll()
                    case .background:
                        controller.pausePolling()
                    default:
                        break
                    }
                }
        }
    }
}
