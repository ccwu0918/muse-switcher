import Foundation

// Data models. Field names mirror the Android/desktop JSON (camelCase) so that
// `.musebackup` files move between desktop, Android and iOS unchanged.

extension KeyedDecodingContainer {
    /// Lenient decode: missing key or wrong type falls back to `fallback`.
    func value<T: Decodable>(_ key: Key, _ fallback: T) -> T {
        if let v = try? decodeIfPresent(T.self, forKey: key) { return v }
        return fallback
    }
}

struct QuotaInfo: Codable, Equatable, Hashable {
    var usedPercent: Int?
    var remainingPercent: Int?
    var resetText: String?
    var planName: String?
    var extraRemainingPercent: Int?
    var updatedAtMs: Int64 = 0

    enum CodingKeys: String, CodingKey {
        case usedPercent, remainingPercent, resetText, planName, extraRemainingPercent, updatedAtMs
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        usedPercent = c.value(.usedPercent, nil as Int?)
        remainingPercent = c.value(.remainingPercent, nil as Int?)
        resetText = c.value(.resetText, nil as String?)
        planName = c.value(.planName, nil as String?)
        extraRemainingPercent = c.value(.extraRemainingPercent, nil as Int?)
        updatedAtMs = c.value(.updatedAtMs, Int64(0))
    }
}

func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

struct AccountRecord: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var alias: String
    var email: String?
    var note: String = ""
    var tags: [String] = []
    var pinned: Bool = false
    var avatarColor: String = "#0064E0"
    var createdAtMs: Int64 = nowMs()
    /// "authenticated" | "logged_out" | "unknown"
    var authState: String = "unknown"
    /// "idle" | "working" | "needs_auth"
    var botState: String = "idle"
    var quota: QuotaInfo?
    /// UUID string of this account's isolated WKWebsiteDataStore (iOS only).
    var dataStoreId: String = UUID().uuidString

    enum CodingKeys: String, CodingKey {
        case id, alias, email, note, tags, pinned, avatarColor, createdAtMs, authState, botState, quota, dataStoreId
    }

    init(id: String = UUID().uuidString, alias: String, email: String? = nil, note: String = "",
         tags: [String] = [], pinned: Bool = false, avatarColor: String = "#0064E0") {
        self.id = id
        self.alias = alias
        self.email = email
        self.note = note
        self.tags = tags
        self.pinned = pinned
        self.avatarColor = avatarColor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        alias = c.value(.alias, "Muse")
        email = c.value(.email, nil as String?)
        note = c.value(.note, "")
        tags = c.value(.tags, [String]())
        pinned = c.value(.pinned, false)
        avatarColor = c.value(.avatarColor, "#0064E0")
        createdAtMs = c.value(.createdAtMs, nowMs())
        authState = c.value(.authState, "unknown")
        botState = c.value(.botState, "idle")
        quota = c.value(.quota, nil as QuotaInfo?)
        dataStoreId = c.value(.dataStoreId, UUID().uuidString)
        if UUID(uuidString: dataStoreId) == nil { dataStoreId = UUID().uuidString }
    }

    var dataStoreUUID: UUID { UUID(uuidString: dataStoreId) ?? UUID() }

    var remainingPercent: Int? { AccountRouting.remainingQuotaPercent(self) }
}

