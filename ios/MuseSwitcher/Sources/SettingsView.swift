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
    @Environment(\.dismiss) private var dismiss

    @State private var editingPrompt: QuickPrompt?
    @State private var addingPrompt = false

    // Backup
    @State private var passphrase = ""
    @State private var showImporter = false
    @State private var importedData: Data?
    @State private var askImportPass = false
    @State private var askExportPass = false
    @State private var exportDoc: BackupDocument?
    @State private var showExporter = false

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
            Form {
                quickPromptSection
                browsingSection
                backupSection
                webDavSection
                aboutSection
            }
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
            .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data, .json, .item]) { result in
                guard case .success(let url) = result else { return }
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url) {
                    importedData = data
                    passphrase = ""
                    askImportPass = true
                } else {
                    store.show("無法讀取這個檔案")
                }
            }
            .fileExporter(isPresented: $showExporter, document: exportDoc, contentType: .data,
                          defaultFilename: "muse-switcher-ios-\(Self.stamp()).musebackup") { result in
                if case .success = result { store.show("已匯出加密備份") }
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
            .alert(davAction == .upload ? "上傳到 WebDAV" : "從 WebDAV 下載並匯入",
                   isPresented: Binding(get: { davAction != nil }, set: { if !$0 { davAction = nil } })) {
                SecureField("備份密碼", text: $passphrase)
                Button("取消", role: .cancel) { davAction = nil }
                Button(davAction == .upload ? "上傳" : "下載") { runDav() }
            } message: {
                Text(davAction == .upload ? "會用這個密碼加密後再上傳。" : "請輸入這份備份的密碼。")
            }
        }
    }

    // MARK: Sections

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
            Text("保留的網頁越多，切換越快，但會使用較多記憶體；iPhone 建議 2～3 個。iOS 會在 App 進入背景後暫停網頁，通知只在 App 仍執行時有效。")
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
            LabeledContent("版本", value: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "-")
            Text("這是 Muse Switcher 的非官方 iOS 移植版（台灣繁體中文），以 lucaisgrowing/muse-switcher（MIT 授權）的 Android 版為基礎。與 Meta 無關。")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("使用多個帳號切換與接續對話，可能違反 Meta 的服務條款，請自行評估風險。本版不提供自動核准工具權限。")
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
                store.show("匯入完成：新增 \(r.added) 個、更新 \(r.updated) 個帳號，寫入並確認 \(r.cookies) 筆登入 Cookie")
            } catch {
                store.show(error.localizedDescription)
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
                store.show(error.localizedDescription)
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
                    store.show("已上傳加密備份到 WebDAV")
                case .download:
                    let r = try await store.downloadFromWebDav(passphrase: pass)
                    store.show("匯入完成：新增 \(r.added) 個、更新 \(r.updated) 個帳號")
                }
            } catch {
                store.show(error.localizedDescription)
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
            .navigationTitle(isNew ? "新增快捷指令" : "編輯快捷指令")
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
