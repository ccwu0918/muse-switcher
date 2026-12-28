import Foundation
import UIKit

/// Multi-account batch pipeline (多帳號批次產線): a queue of prompts sent to the
/// selected accounts, best quota first, a few at a time. Runs while the app is in
/// the foreground; the screen is kept on while it runs.
@MainActor
final class BatchRunner: ObservableObject {
    weak var store: AppStore?

    @Published private(set) var isRunning = false
    @Published private(set) var statusLine = ""

    private var loopTask: Task<Void, Never>?
    private var jobTasks: [String: Task<Void, Never>] = [:]
    private(set) var busyAccounts = Set<String>()
    /// Earliest time each account may take another job (cooldown or usage limit).
    private var availableAtMs: [String: Int64] = [:]
    private var tried: [String: Set<String>] = [:]

    private var config: BatchConfig { store?.state.batchConfig ?? BatchConfig() }

    // MARK: - Queue editing

    func enqueue(_ prompts: [String]) {
        guard let store, !prompts.isEmpty else { return }
        let room = max(0, 200 - store.state.batchJobs.count)
        let jobs = prompts.prefix(room).map { BatchJob(prompt: $0) }
        store.mutate { $0.batchJobs.append(contentsOf: jobs) }
        if jobs.count < prompts.count {
            store.show("佇列最多 200 筆，已加入 \(jobs.count) 筆")
        } else {
            store.show("已加入 \(jobs.count) 筆工作")
        }
    }

    func updateConfig(_ change: (inout BatchConfig) -> Void) {
        store?.mutate { change(&$0.batchConfig) }
    }

    func removeFinished() {
        store?.mutate { $0.batchJobs.removeAll { $0.status == .done || $0.status == .failed } }
    }

    func removeAll() {
        guard !isRunning else { return }
        store?.mutate { $0.batchJobs.removeAll() }
        tried.removeAll()
    }

    func retryFailed() {
        store?.mutate { st in
            for i in st.batchJobs.indices where st.batchJobs[i].status == .failed {
                st.batchJobs[i].status = .pending
                st.batchJobs[i].error = nil
                st.batchJobs[i].accountId = nil
                st.batchJobs[i].accountAlias = nil
            }
        }
        tried.removeAll()
    }

    func delete(_ jobId: String) {
        guard jobTasks[jobId] == nil else { return }
        store?.mutate { $0.batchJobs.removeAll { $0.id == jobId } }
    }

    /// Results of finished jobs as Markdown, for sharing.
    func exportMarkdown() -> String {
        guard let store else { return "" }
        var out = "# Muse 批次產線結果\n\n"
        for (n, job) in store.state.batchJobs.enumerated() where job.status == .done || job.status == .failed {
            out += "## \(n + 1). \(job.statusText)（\(job.accountAlias ?? "—")）\n\n"
            out += "**提示詞**\n\n\(job.prompt)\n\n"
            if job.status == .done {
                out += "**回覆**\n\n\(job.output)\n\n"
            } else {
                out += "**錯誤**：\(job.error ?? "未知")\n\n"
            }
        }
        return out
    }

    // MARK: - Run / stop