struct QuickPrompt: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var label: String
    var content: String

    enum CodingKeys: String, CodingKey { case id, label, content, text }

    init(id: String = UUID().uuidString, label: String, content: String) {
        self.id = id
        self.label = label
        self.content = content
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.value(.id, UUID().uuidString)
        label = c.value(.label, "")
        let content = c.value(.content, "")
        self.content = content.isEmpty ? c.value(.text, "") : content
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(label, forKey: .label)
        try c.encode(content, forKey: .content)
    }

    /// Built-in prompts as first saved in Traditional Chinese. A built-in still equal to
    /// this was never edited, so it is switched to the app's current language.
    static let builtInSource: [String: (label: String, content: String)] = [
        "qp-summary": ("總結重點", "請把以上內容整理成 3～5 條核心結論，以及下一步的行動項目。"),
        "qp-polish": ("潤飾文字", "請幫我把下面這段文字改寫得更清楚、自然、簡潔："),
        "qp-translate": ("中英互譯", "請將以下內容自然、道地地翻譯成英文（若原文是英文，則翻譯成台灣用語的繁體中文）："),
        "qp-review": ("程式碼審查", "請以資深工程師的角度審查以下方案或程式碼，只列出高優先順序的風險與最小幅度的修改建議："),
    ]

    /// Replaces unedited built-in prompts with the current language's text.
    static func localizingBuiltIns(_ prompts: [QuickPrompt]) -> [QuickPrompt] {
        prompts.map { p in
            guard let src = builtInSource[p.id], p.label == src.label, p.content == src.content,
                  let fresh = defaults.first(where: { $0.id == p.id }) else { return p }
            return fresh
        }
    }

    static let defaults: [QuickPrompt] = [
        QuickPrompt(id: "qp-summary", label: String(localized: "總結重點"), content: String(localized: "請把以上內容整理成 3～5 條核心結論，以及下一步的行動項目。")),
        QuickPrompt(id: "qp-polish", label: String(localized: "潤飾文字"), content: String(localized: "請幫我把下面這段文字改寫得更清楚、自然、簡潔：")),
        QuickPrompt(id: "qp-translate", label: String(localized: "中英互譯"), content: String(localized: "請將以下內容自然、道地地翻譯成英文（若原文是英文，則翻譯成台灣用語的繁體中文）：")),
        QuickPrompt(id: "qp-review", label: String(localized: "程式碼審查"), content: String(localized: "請以資深工程師的角度審查以下方案或程式碼，只列出高優先順序的風險與最小幅度的修改建議：")),
    ]
}

struct CookieSpec: Codable, Equatable {
    var name: String
    var value: String
    var domain: String = ".muse.ai"
    var path: String = "/"
    var secure: Bool = true
    var httpOnly: Bool = false
    var sameSite: String?
    var expirationDate: Double?

    enum CodingKeys: String, CodingKey { case name, value, domain, path, secure, httpOnly, sameSite, expirationDate }

    init(name: String, value: String, domain: String, path: String, secure: Bool, httpOnly: Bool,
         sameSite: String?, expirationDate: Double?) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.secure = secure
        self.httpOnly = httpOnly
        self.sameSite = sameSite
        self.expirationDate = expirationDate
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        value = c.value(.value, "")
        domain = c.value(.domain, ".muse.ai")
        path = c.value(.path, "/")
        secure = c.value(.secure, true)
        httpOnly = c.value(.httpOnly, false)
        sameSite = c.value(.sameSite, nil as String?)
        expirationDate = c.value(.expirationDate, nil as Double?)
    }
}

struct BackupSummary: Codable {
    var accountCount: Int = 0
    var cookieAccountCount: Int = 0
    var groupCount: Int = 0
    var skillCount: Int = 0
    var pluginCount: Int = 0
}

struct BackupEnvelope: Codable {
    var format: String = BackupCrypto.backupFormat
    var version: Int = 1
    var kdf: String = "pbkdf2-sha256"
    var iterations: Int = BackupCrypto.pbkdf2Iterations
    var cipher: String = "AES-256-GCM"
    var salt: String
    var iv: String
    var tag: String
    var ciphertext: String
    var exportedAtMs: Int64 = nowMs()
    var summary: BackupSummary = BackupSummary()

    enum CodingKeys: String, CodingKey {
        case format, version, kdf, iterations, cipher, salt, iv, tag, ciphertext, exportedAtMs, summary
    }
}

// Lenient decoding (in an extension so the memberwise init stays): only the encryption fields
// are required. The macOS app writes no `version` or `cipher` and its summary differs from the
// desktop's; the synthesized decoder rejected those files before the password was ever checked.
extension BackupEnvelope {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decode(String.self, forKey: .format)
        version = c.value(.version, 1)
        kdf = c.value(.kdf, "pbkdf2-sha256")
        iterations = c.value(.iterations, 120_000) // macOS default when the field is missing
        cipher = c.value(.cipher, "AES-256-GCM")
        salt = try c.decode(String.self, forKey: .salt)
        iv = try c.decode(String.self, forKey: .iv)
        tag = try c.decode(String.self, forKey: .tag)
        ciphertext = try c.decode(String.self, forKey: .ciphertext)
        exportedAtMs = c.value(.exportedAtMs, nowMs())
        summary = c.value(.summary, BackupSummary())
    }
}

