import SwiftUI

/// 多帳號批次產線: paste prompts, pick accounts and limits, run, read results.
struct BatchView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var batch: BatchRunner
    @Environment(\.dismiss) private var dismiss

    @State private var input = ""
    @State private var splitMode = 0
    @State private var repeatCount = 3
    @State private var showing: BatchJob?
    @State private var confirmClear = false

    private var jobs: [BatchJob] { store.state.batchJobs }
    private var cfg: BatchConfig { store.state.batchConfig }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("把多筆提示詞排入佇列，自動分派給選定的帳號（額度最多的優先），等每筆回覆完成後記錄結果。執行期間請讓 App 留在前景，螢幕會保持開啟；App 進入背景時產線會自動暫停。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("新增工作") {
                    TextEditor(text: $input)
                        .frame(minHeight: 120)
                        .font(.body)
                        .overlay(alignment: .topLeading) {
                            if input.isEmpty {
                                Text("貼上提示詞…").foregroundStyle(.tertiary).padding(.top, 8).padding(.leading, 4)
                                    .allowsHitTesting(false)
                            }
                        }
                    Picker("切分方式", selection: $splitMode) {
                        Text("每行一筆").tag(0)
                        Text("空行分段").tag(1)
                        Text("重複執行").tag(2)
                    }
                    .pickerStyle(.segmented)
                    if splitMode == 2 {
                        Stepper("重複 \(repeatCount) 次", value: $repeatCount, in: 1...50)
                    }
                    let preview = AccountRouting.splitPrompts(input, mode: splitMode, repeatCount: repeatCount)
                    Button {
                        batch.enqueue(preview)
                        input = ""
                    } label: {
                        Label("加入佇列（\(preview.count) 筆）", systemImage: "plus.circle")
                    }
                    .disabled(preview.isEmpty)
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
                    Text(cfg.accountIds.isEmpty ? "未勾選時使用所有已登入的帳號。" : "只使用勾選的 \(cfg.accountIds.count) 個帳號。")
                }

                Section("分派規則") {
                    Stepper("同時執行 \(cfg.maxParallel) 筆", value: configBinding(\.maxParallel), in: 1...4)
                    Stepper("額度低於 \(cfg.minRemainingPercent)% 不派工", value: configBinding(\.minRemainingPercent), in: 1...90, step: 5)
                    Stepper("同一帳號間隔 \(cfg.cooldownMinutes) 分鐘", value: configBinding(\.cooldownMinutes), in: 0...120, step: 1)
                    Stepper("單筆逾時 \(cfg.jobTimeoutMinutes) 分鐘", value: configBinding(\.jobTimeoutMinutes), in: 2...60)
                    Toggle("每筆開新對話", isOn: configBinding(\.newChatPerJob))
                }
                .disabled(batch.isRunning)

                Section {
                    if batch.isRunning {
                        Button(role: .destructive) { batch.stop() } label: {
                            Label("停止產線", systemImage: "stop.circle")
                        }
                    } else {
                        Button { batch.start() } label: {
                            Label("開始執行", systemImage: "play.circle")
                        }
                        .disabled(!jobs.contains { $0.status == .pending })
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
                        Button { showing = job } label: { JobRow(index: n + 1, job: job) }
                            .buttonStyle(.plain)
                            .swipeActions {
                                if job.status != .running && job.status != .waitingApproval {
                                    Button(role: .destructive) { batch.delete(job.id) } label: { Label("刪除", systemImage: "trash") }
                                }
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
                    ShareLink(item: batch.exportMarkdown(), preview: SharePreview("Muse 批次產線結果")) {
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
            .navigationTitle("多帳號批次產線")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .sheet(item: $showing) { job in
                JobDetailView(job: jobs.first { $0.id == job.id } ?? job)
            }
            .confirmationDialog("清空佇列中的所有工作與結果？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清空", role: .destructive) { batch.removeAll() }
            }
        }
    }

    private func quotaText(_ acc: AccountRecord) -> String {
        if acc.authState == "logged_out" { return "未登入" }
        if let r = acc.remainingPercent { return "剩餘 \(r)%" }
        return "額度未知"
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
            Image(systemName: icon).foregroundStyle(color).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(index). \(job.prompt)").lineLimit(2)
                HStack(spacing: 6) {
                    Text(job.statusText).foregroundStyle(color)
                    if let alias = job.accountAlias { Text("・\(alias)") }
                }
                .font(.caption)
                if let err = job.error, job.status != .done {
                    Text(err).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
        .contentShape(Rectangle())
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

private struct JobDetailView: View {
    let job: BatchJob
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("提示詞") { Text(job.prompt).textSelection(.enabled) }
                Section("狀態") {
                    LabeledContent("狀態", value: job.statusText)
                    LabeledContent("帳號", value: job.accountAlias ?? "—")
                    if let err = job.error { Text(err).foregroundStyle(.secondary) }
                }
                if !job.output.isEmpty {
                    Section("回覆") {
                        Text(job.output).textSelection(.enabled)
                        Button { UIPasteboard.general.string = job.output } label: { Label("複製回覆", systemImage: "doc.on.doc") }
                    }
                }
            }
            .navigationTitle("工作內容")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}
