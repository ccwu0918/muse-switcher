import Foundation
import UIKit

/// Multi-account batch pipeline (多帳號批次任務): a queue of prompts sent to the
/// selected accounts, best quota first, a few at a time. Runs while the app is in
/// the foreground; the screen is kept on while it runs.
@MainActor
final class BatchRunner: ObservableObject {
    weak var store: AppStore?

    @Published private(set) var isRunning = false
    @Published private(set) var statusLine = ""
    /// Bumped on every stop: a run started before it must not touch the new session's
    /// bookkeeping (it used to free slots of the restarted jobs, so more than the
    /// parallel limit ran after returning from the background).
    private var generation = 0

    private var loopTask: Task<Void, Never>?
    private var jobTasks: [String: Task<Void, Never>] = [:]
    private(set) var busyAccounts = Set<String>()
    /// Earliest time each account may take another job (cooldown or usage limit).
    private var availableAtMs: [String: Int64] = [:]
    private var tried: [String: Set<String>] = [:]
    /// Why each account gave up on a job, shown when no account is left.
    private var reasons: [String: [String]] = [:]

    private var config: BatchConfig { store?.state.batchConfig ?? BatchConfig() }

    // MARK: - Queue editing

    /// With "clear finished jobs when adding" on, finished jobs leave the queue first.
    private func clearDoneIfWanted() {
        guard let store, store.state.batchConfig.clearDoneOnAdd else { return }
        store.mutate { $0.batchJobs.removeAll { $0.status == .done } }
    }

    func enqueue(_ prompts: [String]) {
        guard let store, !prompts.isEmpty else { return }
        clearDoneIfWanted()
        let room = max(0, 200 - store.state.batchJobs.count)
        let jobs = prompts.prefix(room).map { BatchJob(prompt: $0) }
        store.mutate { $0.batchJobs.append(contentsOf: jobs) }
        if jobs.count < prompts.count {
            store.show(String(localized: "佇列最多 200 筆，已加入 \(jobs.count) 筆"))
        } else {
            store.show(String(localized: "已加入 \(jobs.count) 筆工作"))
        }
    }

    /// "Each account once": the same prompt as one job per account, each pinned to its account.
    func enqueueEachAccount(_ prompt: String, accounts: [AccountRecord]) {
        guard let store, !accounts.isEmpty else { return }
        clearDoneIfWanted()
        let room = max(0, 200 - store.state.batchJobs.count)
        let jobs = accounts.prefix(room).map { acc -> BatchJob in
            var job = BatchJob(prompt: prompt)
            job.pinnedAccountId = acc.id
            job.pinnedAlias = acc.alias
            return job
        }
        store.mutate { $0.batchJobs.append(contentsOf: jobs) }
        store.show(String(localized: "已為 \(jobs.count) 個帳號各加入 1 筆工作"))
    }

    /// Changes a job's prompt. A finished or failed job goes back to the queue.
    func updatePrompt(_ jobId: String, to text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, jobTasks[jobId] == nil else { return }
        setJob(jobId) { job in
            guard job.status != .running && job.status != .waitingApproval else { return }
            if job.prompt != trimmed && job.status == .pending && job.submittedAtMs != nil {
                // A changed prompt is a new request: send it again instead of watching the old one.
                job.accountId = nil
                job.accountAlias = nil
            }
            if job.prompt != trimmed {
                job.submittedAtMs = nil
                job.conversationURL = nil
            }
            job.prompt = trimmed
            if job.status == .done || job.status == .failed {
                job.status = .pending
                job.output = ""
                job.error = nil
                job.accountId = nil
                job.accountAlias = nil
                job.startedAtMs = nil
                job.finishedAtMs = nil
            }
        }
        tried[jobId] = nil
        reasons[jobId] = nil
        store?.show(String(localized: "已更新工作內容"))
    }

    func updateConfig(_ change: (inout BatchConfig) -> Void) {
        store?.mutate { change(&$0.batchConfig) }
    }

