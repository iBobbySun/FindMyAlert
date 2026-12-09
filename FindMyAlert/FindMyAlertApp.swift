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
                    if newPhase == .active {
                        notificationManager.refreshAuthorizationStatus()
                        controller.refreshAll()
                    }
                }
        }
    }
}
