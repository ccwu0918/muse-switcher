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
    /// FREE, PAID or UNLIMITED as Muse reports it, so the app can name the plan in its
    /// own language instead of the language Muse happened to answer in.
    var planKind: String?
    /// When Muse resets the quota (epoch ms), shown in the app's own date format.
    var resetsAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case usedPercent, remainingPercent, resetText, planName, extraRemainingPercent, updatedAtMs, planKind, resetsAtMs
    }

    /// "1/5 重置" / "resets 1/5" in the app's language; nil when the date is unknown or past.
    var displayReset: String? {
        guard let ms = resetsAtMs, ms > nowMs() - 3600_000 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
        let f = DateFormatter()
        f.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
        f.setLocalizedDateFormatFromTemplate("Md")
        let day = f.string(from: date)
        return String(localized: "\(day) 重置")
    }

    private static let freeLabels: Set<String> = ["免費方案", "免费方案", "免費版", "免费版", "free plan", "free"]
    private static let paidLabels: Set<String> = ["付費方案", "付费方案", "訂閱版", "订阅版", "paid plan", "paid", "subscription"]

    /// Plan name in the app's language. Muse's generic labels ("Free plan", 免費方案…)
    /// become the app's own wording; a specific tier name is shown as Muse gives it.
    var displayPlan: String? {
        let raw = (planName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let key = raw.lowercased()
        if planKind == "FREE" || Self.freeLabels.contains(key) { return String(localized: "免費方案") }
        if planKind == "UNLIMITED" && raw.isEmpty { return String(localized: "無限制方案") }
        if Self.paidLabels.contains(key) || (planKind == "PAID" && raw.isEmpty) { return String(localized: "付費方案") }
        return raw.isEmpty ? nil : raw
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
        planKind = c.value(.planKind, nil as String?)
        resetsAtMs = c.value(.resetsAtMs, nil as Int64?)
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

    /// One built-in prompt in each language the app shows. The app's own four (qp-*) and
    /// the desktop app's four defaults, which arrive with imported backups.
    struct BuiltIn {
        let id: String?
        let hant: (label: String, content: String)
        let hans: (label: String, content: String)
        let en: (label: String, content: String)
    }

    static let builtIns: [BuiltIn] = {
        func desktop(_ hans: (String, String), _ en: (String, String)) -> BuiltIn {
            BuiltIn(id: nil,
                    hant: (ZhTW.shared.convert(hans.0), ZhTW.shared.convert(hans.1)),
                    hans: hans, en: en)
        }
        return [
            BuiltIn(id: "qp-summary",
                    hant: ("總結重點", "請把以上內容整理成 3～5 條核心結論，以及下一步的行動項目。"),
                    hans: ("总结重点", "请把以上内容整理成 3～5 条核心结论，以及下一步的行动项目。"),
                    en: ("Summarize", "Summarize the above into 3–5 key conclusions, plus next-step action items.")),
            BuiltIn(id: "qp-polish",
                    hant: ("潤飾文字", "請幫我把下面這段文字改寫得更清楚、自然、簡潔："),
                    hans: ("润饰文字", "请帮我把下面这段文字改写得更清楚、自然、简洁："),
                    en: ("Polish text", "Rewrite the following text to be clearer, more natural and more concise:")),
            BuiltIn(id: "qp-translate",
                    hant: ("中英互譯", "請將以下內容自然、道地地翻譯成英文（若原文是英文，則翻譯成台灣用語的繁體中文）："),
                    hans: ("中英互译", "请将以下内容自然、地道地翻译成英文（若原文是英文，则翻译成简体中文）："),
                    en: ("Translate", "Translate the following into natural, idiomatic English (if it is already in English, translate it into natural Chinese):")),
            BuiltIn(id: "qp-review",
                    hant: ("程式碼審查", "請以資深工程師的角度審查以下方案或程式碼，只列出高優先順序的風險與最小幅度的修改建議："),
                    hans: ("代码审查", "请以资深工程师的角度审查以下方案或代码，只列出高优先级的风险与最小幅度的修改建议："),
                    en: ("Code review", "Review the following plan or code as a senior engineer. List only high-priority risks and the smallest changes that fix them:")),
            desktop(("总结要点", "请将上述内容提炼为 3~5 条核心结论，并列出下一步行动项："),
                    ("Key points", "Condense the above into 3–5 core conclusions and list the next action items:")),
            desktop(("核查来源", "请逐条核查上述结论中的关键事实与数据来源，标出不确定项："),
                    ("Check sources", "Check the key facts and data sources behind the conclusions above one by one, and flag anything uncertain:")),
            desktop(("转成表格", "请把上述信息整理为结构化 Markdown 对比表格，突出差异与结论："),
                    ("Make a table", "Organize the above into a structured Markdown comparison table that highlights differences and conclusions:")),
            desktop(("继续深入", "请顺着当前思路继续展开细节，补充可执行方案与潜在风险："),
                    ("Go deeper", "Continue along the current line of thought in more detail, adding actionable plans and potential risks:")),
        ]
    }()

    /// Switches built-in prompts the user never edited (they still match one of the
    /// languages word for word) to the language the app shows now. Edited and
    /// user-made prompts are left alone.
    static func localizingBuiltIns(_ prompts: [QuickPrompt]) -> [QuickPrompt] {
        let lang = AppLanguage.active
        return prompts.map { p in
            let label = p.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let content = p.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let b = builtIns.first(where: { b in
                [b.hant, b.hans, b.en].contains { $0.label == label && $0.content == content }
            }) else { return p }
            let target = lang.hasPrefix("zh-Hant") ? b.hant : lang.hasPrefix("zh-Hans") ? b.hans : b.en
            return QuickPrompt(id: p.id, label: target.label, content: target.content)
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
    /// Look for a newer build on the public download branch (at most every 12 hours).
    var autoCheckUpdates: Bool = true

    enum CodingKeys: String, CodingKey {
        case maxWarmWebViews, desktopUserAgent, notificationsEnabled, quickPrompts, webDav
        case autoApproveEnabled, autoApprovePreferAlways, autoApproveAllTools
        case patrolIntervalMinutes, backgroundPatrol, zhTWMigrated, darkMode
        case accountOrderManual
        case autoCheckUpdates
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
        autoCheckUpdates = c.value(.autoCheckUpdates, true)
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
    /// Adding new jobs first removes finished ones (failed jobs stay for retry).
    var clearDoneOnAdd: Bool = true

    enum CodingKeys: String, CodingKey {
        case accountIds, minRemainingPercent, cooldownMinutes, maxParallel, newChatPerJob, jobTimeoutMinutes, clearDoneOnAdd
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
        clearDoneOnAdd = c.value(.clearDoneOnAdd, true)
    }
}

extension BatchJob {
    /// Replies are stored at most this long; a longer one keeps its newest part.
    static let outputLimit = 6000

    static func capped(_ text: String) -> String {
        text.count > outputLimit ? "…" + String(text.suffix(outputLimit)) : text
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
