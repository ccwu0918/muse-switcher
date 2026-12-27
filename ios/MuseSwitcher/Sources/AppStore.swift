import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// App state, persistence and user actions.
@MainActor
final class AppStore: ObservableObject {
    @Published private(set) var state = PersistedState()
    @Published var toast: String?
    @Published var busy = false

    let pool = WebViewPool()
    var appIsActive = true {
        didSet {
            if appIsActive && !oldValue, let id = state.activeAccountId {
                pool.probeQuota(accountId: id, force: true)
            }
        }
    }

    private let fileURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("muse_switcher_ios_v1.json")
    }()

    private static let webDavPasswordKey = "webdav-password"

    init() {
        load()
        pool.store = self
        pool.setActive(state.activeAccountId)
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) else { return }
        state = decoded
        if let active = state.activeAccountId, !state.accounts.contains(where: { $0.id == active }) {
            state.activeAccountId = state.accounts.first?.id
        }
        // Bot state is runtime-only.
        for i in state.accounts.indices { state.accounts[i].botState = "idle" }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtection])
    }

    func show(_ message: String) {
        toast = message
        let current = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if self.toast == current { self.toast = nil }
        }
    }

    // MARK: - Accounts

    var accounts: [AccountRecord] { state.accounts }

    var sortedAccounts: [AccountRecord] {
        state.accounts.sorted { a, b in
            if a.pinned != b.pinned { return a.pinned }
            return a.createdAtMs < b.createdAtMs
        }
    }

    var activeAccount: AccountRecord? {
        state.activeAccountId.flatMap { id in state.accounts.first { $0.id == id } }
    }

    func account(_ id: String) -> AccountRecord? { state.accounts.first { $0.id == id } }

    func setActive(_ id: String?) {
        guard state.activeAccountId != id else { return }
        state.activeAccountId = id
        pool.setActive(id)
        save()
    }

    static let palette = ["#0064E0", "#7B61FF", "#00A389", "#E5484D", "#F59E0B", "#0EA5E9", "#D946EF", "#64748B"]

    @discardableResult
    func addAccount(alias: String, email: String?, note: String, tags: [String]) -> AccountRecord {
        let color = Self.palette[state.accounts.count % Self.palette.count]
        let acc = AccountRecord(alias: alias.isEmpty ? "Muse \(state.accounts.count + 1)" : alias,
                                email: (email?.isEmpty ?? true) ? nil : email,
                                note: note, tags: tags, avatarColor: color)
        state.accounts.append(acc)
        state.activeAccountId = acc.id
        pool.setActive(acc.id)
        save()
        return acc
    }

    func updateAccount(_ acc: AccountRecord) {
        guard let i = state.accounts.firstIndex(where: { $0.id == acc.id }) else { return }
        state.accounts[i] = acc
        save()
    }

    func togglePin(_ id: String) {
        guard let i = state.accounts.firstIndex(where: { $0.id == id }) else { return }
        state.accounts[i].pinned.toggle()
        save()
    }

    func deleteAccount(_ id: String) async {
        guard let acc = account(id) else { return }
        await pool.deleteDataStore(for: acc)
        state.accounts.removeAll { $0.id == id }
        if state.activeAccountId == id {
            state.activeAccountId = sortedAccounts.first?.id
            pool.setActive(state.activeAccountId)
        }
        save()
        show("已刪除帳號「\(acc.alias)」")
    }

    func signOut(_ id: String) async {
        guard let acc = account(id) else { return }
        await pool.clearSession(for: acc)
        if let i = state.accounts.firstIndex(where: { $0.id == id }) {
            state.accounts[i].authState = "logged_out"
            state.accounts[i].quota = nil
        }
        save()
        show("已清除「\(acc.alias)」在這台裝置上的登入資料")
    }

    // MARK: - Bridge updates

    func updateStatus(accountId: String, authState: String, botState: String) {
        guard let i = state.accounts.firstIndex(where: { $0.id == accountId }) else { return }
        let prevBot = state.accounts[i].botState
        let prevAuth = state.accounts[i].authState
        state.accounts[i].authState = authState
        state.accounts[i].botState = botState
        if prevAuth != authState { save() }
        let alias = state.accounts[i].alias
        let isActive = accountId == state.activeAccountId
        if prevBot == "working" && botState == "idle" && (!isActive || !appIsActive) {
            notify(title: "Muse 已完成回覆", body: "「\(alias)」的回覆已完成。")
        } else if prevBot != "needs_auth" && botState == "needs_auth" && (!isActive || !appIsActive) {
            notify(title: "Muse 等待你核准", body: "「\(alias)」需要你確認工具權限。")
        }
    }

    func updateQuota(accountId: String, quota: QuotaInfo) {
        guard let i = state.accounts.firstIndex(where: { $0.id == accountId }) else { return }
        var q = quota
        if q.updatedAtMs == 0 { q.updatedAtMs = nowMs() }
        if state.accounts[i].quota != q {
            state.accounts[i].quota = q
            save()
        }
    }

    private func notify(title: String, body: String) {
        if appIsActive {
            show("\(title)：\(body)")
            return
        }
        guard state.settings.notificationsEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    // MARK: - Routing

    func switchToBestQuota() {
        guard let best = AccountRouting.pickBestQuotaAccount(state.accounts, excluding: state.activeAccountId) else {
            show("沒有其他可切換的帳號")
            return
        }
        setActive(best.id)
        if let rem = best.remainingPercent {
            show("已切換到額度最多的帳號「\(best.alias)」（剩餘 \(rem)%）")
        } else {
            show("已切換到「\(best.alias)」（尚未取得額度）")
        }
    }

    /// Copies the active conversation's recent context into `targetId` (or the best
    /// account) and fills that account's composer. The user reviews and sends.
    func continueOnAnotherAccount(targetId: String?) async {
        guard let source = activeAccount else { return }
        let target: AccountRecord?
        if let targetId { target = account(targetId) } else {
            target = AccountRouting.pickBestQuotaAccount(state.accounts, excluding: source.id)
        }
        guard let target, target.id != source.id else {
            show("沒有其他可接續的帳號")
            return
        }
        busy = true
        defer { busy = false }
        let transcript = await pool.extractActiveTranscript()
        let prompt = AccountRouting.buildContinueHandoffPrompt(rawTranscript: transcript, sourceAlias: source.alias)
        setActive(target.id)
        let ok = await pool.injectText(into: target, text: prompt)
        if ok {
            show("已把對話內容帶到「\(target.alias)」的輸入欄位，確認後按傳送")
        } else {
            UIPasteboard.general.string = prompt
            show("無法自動填入，已將接續內容複製到剪貼簿，請在「\(target.alias)」貼上")
        }
    }

    func insertQuickPrompt(_ prompt: QuickPrompt) async {
        guard let acc = activeAccount else { return }
        let ok = await pool.injectText(into: acc, text: prompt.content)
        if !ok {
            UIPasteboard.general.string = prompt.content
            show("無法自動填入，已複製到剪貼簿")
        }
    }

    // MARK: - Settings

    func updateSettings(_ change: (inout AppSettings) -> Void) {
        var s = state.settings
        change(&s)
        guard s != state.settings else { return }
        let uaChanged = s.desktopUserAgent != state.settings.desktopUserAgent
        state.settings = s
        save()
        if uaChanged { pool.applyUserAgentToAll() }
    }

    var webDavPassword: String {
        get { Keychain.get(Self.webDavPasswordKey) }
        set { Keychain.set(newValue, for: Self.webDavPasswordKey) }
    }

    // MARK: - Backup

    func makeBackup(passphrase: String) async throws -> Data {
        var payload = BackupPayload()
        payload.accounts = state.accounts.map {
            BackupAccountDto(id: $0.id, alias: $0.alias, email: $0.email, note: $0.note, tags: $0.tags,
                             pinned: $0.pinned, createdAtMs: $0.createdAtMs, authState: $0.authState)
        }
        for acc in state.accounts {
            let cookies = await pool.exportCookies(from: acc)
            if !cookies.isEmpty { payload.accountCookies[acc.id] = cookies }
        }
        payload.quickPrompts = state.settings.quickPrompts
        return try BackupCrypto.encrypt(payload, passphrase: passphrase)
    }

    /// Incremental merge: existing accounts (same id) keep their data store and get
    /// updated fields; new accounts are added. Cookies are written into each store.
    func importBackup(_ data: Data, passphrase: String) async throws -> (added: Int, updated: Int, cookies: Int) {
        let payload = try BackupCrypto.decrypt(data, passphrase: passphrase)
        var added = 0, updated = 0, cookieCount = 0
        for dto in payload.accounts {
            if let i = state.accounts.firstIndex(where: { $0.id == dto.id }) {
                state.accounts[i].alias = dto.alias
                state.accounts[i].email = dto.email
                state.accounts[i].note = dto.note
                state.accounts[i].tags = dto.tags
                state.accounts[i].pinned = dto.pinned
                updated += 1
            } else {
                var acc = AccountRecord(id: dto.id, alias: dto.alias, email: dto.email, note: dto.note,
                                        tags: dto.tags, pinned: dto.pinned,
                                        avatarColor: Self.palette[state.accounts.count % Self.palette.count])
                acc.createdAtMs = dto.createdAtMs
                state.accounts.append(acc)
                added += 1
            }
            if let cookies = payload.accountCookies[dto.id], !cookies.isEmpty, let acc = account(dto.id) {
                let r = await pool.importCookies(cookies, into: acc)
                cookieCount += r.readBack
                if r.readBack > 0, let i = state.accounts.firstIndex(where: { $0.id == dto.id }) {
                    state.accounts[i].authState = "unknown"
                }
            }
        }
        if !payload.quickPrompts.isEmpty {
            var merged = state.settings.quickPrompts
            for p in payload.quickPrompts where !merged.contains(where: { $0.id == p.id }) { merged.append(p) }
            state.settings.quickPrompts = merged
        }
        if state.activeAccountId == nil {
            state.activeAccountId = sortedAccounts.first?.id
            pool.setActive(state.activeAccountId)
        }
        save()
        return (added, updated, cookieCount)
    }

    func uploadToWebDav(passphrase: String) async throws {
        let data = try await makeBackup(passphrase: passphrase)
        try await WebDavSync.upload(data, cfg: state.settings.webDav, password: webDavPassword)
    }

    func downloadFromWebDav(passphrase: String) async throws -> (added: Int, updated: Int, cookies: Int) {
        let data = try await WebDavSync.download(cfg: state.settings.webDav, password: webDavPassword)
        return try await importBackup(data, passphrase: passphrase)
    }
}