extension BackupSummary {
    enum CodingKeys: String, CodingKey { case accountCount, cookieAccountCount, groupCount, skillCount, pluginCount }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountCount = c.value(.accountCount, 0)
        cookieAccountCount = c.value(.cookieAccountCount, 0)
        groupCount = c.value(.groupCount, 0)
        skillCount = c.value(.skillCount, 0)
        pluginCount = c.value(.pluginCount, 0)
    }
}

struct BackupAccountDto: Codable {
    var id: String
    var alias: String
    var email: String?
    var note: String = ""
    var tags: [String] = []
    var pinned: Bool = false
    var createdAtMs: Int64 = nowMs()
    var authState: String = "unknown"

    enum CodingKeys: String, CodingKey { case id, alias, email, note, tags, pinned, createdAtMs, authState }

    init(id: String, alias: String, email: String?, note: String, tags: [String], pinned: Bool,
         createdAtMs: Int64, authState: String) {
        self.id = id
        self.alias = alias
        self.email = email
        self.note = note
        self.tags = tags
        self.pinned = pinned
        self.createdAtMs = createdAtMs
        self.authState = authState
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        alias = c.value(.alias, "Muse")
        email = c.value(.email, nil as String?)
        note = c.value(.note, "")
        tags = c.value(.tags, [String]())
        pinned = c.value(.pinned, false)
        createdAtMs = c.value(.createdAtMs, nowMs())
        authState = c.value(.authState, "unknown")
    }
}

/// Only the parts iOS uses. Desktop-only collections in the JSON are ignored on
/// import; on export they are written as empty arrays so desktop can read the file.
struct BackupPayload: Codable {
    var version: Int = 1
    var exportedAtMs: Int64 = nowMs()
    var accounts: [BackupAccountDto] = []
    var accountCookies: [String: [CookieSpec]] = [:]
    var quickPrompts: [QuickPrompt] = []

    enum CodingKeys: String, CodingKey {
        case version, exportedAtMs, accounts, accountCookies, quickPrompts
        case groupChats, externalAgents, museCodeProviders, skills, plugins, siteAdapterOverrides
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.value(.version, 1)
        exportedAtMs = c.value(.exportedAtMs, nowMs())
        accounts = c.value(.accounts, [BackupAccountDto]())
        accountCookies = c.value(.accountCookies, [String: [CookieSpec]]())
        quickPrompts = c.value(.quickPrompts, [QuickPrompt]())
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(exportedAtMs, forKey: .exportedAtMs)
        try c.encode(accounts, forKey: .accounts)
        try c.encode(accountCookies, forKey: .accountCookies)
        try c.encode(quickPrompts, forKey: .quickPrompts)
        let empty: [String] = []
        try c.encode(empty, forKey: .groupChats)
        try c.encode(empty, forKey: .externalAgents)
        try c.encode(empty, forKey: .museCodeProviders)
        try c.encode(empty, forKey: .skills)
        try c.encode(empty, forKey: .plugins)
        try c.encode(empty, forKey: .siteAdapterOverrides)
    }
}

struct WebDavConfig: Codable, Equatable {
    var url: String = ""
    var username: String = ""
    var filename: String = "muse-switcher-sync.musebackup"
    // The password lives in the Keychain, never in this file.
}

struct AppSettings: Codable, Equatable {
    var maxWarmWebViews: Int = 4
    var desktopUserAgent: Bool = false
    var notificationsEnabled: Bool = true
    var quickPrompts: [QuickPrompt] = QuickPrompt.defaults
    var webDav: WebDavConfig = WebDavConfig()
    // Auto-approve (off by default)
    var autoApproveEnabled: Bool = false
    var autoApprovePreferAlways: Bool = false
    var autoApproveAllTools: Bool = false
    // Patrol: 0 = off
    var patrolIntervalMinutes: Int = 0
    var backgroundPatrol: Bool = false
    /// Imported Simplified-Chinese quick prompts have been converted once.
    var zhTWMigrated: Bool = false
    /// Muse page theme: "system" | "light" | "dark" (same values as the Android app).
    var darkMode: String = "system"
    /// Set after the user first drags an account: from then on the list follows the order of
    /// `accounts` (pinned first) instead of creation time.
    var accountOrderManual: Bool = false

