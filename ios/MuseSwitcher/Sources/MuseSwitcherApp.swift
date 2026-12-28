import SwiftUI

@main
struct MuseSwitcherApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        PatrolService.registerBackgroundTask()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(store.pool)
                .environmentObject(store.batch)
                .environmentObject(store.patrol)
                .environment(\.locale, Locale(identifier: "zh-Hant-TW"))
        }
        .onChange(of: scenePhase) { _, phase in
            store.appIsActive = (phase == .active)
        }
    }
}
