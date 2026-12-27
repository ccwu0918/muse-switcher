import SwiftUI

@main
struct MuseSwitcherApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .environmentObject(store.pool)
                .environment(\.locale, Locale(identifier: "zh-Hant-TW"))
        }
        .onChange(of: scenePhase) { _, phase in
            store.appIsActive = (phase == .active)
        }
    }
}