    enum CodingKeys: String, CodingKey {
        case maxWarmWebViews, desktopUserAgent, notificationsEnabled, quickPrompts, webDav
        case autoApproveEnabled, autoApprovePreferAlways, autoApproveAllTools
        case patrolIntervalMinutes, backgroundPatrol, zhTWMigrated, darkMode
        case accountOrderManual
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxWarmWebViews = c.value(.maxWarmWebViews, 4)
        desktopUserAgent = c.value(.desktopUserAgent, false)
        notificationsEnabled = c.value(.notificationsEnabled, true)
        quickPrompts = c.value(.quickPrompts, QuickPrompt.defaults)
        webDav = c.value(.webDav, WebDavConfig())
        autoApproveEnabled = c.value(.autoApproveEnabled, false)
        autoApprovePreferAlways = c.value(.autoApprovePreferAlways, false)
        autoApproveAllTools = c.value(.autoApproveAllTools, false)
        patrolIntervalMinutes = c.value(.patrolIntervalMinutes, 0)
        backgroundPatrol = c.value(.backgroundPatrol, false)
        zhTWMigrated = c.value(.zhTWMigrated, false)
        let mode: String = c.value(.darkMode, "system")
        darkMode = ["system", "light", "dark"].contains(mode) ? mode : "system"
        accountOrderManual = c.value(.accountOrderManual, false)
    }
}

struct PersistedState: Codable {
    var activeAccountId: String?
    var accounts: [AccountRecord] = []
    var settings: AppSettings = AppSettings()
    var autoApproveLog: [AutoApproveEvent] = []
    var batchConfig: BatchConfig = BatchConfig()
    var batchJobs: [BatchJob] = []
    var lastPatrolAtMs: Int64 = 0

    enum CodingKeys: String, CodingKey {
        case activeAccountId, accounts, settings, autoApproveLog, batchConfig, batchJobs, lastPatrolAtMs
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        activeAccountId = c.value(.activeAccountId, nil as String?)
        accounts = c.value(.accounts, [AccountRecord]())
        settings = c.value(.settings, AppSettings())
        autoApproveLog = c.value(.autoApproveLog, [AutoApproveEvent]())
        batchConfig = c.value(.batchConfig, BatchConfig())
        batchJobs = c.value(.batchJobs, [BatchJob]())
        lastPatrolAtMs = c.value(.lastPatrolAtMs, Int64(0))
    }
}

struct AutoApproveEvent: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var accountId: String
    var alias: String
    var label: String
    var atMs: Int64 = nowMs()
}

struct BatchConfig: Codable, Equatable {
    /// Empty = all signed-in accounts.
    var accountIds: [String] = []
    var minRemainingPercent: Int = 10
    var cooldownMinutes: Int = 0
    var maxParallel: Int = 2
    var newChatPerJob: Bool = true
    var jobTimeoutMinutes: Int = 15

    enum CodingKeys: String, CodingKey {
        case accountIds, minRemainingPercent, cooldownMinutes, maxParallel, newChatPerJob, jobTimeoutMinutes
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accountIds = c.value(.accountIds, [String]())
        minRemainingPercent = c.value(.minRemainingPercent, 10)
        cooldownMinutes = c.value(.cooldownMinutes, 0)
        maxParallel = c.value(.maxParallel, 2)
        newChatPerJob = c.value(.newChatPerJob, true)
        jobTimeoutMinutes = c.value(.jobTimeoutMinutes, 15)
    }
}

struct BatchJob: Codable, Identifiable, Equatable {
    enum Status: String, Codable {
        case pending, running, waitingApproval, done, failed
    }

    var id: String = UUID().uuidString
    var prompt: String
    var status: Status = .pending
    var accountId: String?
    var accountAlias: String?
    /// Set for "each account once" jobs: only this account may run the job.
    var pinnedAccountId: String?
    var pinnedAlias: String?
    /// Set once the prompt was sent on `accountId`. A paused job with this set is not sent
    /// again: the runner reopens `conversationURL`, finds the prompt and keeps watching.
    var submittedAtMs: Int64?
    var conversationURL: String?
    var createdAtMs: Int64 = nowMs()
    var startedAtMs: Int64?
    var finishedAtMs: Int64?
    var output: String = ""
    var error: String?

    var statusText: String {
        switch status {
        case .pending: return submittedAtMs != nil ? String(localized: "已送出，待接續確認") : String(localized: "等待中")
        case .running: return String(localized: "執行中")
        case .waitingApproval: return String(localized: "等待核准")
        case .done: return String(localized: "完成")
        case .failed: return String(localized: "失敗")
        }
    }
}
