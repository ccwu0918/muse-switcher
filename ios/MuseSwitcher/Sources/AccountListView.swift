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
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel(String(localized: "設定"))
                Button { showAdd = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel(String(localized: "新增帳號"))
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button { store.switchToBestQuota() } label: {
                    Label("切換到額度最多的帳號", systemImage: "bolt.fill")
                }
                .disabled(store.accounts.count < 2)
                Spacer()
                Button { Task { await patrol.runOnce(reason: .manual) } } label: {
                    if patrol.isPatrolling {
                        ProgressView()
                    } else {
                        Label("立即巡檢所有帳號", systemImage: "checklist")
                    }
                }
                .disabled(store.accounts.isEmpty || patrol.isPatrolling)
                Button { showBatch = true } label: {
                    Label("多帳號批次產線", systemImage: batch.isRunning ? "gearshape.2.fill" : "gearshape.2")
                }
                .disabled(store.accounts.isEmpty)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if patrol.isPatrolling || batch.isRunning {
                VStack(spacing: 2) {
                    if patrol.isPatrolling { Text(patrol.progressText) }
                    if batch.isRunning { Text("批次產線：\(batch.statusLine)") }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(.bar)
            }
        }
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
                if let plan = account.quota?.planName, !plan.isEmpty {
                    Text(plan).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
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
