import SwiftUI

struct AccountListView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var batch: BatchRunner
    @EnvironmentObject var patrol: PatrolService
    @State private var showBatch = false
    @Binding var showAdd: Bool
    @Binding var showSettings: Bool
    @Binding var editing: AccountRecord?
    @State private var search = ""
    @State private var confirmDelete: AccountRecord?
    @State private var confirmSignOut: AccountRecord?
    @State private var showHelp = false
    // Bumped when the guide gains new sections, so it opens once after the update.
    @AppStorage("seenListHelp.v20") private var seenListHelp = false

    private var filtered: [AccountRecord] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return store.sortedAccounts }
        return store.sortedAccounts.filter { a in
            a.alias.lowercased().contains(q)
                || (a.email ?? "").lowercased().contains(q)
                || a.tags.contains { $0.lowercased().contains(q) }
                || a.note.lowercased().contains(q)
        }
    }

    /// Labeled buttons, spread across the width so each has a large, separate tap area.
    private var bottomBar: some View {
        VStack(spacing: 0) {
            ConnectivityBanner()
            if patrol.isPatrolling || batch.isRunning {
                VStack(spacing: 2) {
                    if patrol.isPatrolling { Text(patrol.progressText) }
                    if batch.isRunning { Text("批次任務：\(batch.statusLine)") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            Divider()
            HStack(spacing: 0) {
                BarButton(title: "最多額度", systemImage: "bolt.fill") { store.switchToBestQuota() }
                    .disabled(store.accounts.count < 2)
                Divider().frame(height: 32)
                if patrol.isPatrolling {
                    BarButton(title: "停止巡檢", systemImage: "stop.circle.fill", tint: .red) { patrol.cancel() }
                } else {
                    BarButton(title: "巡檢", systemImage: "checklist") {
                        Task { await patrol.runOnce(reason: .manual) }
                    }
                    .disabled(store.accounts.isEmpty)
                }
                Divider().frame(height: 32)
                Group {
                    if batch.isRunning {
                        BarButton(title: "批次執行中", systemImage: "gearshape.2.fill") { showBatch = true }
                    } else {
                        BarButton(title: "批次任務", systemImage: "gearshape.2") { showBatch = true }
                    }
                }
                .disabled(store.accounts.isEmpty)
            }
            .padding(.top, 4)
        }
        .background(.bar)
    }

    var body: some View {
        List(selection: Binding(get: { store.state.activeAccountId }, set: { store.setActive($0) })) {
            if store.accounts.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("尚無 Muse 帳號").font(.headline)
                        Text("點選右上角「＋」新增帳號，或到「設定」匯入電腦版的加密備份。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            }
            ForEach(filtered) { acc in
                AccountRow(account: acc, isActive: acc.id == store.state.activeAccountId)
                    .tag(Optional(acc.id))
                    .contextMenu { menu(for: acc) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) { confirmDelete = acc } label: { Label("刪除", systemImage: "trash") }
                        Button { editing = acc } label: { Label("編輯", systemImage: "pencil") }.tint(.blue)
                    }
                    .swipeActions(edge: .leading) {
                        Button { store.togglePin(acc.id) } label: {
                            Label(acc.pinned ? String(localized: "取消置頂") : String(localized: "置頂"), systemImage: acc.pinned ? "pin.slash" : "pin")
                        }.tint(.orange)
                    }
            }
            // Long-press a row and drag to reorder (off while filtering: the list is partial).
            .onMove(perform: search.trimmingCharacters(in: .whitespaces).isEmpty ? { store.moveAccounts(from: $0, to: $1) } : nil)
        }
        .searchable(text: $search, prompt: String(localized: "篩選帳號／電子郵件／標籤"))
        .navigationTitle("Muse 帳號")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { showHelp = true } label: { Image(systemName: "questionmark.circle") }
                    .accessibilityLabel(String(localized: "使用說明"))
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel(String(localized: "設定"))
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(String(localized: "新增帳號"))
            }
        }
        .safeAreaInset(edge: .bottom) { bottomBar }
        .sheet(isPresented: $showHelp) { ListHelpSheet() }
        .onAppear { if !seenListHelp { seenListHelp = true; showHelp = true } }
        .sheet(isPresented: $showBatch) {
            BatchView()
        }
        .confirmationDialog("確定刪除這個帳號？", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            titleVisibility: .visible, presenting: confirmDelete) { acc in
            Button("刪除「\(acc.alias)」及其登入資料", role: .destructive) {
                Task { await store.deleteAccount(acc.id) }
            }
        } message: { _ in
            Text("這台裝置上這個帳號的 Cookie 與網站資料會一併刪除，Meta 帳號本身不受影響。")
        }
        .confirmationDialog("清除這個帳號的登入資料？", isPresented: Binding(get: { confirmSignOut != nil }, set: { if !$0 { confirmSignOut = nil } }),
                            titleVisibility: .visible, presenting: confirmSignOut) { acc in
            Button("清除「\(acc.alias)」的登入資料", role: .destructive) {
                Task { await store.signOut(acc.id) }
            }
        } message: { _ in
            Text("只會清除這台裝置上的 Cookie 與網站資料，需要重新登入。")
        }
    }

    @ViewBuilder
    private func menu(for acc: AccountRecord) -> some View {
        Button { editing = acc } label: { Label("編輯", systemImage: "pencil") }
        Button { store.togglePin(acc.id) } label: {
            Label(acc.pinned ? String(localized: "取消置頂") : String(localized: "置頂"), systemImage: acc.pinned ? "pin.slash" : "pin")
        }
        Button { confirmSignOut = acc } label: { Label("清除登入資料", systemImage: "rectangle.portrait.and.arrow.right") }
        Button(role: .destructive) { confirmDelete = acc } label: { Label("刪除帳號", systemImage: "trash") }
    }
}

