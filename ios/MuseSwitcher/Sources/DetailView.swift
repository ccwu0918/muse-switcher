import SwiftUI

struct DetailView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var pool: WebViewPool
    @State private var showContinue = false

    var body: some View {
        Group {
            if let acc = store.activeAccount {
                WebViewContainer(webView: pool.webView(for: acc))
                    .id(acc.id)
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .top) {
                        VStack(spacing: 0) {
                            if pool.isLoading {
                                ProgressView(value: pool.progress)
                                    .progressViewStyle(.linear)
                            }
                            ConnectivityBanner()
                        }
                    }
                    .navigationTitle(acc.alias)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { toolbar(for: acc) }
                    .onAppear { pool.setActive(acc.id) }
            } else {
                ContentUnavailableView {
                    Label("尚未選擇帳號", systemImage: "person.crop.circle.badge.plus")
                } description: {
                    Text("在左側新增或選擇一個 Muse 帳號。每個帳號都有獨立的登入資料，切換時不需要重新登入。")
                }
            }
        }
        .sheet(isPresented: $showContinue) {
            ContinueSheet()
        }
        .overlay {
            if store.busy {
                ProgressView("處理中…")
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    @ToolbarContentBuilder
    private func toolbar(for acc: AccountRecord) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            Button { pool.goBackActive() } label: { Image(systemName: "chevron.backward") }
                .disabled(!pool.canGoBack)
                .accessibilityLabel(String(localized: "上一頁"))
            Button { pool.reloadActive() } label: { Image(systemName: "arrow.clockwise") }
                .accessibilityLabel(String(localized: "重新整理"))
            Button { pool.goHomeActive() } label: { Image(systemName: "house") }
                .accessibilityLabel(String(localized: "Muse 首頁"))
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            // One labeled menu instead of three bare icons, so each action says what it does.
            Menu {
                Menu {
                    ForEach(store.state.settings.quickPrompts) { p in
                        Button(p.label) { Task { await store.insertQuickPrompt(p) } }
                    }
                    if store.state.settings.quickPrompts.isEmpty {
                        Text("尚無快捷指令，可在設定中新增")
                    }
                } label: {
                    Label("快捷指令", systemImage: "text.bubble")
                }
                Button { showContinue = true } label: {
                    Label("跨帳號接續對話", systemImage: "arrow.triangle.branch")
                }
                .disabled(store.accounts.count < 2)
                Button { store.switchToBestQuota() } label: {
                    Label("切換到額度最多的帳號", systemImage: "bolt.fill")
                }
                .disabled(store.accounts.count < 2)
            } label: {
                Label("功能", systemImage: "ellipsis.circle")
                    .labelStyle(.titleAndIcon)
            }
        }
    }
}

struct ContinueSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("把目前帳號最近的對話內容整理成接續提示，填入另一個帳號的輸入欄位。確認內容後再按傳送。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Section("自動選擇") {
                    Button {
                        dismiss()
                        Task { await store.continueOnAnotherAccount(targetId: nil) }
                    } label: {
                        Label("接續到額度最多的帳號", systemImage: "bolt.fill")
                    }
                }
                Section("指定帳號") {
                    ForEach(store.sortedAccounts.filter { $0.id != store.state.activeAccountId }) { acc in
                        Button {
                            dismiss()
                            Task { await store.continueOnAnotherAccount(targetId: acc.id) }
                        } label: {
                            AccountRow(account: acc, isActive: false)
                        }
                        .buttonStyle(.plain)
                        .disabled(acc.authState == "logged_out")
                    }
                }
            }
            .navigationTitle("跨帳號接續對話")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
