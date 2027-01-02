import SwiftUI

/// 多帳號批次任務: paste prompts, pick accounts and limits, run, read results.
struct BatchView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var batch: BatchRunner
    @Environment(\.dismiss) private var dismiss

    @State private var input = ""
    @FocusState private var inputFocused: Bool
    @State private var exportFile: ExportFile?
    @AppStorage("batchSplitMode") private var splitMode = AccountRouting.SplitMode.whole.rawValue
    @State private var repeatCount = 3
    @State private var showing: BatchJob?
    @State private var confirmClear = false
    /// Why a button did nothing (empty prompt, empty queue), shown as an alert.
    @State private var notice: String?

    private var jobs: [BatchJob] { store.state.batchJobs }
    private var cfg: BatchConfig { store.state.batchConfig }

    var body: some View {
        NavigationStack {
            Form {
                if store.reach.isPaused {
                    Section { ConnectivityBanner().listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                }
                Section {
                    Text("把多筆提示詞排入佇列，自動分派給選定的帳號（額度最多的優先），等每筆回覆完成後記錄結果。執行期間請讓 App 留在前景，螢幕會保持開啟；App 進入背景時任務會自動暫停。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("新增工作") {
                    TextEditor(text: $input)
                        .focused($inputFocused)
                        .frame(minHeight: 120)
                        .font(.body)
                        .overlay(alignment: .topLeading) {
                            if input.isEmpty {
                                Text("貼上提示詞…").foregroundStyle(.tertiary).padding(.top, 8).padding(.leading, 4)
                                    .allowsHitTesting(false)
                            }
                        }
                    Picker("加入方式", selection: $splitMode) {
                        Text("整段一筆").tag(AccountRouting.SplitMode.whole.rawValue)
                        Text("每個帳號各做一次").tag(AccountRouting.SplitMode.eachAccount.rawValue)
                        Text("每行一筆").tag(AccountRouting.SplitMode.perLine.rawValue)
                        Text("空行分段").tag(AccountRouting.SplitMode.paragraphs.rawValue)
                        Text("重複執行").tag(AccountRouting.SplitMode.repeated.rawValue)
                    }
                    .pickerStyle(.menu)
                    if splitMode == AccountRouting.SplitMode.repeated.rawValue {
                        Stepper("重複 \(repeatCount) 次", value: $repeatCount, in: 1...50)
                    }
                    Text(splitHint).font(.footnote).foregroundStyle(.secondary)
                    if splitMode != AccountRouting.SplitMode.eachAccount.rawValue && tickedCount >= 2 {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("你勾選了 \(tickedCount) 個帳號，但目前的加入方式每筆工作只交給其中 1 個帳號。要讓每個帳號都做同一件事，請改用「每個帳號各做一次」。")
                                .font(.footnote)
                            Button("改用「每個帳號各做一次」") { splitMode = AccountRouting.SplitMode.eachAccount.rawValue }
                                .font(.footnote.weight(.semibold))
                        }
                        .foregroundStyle(.orange)
                    }
                    let preview = AccountRouting.splitPrompts(input, mode: splitMode, repeatCount: repeatCount)
                    if splitMode == AccountRouting.SplitMode.eachAccount.rawValue {
                        let targets = eachAccountTargets
                        Button {
                            guard let prompt = preview.first else { notice = Self.emptyPromptNotice; return }
                            guard !targets.isEmpty else {
                                notice = String(localized: "沒有可用的帳號。請先登入帳號，或在下方「使用的帳號」勾選已登入的帳號。")
                                return
                            }
                            batch.enqueueEachAccount(prompt, accounts: targets)
                            input = ""
                            hideKeyboard()
                        } label: {
                            Label("加入佇列（\(targets.count) 個帳號各 1 筆）", systemImage: "person.2.circle")
                        }
                    } else {
                        Button {
                            guard !preview.isEmpty else { notice = Self.emptyPromptNotice; return }
                            batch.enqueue(preview)
                            input = ""
                            hideKeyboard()
                        } label: {
                            Label("加入佇列（\(preview.count) 筆）", systemImage: "plus.circle")
                        }
                    }
                }

                Section {
                    ForEach(store.sortedAccounts) { acc in
                        Toggle(isOn: selectionBinding(acc.id)) {
                            HStack {
                                Text(acc.alias)
                                Spacer()
                                Text(quotaText(acc)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(acc.authState == "logged_out")
                    }
                } header: {
                    Text("使用的帳號")
                } footer: {
                    Text(tickedCount == 0 ? String(localized: "未勾選時使用所有已登入的帳號。") : String(localized: "只使用勾選的 \(tickedCount) 個帳號。"))
                }

                Section("分派規則") {
                    Stepper("同時執行 \(cfg.maxParallel) 筆", value: configBinding(\.maxParallel), in: 1...4)
                    Stepper("額度低於 \(cfg.minRemainingPercent)% 不派工", value: configBinding(\.minRemainingPercent), in: 1...90, step: 5)
                    Stepper("同一帳號間隔 \(cfg.cooldownMinutes) 分鐘", value: configBinding(\.cooldownMinutes), in: 0...120, step: 1)
                    Stepper("單筆逾時 \(cfg.jobTimeoutMinutes) 分鐘", value: configBinding(\.jobTimeoutMinutes), in: 2...60)
                    Toggle("每筆開新對話", isOn: configBinding(\.newChatPerJob))
                    Toggle("加入新工作時清除已完成的工作", isOn: configBinding(\.clearDoneOnAdd))
                }
                .disabled(batch.isRunning)

                Section {
                    if batch.isRunning {
                        Button(role: .destructive) { batch.stop() } label: {
                            Label("停止任務", systemImage: "stop.circle")
                        }
                    } else {
                        Button {
                            if jobs.contains(where: { $0.status == .pending || $0.status == .running || $0.status == .waitingApproval }) {
                                Task { await batch.startChecked() }
                            } else {
                                notice = String(localized: "佇列裡沒有待執行的工作。請先在上方「新增工作」輸入提示詞，按「加入佇列」指派新的任務，再按「開始執行」。")
                            }
                        } label: {
                            Label("開始執行", systemImage: "play.circle")
                        }
                    }
                    if !batch.statusLine.isEmpty {
                        Text(batch.statusLine).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section {
                    if jobs.isEmpty {
                        Text("佇列是空的").foregroundStyle(.secondary)
                    }
                    ForEach(Array(jobs.enumerated()), id: \.element.id) { n, job in
                        SwipeToDeleteRow(enabled: job.status != .running && job.status != .waitingApproval,
                                         onTap: { showing = job },
                                         onDelete: { batch.delete(job.id) }) {
                            JobRow(index: n + 1, job: job)
                        }
                    }
                } header: {
                    HStack {
                        Text("佇列（\(jobs.count)）")
                        Spacer()
                        let done = jobs.filter { $0.status == .done }.count
                        let failed = jobs.filter { $0.status == .failed }.count
                        Text("完成 \(done)・失敗 \(failed)")
                    }
                }

                Section {
                    Button {
                        let text = batch.exportMarkdown()
                        UIPasteboard.general.string = text
                        if let url = Self.writeExport(text) { exportFile = ExportFile(url: url) }
                        store.show(String(localized: "已複製結果文字，可直接貼到 LINE 等 App"))
                    } label: {
                        Label("匯出結果（Markdown）", systemImage: "square.and.arrow.up")
                    }
                    .disabled(!jobs.contains { $0.status == .done || $0.status == .failed })
                    Button { batch.retryFailed() } label: { Label("重試失敗的工作", systemImage: "arrow.clockwise") }
                        .disabled(batch.isRunning || !jobs.contains { $0.status == .failed })
                    Button { batch.removeFinished() } label: { Label("移除已完成與失敗的工作", systemImage: "checkmark.circle") }
                        .disabled(!jobs.contains { $0.status == .done || $0.status == .failed })
                    Button(role: .destructive) { confirmClear = true } label: { Label("清空佇列", systemImage: "trash") }
                        .disabled(batch.isRunning || jobs.isEmpty)
                }
            }
            .toastOverlay(store)
            .scrollDismissesKeyboard(.interactively)
            .sheet(item: $exportFile) { f in ActivityView(items: [f.url]) }
            .connectivityAlert(store.reach)
            .alert("提示", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("知道了", role: .cancel) { notice = nil }
            } message: {
                Text(notice ?? "")
            }
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("收起鍵盤") { hideKeyboard() }
                }
            }
            .navigationTitle("多帳號批次任務")
            .onAppear { batch.pruneSelection() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $showing) { job in
                JobDetailView(job: jobs.first { $0.id == job.id } ?? job)
                    .environmentObject(batch)
            }
            .confirmationDialog("清空佇列中的所有工作與結果？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空", role: .destructive) { batch.removeAll() }
            }
        }
    }

    /// Writes the results to a dated .md file (e.g. Muse-batch-20270102-1704.md) so the
    /// share sheet and Files get a real name and extension instead of "文字".
    static func writeExport(_ text: String) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmm"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("exports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Muse-batch-\(f.string(from: Date())).md")
        do {
            try text.data(using: .utf8)?.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// SwiftUI focus alone doesn't always let go of a TextEditor inside a List.
    private func hideKeyboard() {
        inputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Ticked accounts that still exist.
    private var tickedCount: Int {
        let ids = Set(store.accounts.map(\.id))
        return Set(cfg.accountIds).intersection(ids).count
    }

    /// Accounts that get a job in "each account once" mode: the ticked ones, or every signed-in one.
    private var eachAccountTargets: [AccountRecord] {
        store.sortedAccounts.filter { acc in
            acc.authState != "logged_out" && (cfg.accountIds.isEmpty || cfg.accountIds.contains(acc.id))
        }
    }

    private var splitHint: String {
        switch AccountRouting.SplitMode(rawValue: splitMode) ?? .whole {
        case .whole: return String(localized: "整段文字當成 1 筆工作，空行會保留，適合從其他 AI 複製來的長提示詞。")
        case .eachAccount: return String(localized: "同一段提示詞讓下方勾選的每個帳號各做一次（未勾選時為所有已登入帳號）；同時執行的數量依「同時執行」設定。某個帳號失敗不影響其他帳號。")
        case .perLine: return String(localized: "每一行是 1 筆工作，空行會略過。")
        case .paragraphs: return String(localized: "以空行分段，每段是 1 筆工作。")
        case .repeated: return String(localized: "同一段提示詞重複排入多筆，由額度最多的帳號輪流執行。")
        }
    }

    private func quotaText(_ acc: AccountRecord) -> String {
        if acc.authState == "logged_out" { return String(localized: "未登入") }
        if let r = acc.remainingPercent {
            if r < 5, let e = acc.quota?.extraRemainingPercent, e > 0 { return String(localized: "剩餘 \(r)%・備用 \(e)%") }
            return String(localized: "剩餘 \(r)%")
        }
        return String(localized: "額度未知")
    }

    private func selectionBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { cfg.accountIds.contains(id) },
            set: { on in
                batch.updateConfig { c in
                    if on { if !c.accountIds.contains(id) { c.accountIds.append(id) } } else { c.accountIds.removeAll { $0 == id } }
                }
            }
        )
    }

    private func configBinding<T>(_ key: WritableKeyPath<BatchConfig, T>) -> Binding<T> {
        Binding(get: { cfg[keyPath: key] }, set: { v in batch.updateConfig { $0[keyPath: key] = v } })
    }
}

private struct JobRow: View {
    let index: Int
    let job: BatchJob

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Group {
                if job.status == .running {
                    // Spinner while Muse is working on this job.
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: icon).foregroundStyle(color)
                }
            }
            .frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(index). \(job.prompt)").lineLimit(2)
                HStack(spacing: 6) {
                    Text(job.statusText).foregroundStyle(color)
                    if let alias = job.accountAlias ?? job.pinnedAlias { Text("・\(alias)") }
                    if job.status == .running, let started = job.startedAtMs {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text("・已執行 \(Self.elapsed(from: started, now: ctx.date))")
                                .monospacedDigit()
                        }
                    }
                }
                .font(.caption)
                if job.status == .done && !job.output.isEmpty {
                    // A peek at the reply, so finished jobs can be read while others still run.
                    Text(String(job.output.prefix(160)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                if let err = job.error, job.status != .done {
                    Text(err).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .contentShape(Rectangle())
    }

    static func elapsed(from startMs: Int64, now: Date) -> String {
        let secs = max(0, Int(now.timeIntervalSince1970) - Int(startMs / 1000))
        return String(format: "%d:%02d", secs / 60, secs % 60)
    }

    private var icon: String {
        switch job.status {
        case .pending: return "clock"
        case .running: return "arrow.triangle.2.circlepath"
        case .waitingApproval: return "hand.raised"
        case .done: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch job.status {
        case .pending: return .secondary
        case .running: return .blue
        case .waitingApproval: return .orange
        case .done: return .green
        case .failed: return .red
        }
    }
}

extension BatchView {
    static var emptyPromptNotice: String {
        String(localized: "請先在「新增工作」輸入要交給 Muse 的提示詞（任務內容），再按「加入佇列」。")
    }
}

private struct JobDetailView: View {
    let job: BatchJob
    @EnvironmentObject var batch: BatchRunner
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var editing: Bool
    @State private var showAll = false
    @State private var newestFirst = true
    @State private var promptCopied = false
    private static let previewLimit = 1200

    /// Paragraphs of the reply, newest first when asked, cut to the preview length.
    private var replyShown: String {
        let text = job.output
        let long = text.count > Self.previewLimit
        let ordered: String
        if long && newestFirst {
            ordered = text.components(separatedBy: "\n\n").reversed().joined(separator: "\n\n")
        } else {
            ordered = text
        }
        if showAll || ordered.count <= Self.previewLimit { return ordered }
        return String(ordered.prefix(Self.previewLimit)) + "…"
    }

    private var editable: Bool { job.status != .running && job.status != .waitingApproval }
    private var changed: Bool {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && t != job.prompt
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if editable {
                        TextEditor(text: $draft)
                            .frame(minHeight: 160)
                            .focused($editing)
                    } else {
                        Text(job.prompt).textSelection(.enabled)
                    }
                    Button {
                        let text = editable ? draft : job.prompt
                        UIPasteboard.general.string = text.isEmpty ? job.prompt : text
                        promptCopied = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                    } label: {
                        Label(promptCopied ? "已複製提示詞" : "複製提示詞",
                              systemImage: promptCopied ? "checkmark" : "doc.on.doc")
                    }
                } header: {
                    Text("提示詞")
                } footer: {
                    if editable {
                        Text(job.status == .pending
                             ? String(localized: "可直接修改，按「儲存」後生效。")
                             : String(localized: "修改後按「儲存並重新排入」，這筆工作會回到佇列重新執行。"))
                    } else {
                        Text("執行中的工作不能修改。")
                    }
                }
                Section("狀態") {
                    LabeledContent("狀態", value: job.statusText)
                    LabeledContent("帳號", value: job.accountAlias ?? job.pinnedAlias ?? "—")
                    if let err = job.error { Text(err).foregroundStyle(.secondary) }
                }
                if !job.output.isEmpty {
                    Section("回覆") {
                        // Long text makes the sheet slow to open; show a short part until asked.
                        let long = job.output.count > Self.previewLimit
                        if long {
                            Picker("順序", selection: $newestFirst) {
                                Text("最新在上").tag(true)
                                Text("原始順序").tag(false)
                            }
                            .pickerStyle(.segmented)
                        }
                        Text(replyShown)
                        if long && !showAll {
                            Button("顯示完整回覆（\(job.output.count) 字）") { showAll = true }
                        }
                        Button { UIPasteboard.general.string = job.output } label: { Label("複製回覆", systemImage: "doc.on.doc") }
                    }
                }
            }
            .navigationTitle("工作內容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("關閉") { dismiss() } }
                if editable {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(job.status == .pending ? String(localized: "儲存") : String(localized: "儲存並重新排入")) {
                            batch.updatePrompt(job.id, to: draft)
                            dismiss()
                        }
                        .disabled(!changed)
                    }
                }
            }
            .onAppear { draft = job.prompt }
        }
    }
}

