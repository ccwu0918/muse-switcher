import SwiftUI
import UserNotifications

/// Shows this app's notifications as banners while it is open, so a finished batch is noticed.
final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationPresenter()
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }
}

@main
struct MuseSwitcherApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        PatrolService.registerBackgroundTask()
        UNUserNotificationCenter.current().delegate = NotificationPresenter.shared
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(store.pool)
                .environmentObject(store.batch)
                .environmentObject(store.patrol)
                .environmentObject(store.updates)
                .environmentObject(store.reach)
        }
        .onChange(of: scenePhase) { _, phase in
            store.appIsActive = (phase == .active)
            store.appInBackground = (phase == .background)
        }
    }
}