    /// Drops ticked accounts that no longer exist (deleted or re-imported under a new id);
    /// they made the count wrong and could leave no account to dispatch to.
    func pruneSelection() {
        guard let store else { return }
        let ids = Set(store.state.accounts.map(\.id))
        let cfg = store.state.batchConfig
        var seen = Set<String>()
        let kept = cfg.accountIds.filter { ids.contains($0) && seen.insert($0).inserted }
        if kept != cfg.accountIds { updateConfig { $0.accountIds = kept } }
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
                st.batchJobs[i].submittedAtMs = nil
                st.batchJobs[i].conversationURL = nil
            }
        }
        tried.removeAll()
        reasons.removeAll()
    }

    func delete(_ jobId: String) {
        guard jobTasks[jobId] == nil else { return }
        store?.mutate { $0.batchJobs.removeAll { $0.id == jobId } }
    }

    /// Results of finished jobs as Markdown, for sharing.
    func exportMarkdown() -> String {
        guard let store else { return "" }
        var out = String(localized: "# Muse 批次任務結果\n\n")
        for (n, job) in store.state.batchJobs.enumerated() where job.status == .done || job.status == .failed {
            out += String(localized: "## \(n + 1). \(job.statusText)（\(job.accountAlias ?? "—")）\n\n")
            out += String(localized: "**提示詞**\n\n\(job.prompt)\n\n")
            if job.status == .done {
                out += String(localized: "**回覆**\n\n\(job.output)\n\n")
            } else {
                out += String(localized: "**錯誤**：\(job.error ?? String(localized: "未知"))\n\n")
            }
        }
        return out
    }

    // MARK: - Run / stop

    /// Checks that Muse is reachable first (see ConnectivityGuard), then starts.
    func startChecked() async {
        guard let store else { return }
        statusLine = String(localized: "正在檢查 Muse 連線…")
        let st = await store.reach.check()
        guard st == .reachable else {
            statusLine = String(localized: "無法連線到 Muse，已暫停")
            store.reach.showAlert = true
            return
        }
        statusLine = ""
        start()
    }

    func start() {
        guard let store, !isRunning else { return }
        guard !store.reach.isPaused else {
            statusLine = String(localized: "無法連線到 Muse，已暫停")
            return
        }
        let hasPending = store.state.batchJobs.contains { $0.status == .pending || $0.status == .running || $0.status == .waitingApproval }
        guard hasPending else {
            store.show(String(localized: "佇列裡沒有等待中的工作"))
            return
        }
        // Jobs left "running" by an earlier session go back to the queue. One whose prompt
        // was already sent stays on its account and is watched, not sent again.
        store.mutate { st in
            for i in st.batchJobs.indices where st.batchJobs[i].status == .running || st.batchJobs[i].status == .waitingApproval {
                st.batchJobs[i].status = .pending
                if st.batchJobs[i].submittedAtMs == nil {
                    st.batchJobs[i].accountId = nil
                    st.batchJobs[i].accountAlias = nil
                }
            }
        }
        pruneSelection()
        store.requestNotificationPermissionIfNeeded()
        pausedByBackground = false
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        statusLine = String(localized: "任務執行中")
        loopTask = Task { [weak self] in await self?.loop() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation += 1
        loopTask?.cancel()
        loopTask = nil
        for t in jobTasks.values { t.cancel() }
        jobTasks.removeAll()
        for id in busyAccounts { store?.pool.release(id) }
        busyAccounts.removeAll()
        store?.mutate { st in
            for i in st.batchJobs.indices where st.batchJobs[i].status == .running || st.batchJobs[i].status == .waitingApproval {
                st.batchJobs[i].status = .pending
                if st.batchJobs[i].submittedAtMs == nil {
                    st.batchJobs[i].accountId = nil
                    st.batchJobs[i].accountAlias = nil
                }
            }
        }
        UIApplication.shared.isIdleTimerDisabled = false
        statusLine = String(localized: "已停止")
    }

    // MARK: - Background

    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pauseTask: Task<Void, Never>?
    private var pausedByBackground = false

    /// A screenshot, Control Center or a notification only makes the app inactive; the
    /// batch keeps going. When the app really goes to the background, iOS soon suspends
    /// web pages, so the batch pauses after a short grace period (cancelled if you come
    /// back in time) and resumes by itself when you return. Jobs already sent are watched
    /// on their accounts, not sent again.
    func backgroundChanged(_ inBackground: Bool) {
        if inBackground {
            guard isRunning, pauseTask == nil else { return }
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "MuseBatch") { [weak self] in
                Task { @MainActor in self?.pauseForBackground() }
            }
            pauseTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled else { return }
                self?.pauseForBackground()
            }
        } else {
            pauseTask?.cancel()
            pauseTask = nil
            endBackgroundTask()
            if pausedByBackground {
                pausedByBackground = false
                start()
                if isRunning { store?.show(String(localized: "已回到 App，批次任務自動繼續；已送出的工作只會接續確認，不會重送")) }
            }
        }
    }

    private func pauseForBackground() {
        pauseTask?.cancel()
        pauseTask = nil
        if isRunning {
            stop()
            pausedByBackground = true
            store?.notify(title: String(localized: "批次任務已暫停"),
                          body: String(localized: "App 在背景，任務已暫停；回到 App 會自動繼續，已送出的工作不會重送。"))
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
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
            // A job that no account could ever take (all tried, signed out or below the
            // floor) fails on its own; the other jobs keep going on their accounts.
            let stuck = pending.filter { !couldEverRun($0) }
            if !stuck.isEmpty {
                failUnrunnable(stuck)
                continue
            }
            let running = jobTasks.count
            statusLine = String(localized: "執行中 \(running) 筆，等待 \(pending.count) 筆")
            try? await Task.sleep(nanoseconds: 1_500_000_000)
        }
    }

    private func finish() {
        guard let store else { return }
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        let done = store.state.batchJobs.filter { $0.status == .done }.count
        let failed = store.state.batchJobs.filter { $0.status == .failed }.count
        statusLine = String(localized: "完成：成功 \(done) 筆，失敗 \(failed) 筆")
        UINotificationFeedbackGenerator().notificationOccurred(failed == 0 ? .success : .warning)
        store.notify(title: String(localized: "批次任務已完成"), body: String(localized: "成功 \(done) 筆，失敗 \(failed) 筆。"), alwaysBanner: true)
    }

    private func dispatch() {
        guard let store else { return }
        let cfg = config
        let limit = max(1, min(cfg.maxParallel, 4))
        // Walk the queue in order; a job whose account is busy or cooling down is
        // skipped for now so the jobs behind it can still start on other accounts.
        for job in store.state.batchJobs where job.status == .pending {
            if jobTasks.count >= limit { return }
            let resume = job.submittedAtMs != nil && job.accountId != nil
            guard let acc = resume
                ? AccountRouting.pickBatchAccount(store.state.accounts, selected: [], busy: busyAccounts,
                                                  tried: [], minRemaining: 0, availableAtMs: [:], now: nowMs(),
                                                  pinned: job.accountId)
                : AccountRouting.pickBatchAccount(
                    store.state.accounts, selected: cfg.accountIds, busy: busyAccounts,
                    tried: tried[job.id] ?? [], minRemaining: cfg.minRemainingPercent,
                    availableAtMs: availableAtMs, now: nowMs(), pinned: job.pinnedAccountId) else { continue }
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
            let pinned = job.pinnedAccountId != nil
            let gen = generation
            jobTasks[jobId] = Task { [weak self] in
                await self?.run(jobId: jobId, prompt: job.prompt, account: acc, pinned: pinned,
                                resume: resume, savedURL: job.conversationURL, generation: gen)
            }
        }
    }

    /// False when no account could ever take this job (all tried, signed out or below the floor).
    private func couldEverRun(_ job: BatchJob) -> Bool {
        guard let store else { return false }
        if job.submittedAtMs != nil, let acc = job.accountId {
            return store.account(acc).map { $0.authState != "logged_out" } ?? false
        }
        let cfg = config
        return AccountRouting.pickBatchAccount(store.state.accounts, selected: cfg.accountIds, busy: [],
                                               tried: tried[job.id] ?? [], minRemaining: cfg.minRemainingPercent,
                                               availableAtMs: [:], now: nowMs(), pinned: job.pinnedAccountId) != nil
    }

    private func failUnrunnable(_ pending: [BatchJob]) {
        for job in pending {
            let reason: String
            if let alias = job.pinnedAlias {
                reason = job.error ?? String(localized: "「\(alias)」無法執行（已登出或額度低於門檻）")
            } else {
                if let tries = reasons[job.id], !tries.isEmpty {
                    reason = String(localized: "所有帳號都試過了：\(tries.joined(separator: String(localized: "；")))")
                } else {
                    reason = String(localized: "沒有可用的帳號（都已登出、額度低於門檻或都試過了）")
                }
            }
            setJob(job.id) {
                $0.status = .failed
                $0.error = reason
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

    private func run(jobId: String, prompt: String, account: AccountRecord, pinned: Bool,
                     resume: Bool, savedURL: String?, generation gen: Int) async {
        let outcome = await execute(jobId: jobId, prompt: prompt, account: account, pinned: pinned,
                                    resume: resume, savedURL: savedURL.flatMap(URL.init(string:)))
        guard let store, gen == generation else { return }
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
                $0.output = BatchJob.capped(text)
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
            reasons[jobId, default: []].append(String(localized: "「\(account.alias)」\(why)"))
            setJob(jobId) {
                $0.status = .pending
                $0.error = pinned ? String(localized: "「\(account.alias)」：\(why)") : String(localized: "「\(account.alias)」：\(why)，改派其他帳號")
                $0.accountId = nil
                $0.accountAlias = nil
                $0.submittedAtMs = nil
                $0.conversationURL = nil
            }
        }
        store.pool.probeQuota(accountId: account.id, force: true)
    }

    private func execute(jobId: String, prompt: String, account: AccountRecord, pinned: Bool,
                         resume: Bool, savedURL: URL?) async -> Outcome {
        guard let store else { return .failed(String(localized: "App 狀態遺失")) }
        let pool = store.pool
        let id = account.id
        _ = pool.webView(for: account, load: false)
        pool.parkIfDetached(id)

        // A job whose prompt was already sent: reopen its conversation and look for it.
        var alreadySent = false
        if resume {
            if let savedURL, pool.currentURL(id)?.absoluteString != savedURL.absoluteString {
                pool.load(account, url: savedURL)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            } else if !pool.isPageReady(id) && savedURL == nil {
                pool.loadHome(account)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard await pool.waitForComposer(id, timeout: 45) else {
                return .failed(String(localized: "已送出，但重新開啟對話時頁面逾時；未重送，請到帳號內查看"))
            }
            // Give a long conversation a moment to render its messages.
            for _ in 0..<6 {
                if (await pool.call(id, "__museIosPageHasPrompt", prompt) as? Bool) == true { alreadySent = true; break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        } else if config.newChatPerJob || !pool.isPageReady(id) {
            pool.loadHome(account)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if !resume {
            guard await pool.waitForComposer(id, timeout: 45) else {
                if store.account(id)?.authState == "logged_out" {
                    return .retryElsewhere(String(localized: "帳號未登入"), cooldownMs: 30 * 60_000)
                }
                return .retryElsewhere(String(localized: "頁面載入逾時或找不到輸入欄位"), cooldownMs: 5 * 60_000)
            }
        }
        if Task.isCancelled { return .failed(String(localized: "已取消")) }
        pool.parkIfDetached(id)
        // Muse may still be "warming up" or "connecting"; a message typed then is dropped.
        var warmWait = 0
        while warmWait < 30, (await pool.call(id, "__museIosIsWarming") as? Bool) == true {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            warmWait += 1
            if Task.isCancelled || !isRunning { return .failed(String(localized: "已停止")) }
        }
        // A usage-limit notice already on the page (for example "weekly quota used up"
        // while Muse keeps replying from the backup quota) is not a reason to give up.
        let limitOnPage = (await pool.call(id, "__museIosLimitHit") as? Bool) == true
        let limitShownBefore = alreadySent || limitOnPage

        if !alreadySent {
            guard await pool.fillComposer(id, text: prompt) else {
                return notSent(String(localized: "無法填入提示詞"), pinned: pinned)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            var clicked = false
            for _ in 0..<15 {
                if (await pool.call(id, "__museIosSubmit") as? String) == "ok" { clicked = true; break }
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            guard clicked else { return notSent(String(localized: "找不到可按的傳送按鈕"), pinned: pinned) }
            // Clicking Send isn't proof: the message must show up in the conversation.
            var confirmed = false
            for _ in 0..<12 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if Task.isCancelled || !isRunning { return .failed(String(localized: "已停止")) }
                if let st = await pageStatus(pool, id, prompt), st.sent { confirmed = true; break }
            }
            guard confirmed else {
                return notSent(String(localized: "訊息沒有出現在對話中（Muse 可能還在熱身或連線）"), pinned: pinned)
            }
            setJob(jobId) {
                $0.submittedAtMs = nowMs()
                $0.conversationURL = nil
            }
        }

        let startedAt = Date()
        let timeout = TimeInterval(max(1, config.jobTimeoutMinutes) * 60)
        var sawWorking = false
        var stableSince: Date?
        var lastReply = ""
        var waitingApproval = false
        while Date().timeIntervalSince(startedAt) < timeout {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled || !isRunning { return .failed(String(localized: "已停止")) }
            pool.parkIfDetached(id)  // the user may have switched away from this account
            rememberConversation(jobId: jobId, url: pool.currentURL(id))
            let st = await pageStatus(pool, id, prompt)
            if st?.sendFailed == true {
                let why = String(localized: "Muse 顯示訊息未送達（發生錯誤）")
                return pinned ? .failed(why) : .retryElsewhere(why, cooldownMs: 5 * 60_000)
            }
            if !limitShownBefore && !sawWorking,
               (await pool.call(id, "__museIosLimitHit") as? Bool) == true,
               (await pool.call(id, "__museIosIsGenerating") as? Bool) != true {
                return .retryElsewhere(String(localized: "已達使用上限"), cooldownMs: 6 * 3600_000)
            }
            let needsApproval = store.account(id)?.botState == "needs_auth" || st?.approval == true
            if needsApproval != waitingApproval {
                waitingApproval = needsApproval
                setJobStatus(id: id, approval: needsApproval)
                if needsApproval {
                    store.notify(title: String(localized: "批次工作等待核准"), body: String(localized: "「\(account.alias)」的工作需要你確認工具權限。"))
                }
            }
            if needsApproval { stableSince = nil; sawWorking = true; continue }
            let generating = (await pool.call(id, "__museIosIsGenerating") as? Bool) == true
            if generating || st?.warming == true {
                sawWorking = true
                stableSince = nil
                continue
            }
            // Done only when there is a real reply after the prompt and it has stopped changing.
            let reply = st?.reply ?? ""
            if !reply.isEmpty {
                if reply != lastReply { lastReply = reply; stableSince = Date(); continue }
                if let s0 = stableSince, Date().timeIntervalSince(s0) >= 5 {
                    return .done(reply.trimmedReply)
                }
                if stableSince == nil { stableSince = Date() }
            } else if !sawWorking && Date().timeIntervalSince(startedAt) > 90 {
                if alreadySent {
                    return .failed(String(localized: "提示詞已送出，但沒有偵測到回覆；未重送，請到帳號內查看"))
                }
                if limitShownBefore {
                    return .retryElsewhere(String(localized: "已達使用上限"), cooldownMs: 6 * 3600_000)
                }
                let why = String(localized: "送出後沒有偵測到回覆")
                return pinned ? .failed(why) : .retryElsewhere(why, cooldownMs: 5 * 60_000)
            }
        }
        let partial = lastReply.isEmpty ? await replyText(pool, id, prompt) : lastReply
        return .failed(partial.isEmpty ? String(localized: "等待回覆逾時") : String(localized: "等待回覆逾時（已取得部分內容）"))
    }

    private struct PageStatus {
        var sent = false, warming = false, sendFailed = false, approval = false
        var reply = ""
    }

    private func pageStatus(_ pool: WebViewPool, _ id: String, _ prompt: String) async -> PageStatus? {
        guard let d = await pool.call(id, "__museIosPageStatus", prompt) as? [String: Any] else { return nil }
        return PageStatus(sent: d["sent"] as? Bool ?? false, warming: d["warming"] as? Bool ?? false,
                          sendFailed: d["sendFailed"] as? Bool ?? false, approval: d["approval"] as? Bool ?? false,
                          reply: d["reply"] as? String ?? "")
    }

    /// The prompt didn't reach Muse: try another account, or fail when the job is tied to this one.
    private func notSent(_ why: String, pinned: Bool) -> Outcome {
        pinned ? .failed(why) : .retryElsewhere(why, cooldownMs: 5 * 60_000)
    }

    /// Only this job's reply: the messages after its prompt, not the whole conversation.
    private func replyText(_ pool: WebViewPool, _ id: String, _ prompt: String) async -> String {
        if let after = await pool.call(id, "__museIosReplyAfter", prompt) as? String,
           !after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return after.trimmedReply
        }
        // The prompt wasn't found on the page: keep only the end of the last message,
        // never a whole conversation.
        let last = ((await pool.call(id, "__museIosLastReply") as? String) ?? "").trimmedReply
        return last.count > 1500 ? "…" + String(last.suffix(1500)) : last
    }

    /// Keeps the conversation's address once Muse moves off the home page, so a paused
    /// job can be reopened there.
    private func rememberConversation(jobId: String, url: URL?) {
        guard let url, WebViewPool.isMuse(url), url.path.count > 1 else { return }
        guard let job = store?.state.batchJobs.first(where: { $0.id == jobId }),
              job.conversationURL != url.absoluteString else { return }
        store?.mutate(persist: false) { st in
            if let i = st.batchJobs.firstIndex(where: { $0.id == jobId }) {
                st.batchJobs[i].conversationURL = url.absoluteString
            }
        }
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