/// Swipe left to show Delete; keep swiping a little past the button (or tap it) to delete.
/// Lighter than the system full swipe, which needs a drag across most of the row.
struct SwipeToDeleteRow<Content: View>: View {
    let enabled: Bool
    let onTap: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var offset: CGFloat = 0
    @State private var settled: CGFloat = 0
    @State private var armed = false
    private let buttonWidth: CGFloat = 76
    private let deleteAt: CGFloat = 150

    var body: some View {
        ZStack(alignment: .trailing) {
            if offset < 0 {
                Button(role: .destructive) { delete() } label: {
                    Label("刪除", systemImage: "trash")
                        .labelStyle(.iconOnly)
                        .font(.title3)
                        .foregroundStyle(.white)
                        .frame(width: max(buttonWidth, -offset - 8), height: 44)
                        .background(Color.red, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .background(Color(.secondarySystemGroupedBackground))
                .offset(x: offset)
                .onTapGesture {
                    if settled != 0 { close() } else { onTap() }
                }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 18, coordinateSpace: .local)
                .onChanged { g in
                    guard enabled, abs(g.translation.width) > abs(g.translation.height) else { return }
                    offset = min(0, settled + g.translation.width)
                    let nowArmed = -offset >= deleteAt
                    if nowArmed != armed {
                        armed = nowArmed
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    }
                }
                .onEnded { _ in
                    guard enabled else { return }
                    if -offset >= deleteAt {
                        delete()
                    } else if -offset > 36 {
                        withAnimation(.spring(duration: 0.25)) { offset = -buttonWidth - 8; settled = offset }
                    } else {
                        close()
                    }
                }
        )
    }

    private func close() {
        armed = false
        withAnimation(.spring(duration: 0.25)) { offset = 0; settled = 0 }
    }

    private func delete() {
        withAnimation(.easeOut(duration: 0.2)) { offset = -600 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            onDelete()
            offset = 0; settled = 0; armed = false
        }
    }
}

struct ExportFile: Identifiable {
    let url: URL
    var id: String { url.path }
}

/// System share sheet for files.
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