struct AccountRow: View {
    let account: AccountRecord
    let isActive: Bool

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color(hex: account.avatarColor))
                Text(String(account.alias.prefix(1)).uppercased())
                    .font(.headline)
                    .foregroundStyle(.white)
            }
            .frame(width: 36, height: 36)
            .overlay(alignment: .bottomTrailing) { statusDot }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if account.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.orange) }
                    Text(account.alias).font(.body.weight(.semibold)).lineLimit(1)
                }
                if let email = account.email, !email.isEmpty, email != account.alias {
                    Text(email).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 6) {
                    quotaLabel
                    ForEach(account.tags.prefix(2), id: \.self) { tag in
                        Text(tag)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var statusDot: some View {
        let color: Color = {
            switch (account.authState, account.botState) {
            case ("logged_out", _): return .gray
            case (_, "needs_auth"): return .orange
            case (_, "working"): return .blue
            case ("authenticated", _): return .green
            default: return .clear
            }
        }()
        Circle().fill(color).frame(width: 10, height: 10)
            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
    }

    @ViewBuilder
    private var quotaLabel: some View {
        if account.authState == "logged_out" {
            Text("未登入").font(.caption2).foregroundStyle(.secondary)
        } else if account.botState == "needs_auth" {
            Text("待核准").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
        } else if account.botState == "working" {
            Text("回覆中…").font(.caption2).foregroundStyle(.blue)
        } else if let rem = account.remainingPercent {
            HStack(spacing: 4) {
                Text("剩餘 \(rem)%")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(rem <= 10 ? .red : (rem <= 30 ? .orange : .green))
                if let plan = account.quota?.displayPlan {
                    Text(plan).font(.caption2).foregroundStyle(.secondary).lineLimit(1).layoutPriority(-1)
                }
                if let reset = account.quota?.displayReset {
                    Text(reset).font(.caption2.weight(.semibold)).foregroundStyle(Color.accentColor).lineLimit(1)
                }
            }
        } else {
            Text("額度未知").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        if s.count != 6 { v = 0x0064E0 }
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Icon with a short caption underneath; fills its share of the bar.
struct BarButton: View {
    let title: LocalizedStringKey
    let systemImage: String
    var tint: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage).font(.title3)
                Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.8)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(tint)
        .foregroundStyle(tint ?? Color.accentColor)
    }
}

/// What each button does. Opens once on first launch; the ? button shows it again.
struct ListHelpSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("帳號清單下方") {
                    HelpRow(icon: "bolt.fill", title: "最多額度", text: "切換到目前剩餘額度最多的帳號。")
                    HelpRow(icon: "checklist", title: "巡檢", text: "依序開啟每個帳號，確認是否仍登入並更新額度。巡檢中會變成「停止巡檢」，再按一次即可停止。")
                    HelpRow(icon: "gearshape.2", title: "批次任務", text: "把提示詞排入佇列，自動交給多個帳號執行；也能讓每個帳號各做一次同一件事。")
                }
                Section("批次任務頁面") {
                    HelpRow(icon: "plus.circle", title: "加入佇列", text: "在「新增工作」貼上提示詞，選擇加入方式後按「加入佇列」。沒有輸入內容時會提示你先填寫。")
                    HelpRow(icon: "play.circle", title: "開始執行", text: "依「分派規則」把佇列中的工作交給帳號執行；佇列沒有待執行的工作時會提示你先加入。")
                    HelpRow(icon: "doc.text.magnifyingglass", title: "工作內容", text: "點一筆工作可查看狀態與回覆，並可「複製提示詞」「複製回覆」，修改提示詞後重新排入。")
                    HelpRow(icon: "hand.draw", title: "左滑刪除", text: "在佇列中把工作往左滑出「刪除」，再多滑一點就直接刪除。")
                    HelpRow(icon: "square.and.arrow.up", title: "匯出結果", text: "存成 Markdown 檔並同時複製文字，可直接貼到 LINE 等 App。")
                }
                Section("設定") {
                    HelpRow(icon: "network", title: "連線檢查", text: "開始任務、巡檢前與 App 啟動時，會先檢查能否連到 Muse。連不上時（例如所在地區未開放 Muse）會顯示紅色提示並暫停所有帳號的任務、巡檢與額度查詢，按「重新檢查」恢復。")
                    HelpRow(icon: "arrow.down.circle", title: "檢查更新", text: "有新版本時會顯示「下載 build N」；按下會用 Safari 下載，並同時複製下載連結。")
                    HelpRow(icon: "calendar", title: "額度重置日期", text: "帳號清單在額度後方顯示 Muse 的重置日期，例如 2027/01/07 重置。")
                }
                Section("帳號頁面上方") {
                    HelpRow(icon: "chevron.backward", title: "上一頁", text: "回到 Muse 網頁的上一頁。")
                    HelpRow(icon: "arrow.clockwise", title: "重新整理", text: "重新載入目前的 Muse 網頁。")
                    HelpRow(icon: "house", title: "Muse 首頁", text: "回到 Muse 首頁。")
                    HelpRow(icon: "ellipsis.circle", title: "功能", text: "快捷指令、跨帳號接續對話、切換到額度最多的帳號。")
                }
                Section {
                    Text("之後可以按右上角的 ? 再看一次這份說明。").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("使用說明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("知道了") { dismiss() } } }
        }
    }
}

private struct HelpRow: View {
    let icon: String
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).foregroundStyle(Color.accentColor).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
