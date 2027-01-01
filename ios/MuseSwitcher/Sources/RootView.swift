import SwiftUI
import WebKit

struct RootView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var pool: WebViewPool
    @ObservedObject private var downloads = DownloadCenter.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var showAdd = false
    @State private var showSettings = false
    @State private var editing: AccountRecord?

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            AccountListView(showAdd: $showAdd, showSettings: $showSettings, editing: $editing)
                .navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 360)
        } detail: {
            DetailView()
        }
        .sheet(isPresented: $showAdd) {
            AccountEditorView(account: nil)
        }
        .sheet(item: $editing) { acc in
            AccountEditorView(account: acc)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        .sheet(item: $pool.popup) { item in
            PopupSheet(webView: item.webView)
        }
        .sheet(item: $downloads.shareFile) { file in
            ShareSheet(url: file.url)
        }
        .onChange(of: colorScheme) { _, _ in
            if store.state.settings.darkMode == "system" { pool.applyDarkModeToAll() }
        }
        .toastOverlay(store)
    }
}

/// The toast at the bottom of the screen. Sheets (Settings, account editor) cover RootView on
/// iPhone, so each sheet that triggers messages applies this too; otherwise its messages are
/// drawn underneath the sheet and the user sees nothing.
struct ToastOverlay: ViewModifier {
    @ObservedObject var store: AppStore

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let msg = store.toast {
                    Text(msg)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.horizontal, 16)
                        .padding(.bottom, 24)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .onTapGesture { store.toast = nil }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: store.toast)
    }
}

extension View {
    func toastOverlay(_ store: AppStore) -> some View { modifier(ToastOverlay(store: store)) }
}

struct PopupSheet: View {
    let webView: WKWebView
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WebViewContainer(webView: webView)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(webView.url?.host ?? String(localized: "登入"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("關閉") { dismiss() }
                    }
                }
        }
    }
}