    func start() {
        guard let store, !isRunning else { return }
        let hasPending = store.state.batchJobs.contains { $0.status == .pending || $0.status == .running || $0.status == .waitingApproval }
        guard hasPending else {
            store.show("佇列裡沒有等待中的工作")
            return
        }
        // Jobs left "running" by an earlier session go back to the queue.
        store.mutate { st in
            for i in st.batchJobs.indices where st.batchJobs[i].status == .running || st.batchJobs[i].status == .waitingApproval {
                st.batchJobs[i].status = .pending
            }
        }
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        statusLine = "產線執行中"
        loopTask = Task { [weak self] in await self?.loop() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        loopTask?.cancel()
        loopTask = nil
        for t in jobTasks.values { t.cancel() }
        jobTasks.removeAll()
        for id in busyAccounts { store?.pool.release(id) }
        busyAccounts.removeAll()
        store?.mutate { st in
            for i in st.batchJobs.indices where st.batchJobs[i].status == .running || st.batchJobs[i].status == .waitingApproval {
                st.batchJobs[i].status = .pending
            }
        }
        UIApplication.shared.isIdleTimerDisabled = false
        statusLine = "已停止"
    }

    /// iOS pauses web pages in the background, so the pipeline stops when the app leaves the foreground.
    func appActiveChanged(_ active: Bool) {
        if !active && isRunning {
            stop()
            store?.notify(title: "批次產線已暫停", body: "App 進入背景，產線已停止；回到 App 後按「開始」即可繼續。")
        }
    }

    private func loop() async {
        while isRunning && !Task.isCancelled {
            dispatch()
            guard let store else { break }
            let jobs = store.state.batchJobs
            let pending = jobs.filter { $0.status == .pending }
            if pending.isEmpty && jobTasks.isEmpty {
                finish()
                break
            }
            if !pending.isEmpty && jobTasks.isEmpty && !anyAccountCouldRun(pending) {
                failUnrunnable(pending)
                continue
            }
            let running = jobTasks.count
            statusLine = "執行中 \(running) 筆，等待 \(pending.count) 筆"
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    private func finish() {
        guard let store else { return }
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        let done = store.state.batchJobs.filter { $0.status == .done }.count
        let failed = store.state.batchJobs.filter { $0.status == .failed }.count
        statusLine = "完成：成功 \(done) 筆，失敗 \(failed) 筆"
        store.notify(title: "批次產線已完成", body: "成功 \(done) 筆，失敗 \(failed) 筆。")
    }

    private func dispatch() {
        guard let store else { return }
        let cfg = config
        while jobTasks.count < max(1, min(cfg.maxParallel, 4)) {
            guard let job = store.state.batchJobs.first(where: { $0.status == .pending }) else { return }
            guard let acc = AccountRouting.pickBatchAccount(
                store.state.accounts, selected: cfg.accountIds, busy: busyAccounts,
                tried: tried[job.id] ?? [], minRemaining: cfg.minRemainingPercent,
                availableAtMs: availableAtMs, now: nowMs()) else { return }
            busyAccounts.insert(acc.id)
            store.pool.retain(acc.id)
            setJob(job.id) {
                $0.status = .running
                $0.accountId = acc.id
                $0.accountAlias = acc.alias
                $0.startedAtMs = nowMs()
                $0.error = nil
            }
            let jobId = job.id
            jobTasks[jobId] = Task { [weak self] in
                await self?.run(jobId: jobId, prompt: job.prompt, account: acc)
            }
        }
    }

    /// False when no account could ever take these jobs (all tried, signed out or below the floor).
    private func anyAccountCouldRun(_ pending: [BatchJob]) -> Bool {
        guard let store else { return false }
        let cfg = config
        for job in pending {
            if AccountRouting.pickBatchAccount(store.state.accounts, selected: cfg.accountIds, busy: [],
                                               tried: tried[job.id] ?? [], minRemaining: cfg.minRemainingPercent,
                                               availableAtMs: [:], now: nowMs()) != nil {
                return true
            }
        }
        return false
    }

    private func failUnrunnable(_ pending: [BatchJob]) {
        for job in pending {
            setJob(job.id) {
                $0.status = .failed
                $0.error = "沒有可用的帳號（都已登出、額度低於門檻或都試過了）"
                $0.finishedAtMs = nowMs()
            }
        }
    }

    private func setJob(_ id: String, _ change: (inout BatchJob) -> Void) {
        store?.mutate { st in
            if let i = st.batchJobs.firstIndex(where: { $0.id == id }) { change(&st.batchJobs[i]) }
        }
    }

    private enum Outcome {
        case done(String)
        case failed(String)
        case retryElsewhere(String, cooldownMs: Int64)
    }

    private func run(jobId: String, prompt: String, account: AccountRecord) async {
        let outcome = await execute(prompt: prompt, account: account)
        guard let store else { return }
        busyAccounts.remove(account.id)
        jobTasks[jobId] = nil
        store.pool.release(account.id)
        let cooldown = Int64(max(0, config.cooldownMinutes)) * 60_000
        if Task.isCancelled || !isRunning { return }
        switch outcome {
        case .done(let text):
            availableAtMs[account.id] = nowMs() + cooldown
            setJob(jobId) {
                $0.status = .done
                $0.output = text
                $0.finishedAtMs = nowMs()
            }
        case .failed(let why):
            availableAtMs[account.id] = nowMs() + cooldown
            setJob(jobId) {
                $0.status = .failed
                $0.error = why
                $0.finishedAtMs = nowMs()
            }
        case .retryElsewhere(let why, let cd):
            availableAtMs[account.id] = nowMs() + max(cooldown, cd)
            tried[jobId, default: []].insert(account.id)
            setJob(jobId) {
                $0.status = .pending
                $0.error = "「\(account.alias)」：\(why)，改派其他帳號"
                $0.accountId = nil
                $0.accountAlias = nil
            }
        }
        store.pool.probeQuota(accountId: account.id, force: true)
    }

    private func execute(prompt: String, account: AccountRecord) async -> Outcome {
        guard let store else { return .failed("App 狀態遺失") }
        let pool = store.pool
        let id = account.id
        _ = pool.webView(for: account, load: false)
        if config.newChatPerJob || !pool.isPageReady(id) {
            pool.loadHome(account)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        guard await pool.waitForComposer(id, timeout: 45) else {
            if store.account(id)?.authState == "logged_out" {
                return .retryElsewhere("帳號未登入", cooldownMs: 30 * 60_000)
            }
            return .retryElsewhere("頁面載入逾時或找不到輸入欄位", cooldownMs: 5 * 60_000)
        }
        if Task.isCancelled { return .failed("已取消") }
        let baseline = (await pool.call(id, "__museIosMessageCount") as? Int) ?? 0
        guard await pool.fillComposer(id, text: prompt) else {
            return .retryElsewhere("無法填入提示詞", cooldownMs: 5 * 60_000)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        var sent = false
        for _ in 0..<15 {
            if (await pool.call(id, "__museIosSubmit") as? String) == "ok" { sent = true; break }
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        guard sent else { return .retryElsewhere("找不到可按的傳送按鈕", cooldownMs: 5 * 60_000) }

        let startedAt = Date()
        let timeout = TimeInterval(max(1, config.jobTimeoutMinutes) * 60)
        var sawWorking = false
        var idleSince: Date?
        var waitingApproval = false
        while Date().timeIntervalSince(startedAt) < timeout {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled || !isRunning { return .failed("已停止") }
            if (await pool.call(id, "__museIosLimitHit") as? Bool) == true {
                return .retryElsewhere("已達使用上限", cooldownMs: 6 * 3600_000)
            }
            let needsApproval = store.account(id)?.botState == "needs_auth"
            if needsApproval != waitingApproval {
                waitingApproval = needsApproval
                setJobStatus(id: id, approval: needsApproval)
                if needsApproval {
                    store.notify(title: "批次工作等待核准", body: "「\(account.alias)」的工作需要你確認工具權限。")
                }
            }
            if needsApproval { idleSince = nil; continue }
            let generating = (await pool.call(id, "__museIosIsGenerating") as? Bool) == true
            if generating {
                sawWorking = true
                idleSince = nil
                continue
            }
            let count = (await pool.call(id, "__museIosMessageCount") as? Int) ?? 0
            let progressed = sawWorking || count > baseline
            if progressed {
                if idleSince == nil { idleSince = Date() }
                if let s = idleSince, Date().timeIntervalSince(s) >= 5 {
                    let reply = (await pool.call(id, "__museIosLastReply") as? String) ?? ""
                    return .done(reply.trimmedReply)
                }
            } else if Date().timeIntervalSince(startedAt) > 90 {
                return .failed("送出後沒有偵測到回覆")
            }
        }
        let partial = (await pool.call(id, "__museIosLastReply") as? String) ?? ""
        return .failed(partial.isEmpty ? "等待回覆逾時" : "等待回覆逾時（已取得部分內容）")
    }

    private func setJobStatus(id accountId: String, approval: Bool) {
        store?.mutate(persist: false) { st in
            for i in st.batchJobs.indices where st.batchJobs[i].accountId == accountId
                && (st.batchJobs[i].status == .running || st.batchJobs[i].status == .waitingApproval) {
                st.batchJobs[i].status = approval ? .waitingApproval : .running
            }
        }
    }
}

private extension String {
    /// Replies are kept exactly as Muse wrote them, minus outer whitespace.
    var trimmedReply: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
