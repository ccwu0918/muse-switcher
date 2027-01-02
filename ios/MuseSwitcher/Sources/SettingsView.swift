import SwiftUI
import UniformTypeIdentifiers

struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data, .json] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

struct SettingsView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var patrol: PatrolService
    @Environment(\.dismiss) private var dismiss

    @State private var confirmAutoApprove = false
    @State private var confirmAllTools = false
    @State private var showApproveLog = false
    @State private var editingPrompt: QuickPrompt?
    @State private var addingPrompt = false
    @State private var language = AppLanguage.current
    @EnvironmentObject var updates: UpdateChecker
    @State private var askRestart = false

    // Backup
    @State private var passphrase = ""
    @State private var showImporter = false
    @State private var importedData: Data?
    @State private var askImportPass = false
    @State private var askExportPass = false
    @State private var exportDoc: BackupDocument?
    @State private var showExporter = false
    /// Result of import / export / WebDAV, shown as an alert inside Settings.
    @State private var outcome: ResultMessage?

    struct ResultMessage: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }

    // WebDAV
    @State private var davURL = ""
    @State private var davUser = ""
    @State private var davPass = ""
    @State private var davFile = ""
    @State private var davAction: DavAction?

    enum DavAction: Identifiable {
        case upload, download
        var id: Int { self == .upload ? 0 : 1 }
    }

    private var settings: AppSettings { store.state.settings }

    var body: some View {
        NavigationStack {
            backupDialogs(feedbackLayer)
                .navigationTitle("設定")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { saveDav(); dismiss() } }
                }
                .onAppear {
                    davURL = settings.webDav.url
                    davUser = settings.webDav.username
                    davFile = settings.webDav.filename
                    davPass = store.webDavPassword
                }
                .sheet(item: $editingPrompt) { p in PromptEditor(prompt: p, isNew: false) }
                .sheet(isPresented: $addingPrompt) { PromptEditor(prompt: QuickPrompt(label: "", content: ""), isNew: true) }
        }
    }

    private var form: some View {
        Form {
            languageSection
            quickPromptSection
            autoApproveSection
            patrolSection
            browsingSection
            backupSection
            webDavSection
            ConnectivitySection()
            aboutSection
        }
    }

    /// Progress, toasts and result alerts drawn inside Settings: this view is a sheet that covers
    /// RootView on iPhone, so anything drawn there is invisible while Settings is open.
    private var feedbackLayer: some View {
        form
            .disabled(store.busy)
            .overlay {
                if store.busy {
                    ProgressView("處理中…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                }
            }
            .toastOverlay(store)
            // Settings is a sheet, so the update alert on the main screen can't show while it is open.
            .background(Color.clear.alert(item: $updates.available) { info in
                Alert(
                    title: Text("有新版本：\(info.version)（build \(info.build)）"),
                    message: Text(info.notes ?? ""),
                    primaryButton: .default(Text("下載")) { updates.openDownload(info) },
                    secondaryButton: .cancel(Text("略過此版本")) { updates.skip(info) }
                )
            })
            .alert(item: $outcome) { r in
                Alert(title: Text(r.title), message: Text(r.message), dismissButton: .default(Text("好")))
            }
    }

    private func backupDialogs<V: View>(_ content: V) -> some View {
        content
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data, .json, .item]) { picked in
                handlePickedFile(picked)
            }
            .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .data,
                          defaultFilename: "muse-switcher-ios-\(Self.stamp()).musebackup") { saved in
                if case .success = saved { store.show(String(localized: "已匯出加密備份")) }
                exportDoc = nil
            }
            .alert("輸入備份密碼", isPresented: $askImportPass) {
                SecureField("密碼", text: $passphrase)
                Button("取消", role: .cancel) { importedData = nil }
                Button("匯入") { runImport() }
            } message: {
                Text("請輸入匯出這份備份時設定的密碼。")
            }
            .alert("設定備份密碼", isPresented: $askExportPass) {
                SecureField("至少 4 個字元", text: $passphrase)
                Button("取消", role: .cancel) {}
                Button("匯出") { runExport() }
            } message: {
                Text("備份內含各帳號的登入 Cookie，請使用夠長的密碼，並妥善保管檔案。")
            }
            .alert(davAlertTitle, isPresented: davAlertShown) {
                SecureField("備份密碼", text: $passphrase)
                Button("取消", role: .cancel) { davAction = nil }
                Button(davAction == .upload ? String(localized: "上傳") : String(localized: "下載")) { runDav() }
            } message: {
                Text(davAction == .upload ? String(localized: "會用這個密碼加密後再上傳。") : String(localized: "請輸入這份備份的密碼。"))
            }
    }

    private var davAlertTitle: String { davAction == .upload ? String(localized: "上傳到 WebDAV") : String(localized: "從 WebDAV 下載並匯入") }

    private var davAlertShown: Binding<Bool> {
        Binding(get: { davAction != nil }, set: { if !$0 { davAction = nil } })
    }

    private func handlePickedFile(_ picked: Result<URL, Error>) {
        guard case .success(let url) = picked else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let data = try? Data(contentsOf: url) {
            importedData = data
            passphrase = ""
            askImportPass = true
        } else {
            outcome = ResultMessage(title: String(localized: "無法讀取檔案"), message: String(localized: "請確認檔案已下載到這台裝置（iCloud 雲端檔案要先下載），再試一次。"))
        }
    }

    // MARK: Sections

    private var languageSection: some View {
        Section {
            Picker(selection: $language) {
                ForEach(AppLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            } label: {
                Label("語言 / Language", systemImage: "globe")
            }
            .onChange(of: language) { _, lang in
                if AppLanguage.choose(lang) { askRestart = true }
            }
        } footer: {
            Text("「跟隨系統」會依 iPhone 的語言自動顯示繁體中文、简体中文或 English。也可以在 iPhone「設定」> Muse Switcher > 語言 中切換。")
        }
        .alert("重新開啟 App 後套用新語言", isPresented: $askRestart) {
            Button("稍後") {}
            Button("立即關閉 App") { exit(0) }
        } message: {
            Text("關閉後從主畫面重新開啟 Muse Switcher 即可。")
        }
    }

    private var autoApproveSection: some View {
        Section {
            Toggle("自動核准工具權限", isOn: Binding(
                get: { settings.autoApproveEnabled },
                set: { on in
                    if on { confirmAutoApprove = true } else { store.updateSettings { $0.autoApproveEnabled = false } }
                }))
            if settings.autoApproveEnabled {
                Toggle("優先選「一律允許」", isOn: Binding(
                    get: { settings.autoApprovePreferAlways },
                    set: { v in store.updateSettings { $0.autoApprovePreferAlways = v } }))
                Toggle("連破壞性指令也核准", isOn: Binding(
                    get: { settings.autoApproveAllTools },
                    set: { on in
                        if on { confirmAllTools = true } else { store.updateSettings { $0.autoApproveAllTools = false } }
                    }))
                .tint(.red)
            }
            Button { showApproveLog = true } label: {
                LabeledContent("自動核准紀錄", value: String(localized: "\(store.state.autoApproveLog.count) 筆"))
            }
        } header: {
            Text("自動核准")
        } footer: {
            Text("開啟後，Muse 跳出「允許 Muse 使用工具」之類的確認時會自動按下允許，讓長時間工作與批次任務不必等你點選。刪除帳號、付款、登出、修改密碼與 rm -rf、DROP TABLE 等破壞性操作一律不會自動核准（除非另外開啟最後一項）。預設關閉；每次自動核准都會留下紀錄。")
        }
        .confirmationDialog("開啟自動核准？", isPresented: $confirmAutoApprove, titleVisibility: .visible) {
            Button("開啟") { store.updateSettings { $0.autoApproveEnabled = true } }
        } message: {
            Text("Muse 要求使用工具（例如連線、讀寫檔案、執行程式）時，App 會替你按下允許。只在你信任這些對話的內容時開啟。")
        }
        .confirmationDialog("連破壞性指令也自動核准？", isPresented: $confirmAllTools, titleVisibility: .visible) {
            Button("仍要開啟", role: .destructive) { store.updateSettings { $0.autoApproveAllTools = true } }
        } message: {
            Text("這會讓清空、永久刪除、rm -rf、DROP TABLE 等指令也被自動核准，可能造成無法復原的資料遺失。刪除帳號、付款與登出等帳號安全操作仍不會自動核准。")
        }
        .sheet(isPresented: $showApproveLog) { AutoApproveLogView() }
    }

    private var patrolSection: some View {
        Section {
            Picker("前景巡檢間隔", selection: Binding(
                get: { settings.patrolIntervalMinutes },
                set: { v in store.updateSettings { $0.patrolIntervalMinutes = v } })) {
                Text("關閉").tag(0)
                Text("每 15 分鐘").tag(15)
                Text("每 30 分鐘").tag(30)
                Text("每 1 小時").tag(60)
                Text("每 3 小時").tag(180)
            }
            Toggle("App 在背景時也嘗試巡檢", isOn: Binding(
                get: { settings.backgroundPatrol },
                set: { v in
                    store.updateSettings { $0.backgroundPatrol = v }
                    if v { store.requestNotificationPermission() }
                }))
            Button {
                Task { await patrol.runOnce(reason: .manual) }
            } label: {
                HStack {
                    Text(patrol.isPatrolling ? patrol.progressText : String(localized: "立即巡檢所有帳號"))
                    if patrol.isPatrolling { Spacer(); ProgressView() }
                }
            }
            .disabled(patrol.isPatrolling || store.accounts.isEmpty)
            if store.state.lastPatrolAtMs > 0 {
                LabeledContent("上次巡檢", value: Self.timeText(store.state.lastPatrolAtMs))
            }
            if !patrol.lastSummary.isEmpty {
                Text(patrol.lastSummary).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("背景巡檢")
        } footer: {
            Text("巡檢會依序開啟每個已登入的帳號，確認登入狀態並更新額度；發現帳號被登出或額度低於批次任務的門檻時會通知你。背景巡檢由 iOS 決定執行時機（可能數小時一次，低電量模式或很少開啟 App 時可能不執行），每次只檢查最久沒更新的 2 個帳號。")
        }
    }

    static func timeText(_ ms: Int64) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hant_TW")
        f.dateFormat = "M/d HH:mm"
        return f.string(from: Date(timeIntervalSince1970: TimeInterval(ms) / 1000))
    }

    private var quickPromptSection: some View {
        Section {
            ForEach(settings.quickPrompts) { p in
                Button { editingPrompt = p } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.label).foregroundStyle(.primary)
                        Text(p.content).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .onDelete { idx in store.updateSettings { $0.quickPrompts.remove(atOffsets: idx) } }
            .onMove { from, to in store.updateSettings { $0.quickPrompts.move(fromOffsets: from, toOffset: to) } }
            Button { addingPrompt = true } label: { Label("新增快捷指令", systemImage: "plus") }
            Button("恢復預設快捷指令") { store.updateSettings { $0.quickPrompts = QuickPrompt.defaults } }
            if AppLanguage.convertsToTraditional {
                Button("將快捷指令轉為臺灣繁體中文") {
                    store.updateSettings { $0.quickPrompts = $0.quickPrompts.map(AppStore.taiwanized) }
                    store.show(String(localized: "已轉換快捷指令"))
                }
            }
        } header: {
            Text("快捷指令")
        } footer: {
            Text("在 Muse 頁面上方的對話泡泡按鈕可以把快捷指令填入輸入欄位。")
        }
    }

    private var browsingSection: some View {
        Section {
            Toggle("使用桌面版網頁", isOn: Binding(get: { settings.desktopUserAgent },
                                              set: { v in store.updateSettings { $0.desktopUserAgent = v } }))
            Picker("Muse 網頁外觀", selection: Binding(get: { settings.darkMode }, set: { v in
                store.updateSettings { $0.darkMode = v }
                store.pool.applyDarkModeToAll()
            })) {
                Text("跟隨系統").tag("system")
                Text("淺色").tag("light")
                Text("深色").tag("dark")
            }
            Stepper("同時保留 \(settings.maxWarmWebViews) 個帳號的網頁",
                    value: Binding(get: { settings.maxWarmWebViews },
                                   set: { v in store.updateSettings { $0.maxWarmWebViews = v } }),
                    in: 2...8)
            Toggle("回覆完成與待核准通知", isOn: Binding(get: { settings.notificationsEnabled }, set: { v in
                store.updateSettings { $0.notificationsEnabled = v }
                if v { store.requestNotificationPermission() }
            }))
        } header: {
            Text("瀏覽與通知")
        } footer: {
            Text("保留的網頁越多，切換越快，但會使用較多記憶體；iPhone 建議 2～3 個。iOS 會在 App 進入背景後暫停網頁，通知只在 App 仍執行時有效。從 Muse 下載的檔案存在「檔案」App 的「我的 iPhone › Muse Switcher › Downloads」。")
        }
    }

    private var backupSection: some View {
        Section {
            Button { showImporter = true } label: { Label("匯入加密備份（.musebackup）", systemImage: "square.and.arrow.down") }
            Button { passphrase = ""; askExportPass = true } label: { Label("匯出加密備份", systemImage: "square.and.arrow.up") }
                .disabled(store.accounts.isEmpty)
        } header: {
            Text("備份")
        } footer: {
            Text("可匯入電腦版或 Android 版匯出的備份。匯入採增量合併：相同帳號更新資料，新帳號直接加入，並寫入登入 Cookie。")
        }
    }

    private var webDavSection: some View {
        Section {
            TextField("https://dav.example.com/backup/", text: $davURL)
                .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            TextField("帳號", text: $davUser)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("密碼（存在鑰匙圈）", text: $davPass)
            TextField("檔名", text: $davFile)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("上傳備份") { saveDav(); passphrase = ""; davAction = .upload }
            Button("下載並匯入") { saveDav(); passphrase = ""; davAction = .download }
        } header: {
            Text("WebDAV 同步")
        } footer: {
            Text("只接受 https:// 網址。檔案會先以你輸入的密碼加密再上傳。")
        }
    }

    private var aboutSection: some View {
        Section("關於") {
            LabeledContent("版本", value: UpdateChecker.versionText)
            Toggle("自動檢查更新", isOn: Binding(
                get: { store.state.settings.autoCheckUpdates },
                set: { v in store.updateSettings { $0.autoCheckUpdates = v } }))
            Button {
                Task { _ = await updates.check(manual: true) }
            } label: {
                HStack {
                    Text("檢查更新")
                    if updates.checking { Spacer(); ProgressView() }
                }
            }
            .disabled(updates.checking)
            if let result = updates.lastResult {
                VStack(alignment: .leading, spacing: 2) {
                    Text(result).font(.footnote)
                    if updates.lastCheckMs > 0 {
                        Text("上次檢查：\(Date(timeIntervalSince1970: TimeInterval(updates.lastCheckMs) / 1000).formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            if let info = updates.newer {
                Button {
                    updates.openDownload(info)
                    store.show(String(localized: "已複製下載連結"))
                } label: {
                    Label("下載 build \(info.build)", systemImage: "arrow.down.circle")
                }
            }
            if let link = updates.lastDownloadLink {
                VStack(alignment: .leading, spacing: 4) {
                    Text("下載連結（已複製）").font(.caption).foregroundStyle(.secondary)
                    Text(link).font(.footnote).textSelection(.enabled)
                }
                Button {
                    UIPasteboard.general.string = link
                    store.show(String(localized: "已複製下載連結"))
                } label: {
                    Label("再次複製連結", systemImage: "doc.on.doc")
                }
            }
            Button {
                UIPasteboard.general.string = UpdateChecker.sideStoreSource
                store.show(String(localized: "已複製來源網址；在 SideStore 或 AltStore 的「來源」按＋貼上即可"))
            } label: {
                Label("複製 SideStore／AltStore 來源網址", systemImage: "link")
            }
            Text("這是 Muse Switcher 的非官方 iOS 移植版（台灣繁體中文），以 lucaisgrowing/muse-switcher（MIT 授權）的 Android 版為基礎。與 Meta 無關。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("使用多個帳號切換與接續對話，可能違反 Meta 的服務條款，請自行評估風險。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Link("原始碼（GitHub）", destination: URL(string: "https://github.com/ccwu0918/muse-switcher/tree/ios")!)
        }
    }

    // MARK: Actions

    private func saveDav() {
        store.updateSettings {
            $0.webDav.url = davURL.trimmingCharacters(in: .whitespaces)
            $0.webDav.username = davUser.trimmingCharacters(in: .whitespaces)
            $0.webDav.filename = davFile.trimmingCharacters(in: .whitespaces)
        }
        if davPass != store.webDavPassword { store.webDavPassword = davPass }
    }

    private func runImport() {
        guard let data = importedData else { return }
        let pass = passphrase
        importedData = nil
        Task {
            store.busy = true
            defer { store.busy = false }
            do {
                let r = try await store.importBackup(data, passphrase: pass)
                outcome = ResultMessage(title: String(localized: "匯入完成"),
                                       message: String(localized: "新增 \(r.added) 個、更新 \(r.updated) 個帳號，寫入並確認 \(r.cookies) 筆登入 Cookie。"))
            } catch {
                outcome = ResultMessage(title: String(localized: "匯入失敗"), message: error.localizedDescription)
            }
        }
    }

    private func runExport() {
        let pass = passphrase
        Task {
            store.busy = true
            defer { store.busy = false }
            do {
                exportDoc = BackupDocument(data: try await store.makeBackup(passphrase: pass))
                showExporter = true
            } catch {
                outcome = ResultMessage(title: String(localized: "匯出失敗"), message: error.localizedDescription)
            }
        }
    }

    private func runDav() {
        guard let action = davAction else { return }
        let pass = passphrase
        davAction = nil
        Task {
            store.busy = true
            defer { store.busy = false }
            do {
                switch action {
                case .upload:
                    try await store.uploadToWebDav(passphrase: pass)
                    outcome = ResultMessage(title: String(localized: "上傳完成"), message: String(localized: "已上傳加密備份到 WebDAV。"))
                case .download:
                    let r = try await store.downloadFromWebDav(passphrase: pass)
                    outcome = ResultMessage(title: String(localized: "匯入完成"),
                                           message: String(localized: "新增 \(r.added) 個、更新 \(r.updated) 個帳號，寫入並確認 \(r.cookies) 筆登入 Cookie。"))
                }
            } catch {
                outcome = ResultMessage(title: action == .upload ? String(localized: "上傳失敗") : String(localized: "匯入失敗"), message: error.localizedDescription)
            }
        }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmm"
        return f.string(from: Date())
    }
}

struct PromptEditor: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State var prompt: QuickPrompt
    let isNew: Bool

    var body: some View {
        NavigationStack {
            Form {
                TextField("名稱", text: $prompt.label)
                TextField("內容", text: $prompt.content, axis: .vertical)
                    .lineLimit(4...12)
            }
            .navigationTitle(isNew ? String(localized: "新增快捷指令") : String(localized: "編輯快捷指令"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("儲存") {
                        let p = prompt
                        store.updateSettings { s in
                            if let i = s.quickPrompts.firstIndex(where: { $0.id == p.id }) {
                                s.quickPrompts[i] = p
                            } else {
                                s.quickPrompts.append(p)
                            }
                        }
                        dismiss()
                    }
                    .disabled(prompt.label.trimmingCharacters(in: .whitespaces).isEmpty
                              || prompt.content.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct AutoApproveLogView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if store.state.autoApproveLog.isEmpty {
                    Text("尚無自動核准紀錄").foregroundStyle(.secondary)
                }
                ForEach(store.state.autoApproveLog) { e in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(e.alias)：\(e.label.isEmpty ? String(localized: "允許") : e.label)")
                        Text(SettingsView.timeText(e.atMs)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("自動核准紀錄")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("清除", role: .destructive) { store.clearAutoApproveLog() }
                        .disabled(store.state.autoApproveLog.isEmpty)
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}

/// Whether Muse can be reached from this network, and a button to check again.
private struct ConnectivitySection: View {
    @EnvironmentObject var reach: ConnectivityGuard

    var body: some View {
        Section {
            LabeledContent("Muse 連線", value: statusText)
            if let at = reach.lastCheckedAt {
                LabeledContent("上次檢查", value: at.formatted(date: .omitted, time: .shortened))
            }
            Button {
                Task { await reach.check() }
            } label: {
                Label("重新檢查連線", systemImage: "network")
            }
            .disabled(reach.state == .checking)
        } header: {
            Text("連線檢查")
        } footer: {
            Text("App 啟動、回到前景、網路改變，以及開始任務或巡檢前，會先連線 api.muse.ai 檢查。連不上時暫停所有帳號的任務、巡檢、額度查詢與網頁載入，避免大量失敗的連線觸發 Meta 的帳號安全機制。檢查不帶任何帳號資料。")
        }
    }

    private var statusText: String {
        switch reach.state {
        case .unknown: return String(localized: "尚未檢查")
        case .checking: return String(localized: "檢查中…")
        case .reachable: return String(localized: "正常")
        case .offline: return String(localized: "沒有網路")
        case .blocked: return String(localized: "無法連線，已暫停")
        }
    }
}
