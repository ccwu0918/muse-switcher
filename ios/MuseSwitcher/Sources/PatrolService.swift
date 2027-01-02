import BackgroundTasks
import Foundation

/// Background patrol (背景巡檢): opens each signed-in account in turn, checks that
/// it is still signed in and refreshes its quota, then reports what changed.
/// In the foreground it runs on a timer; in the background iOS decides when (and
/// whether) to run the short refresh task, so that part is best-effort.
@MainActor
final class PatrolService: ObservableObject {
    nonisolated static let taskIdentifier = "io.github.ccwu0918.museswitcher.zhtw.patrol"
    /// Set when the store is created, so the background task handler can reach it.
    static weak var current: PatrolService?

    weak var store: AppStore? {
        didSet { Self.current = self }
    }

    @Published private(set) var isPatrolling = false
    @Published private(set) var progressText = ""
    @Published private(set) var lastSummary = ""

    private var timer: Timer?
    private var runTask: Task<PatrolResult, Never>?

    struct PatrolResult {
        var checked = 0
        var signedOut: [String] = []
        var lowQuota: [String] = []
        var refreshed = 0

        var summary: String {
            var parts = [String(localized: "已巡檢 \(checked) 個帳號，更新額度 \(refreshed) 個")]
            if !signedOut.isEmpty { parts.append(String(localized: "需要重新登入：\(signedOut.joined(separator: String(localized: "、")))")) }
            if !lowQuota.isEmpty { parts.append(String(localized: "額度偏低：\(lowQuota.joined(separator: String(localized: "、")))")) }
            return parts.joined(separator: String(localized: "；"))
        }

        var hasIssues: Bool { !signedOut.isEmpty || !lowQuota.isEmpty }
    }

    // MARK: - Scheduling

    func configure() {
        timer?.invalidate()
        timer = nil
        let minutes = store?.state.settings.patrolIntervalMinutes ?? 0
        if minutes > 0 {
            timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(minutes * 60), repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.store?.appIsActive ?? false else { return }
                    _ = await self.runOnce(reason: .timer)
                }
            }
        }
        if store?.state.settings.backgroundPatrol == true {
            scheduleBackgroundRefresh()
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
        }
    }

    func appActiveChanged(_ active: Bool) {
        guard let store else { return }
        if active {
            // Catch up when the last patrol is older than one interval.
            let minutes = store.state.settings.patrolIntervalMinutes
            if minutes > 0, nowMs() - store.state.lastPatrolAtMs > Int64(minutes) * 60_000 {
                Task { _ = await self.runOnce(reason: .timer) }
            }
        } else if store.state.settings.backgroundPatrol {
            scheduleBackgroundRefresh()
        }
    }

    func scheduleBackgroundRefresh() {
        let minutes = max(15, store?.state.settings.patrolIntervalMinutes ?? 30)
        let req = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        req.earliestBeginDate = Date(timeIntervalSinceNow: TimeInterval(minutes * 60))
        try? BGTaskScheduler.shared.submit(req)
    }

    /// Must be called before the app finishes launching.
    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                guard let patrol = PatrolService.current else {
                    refresh.setTaskCompleted(success: false)
                    return
                }
                patrol.scheduleBackgroundRefresh()
                refresh.expirationHandler = {
                    Task { @MainActor in patrol.cancel() }
                }
                let result = await patrol.runOnce(reason: .background)
                refresh.setTaskCompleted(success: result.checked > 0)
            }
        }
    }

    // MARK: - Patrol

    enum Reason { case manual, timer, background }

    func cancel() {
        if isPatrolling { progressText = String(localized: "正在停止巡檢…") }
        runTask?.cancel()
    }

    @discardableResult
    func runOnce(reason: Reason) async -> PatrolResult {
        if let runTask { return await runTask.value }
        let task = Task { [weak self] () -> PatrolResult in
            guard let self else { return PatrolResult() }
            return await self.patrol(reason: reason)
        }
        runTask = task
        let result = await task.value
        runTask = nil
        return result
    }

    private func patrol(reason: Reason) async -> PatrolResult {
        guard let store else { return PatrolResult() }
        // Don't open every account when Muse can't be reached (see ConnectivityGuard).
        guard await store.reach.check() == .reachable else {
            if reason == .manual { store.reach.showAlert = true }
            return PatrolResult()
        }
        var result = PatrolResult()
        isPatrolling = true
        defer {
            isPatrolling = false
            progressText = ""
        }
        let busy = store.batch.busyAccounts
        // Stalest quota first; in the background only a couple fit in the time iOS gives.
        var targets = store.state.accounts
            .filter { $0.authState != "logged_out" && !busy.contains($0.id) }
            .sorted { ($0.quota?.updatedAtMs ?? 0) < ($1.quota?.updatedAtMs ?? 0) }
        if reason == .background { targets = Array(targets.prefix(2)) }
        let floor = max(1, store.state.batchConfig.minRemainingPercent)

        for (n, acc) in targets.enumerated() {
            if Task.isCancelled { break }
            progressText = String(localized: "巡檢中 \(n + 1)/\(targets.count)：\(acc.alias)")
            let before = store.account(acc.id)?.quota?.updatedAtMs ?? 0
            let existed = store.pool.hasView(acc.id)
            store.pool.retain(acc.id)
            let wv = store.pool.webView(for: acc, load: true)
            store.pool.parkIfDetached(acc.id)
            if existed, store.pool.isPageReady(acc.id), reason != .background {
                // Page already open: just ask for fresh quota.
            } else if existed, !wv.isLoading {
                wv.reload()
            }
            let deadline = Date().addingTimeInterval(reason == .background ? 12 : 30)
            while Date() < deadline, !store.pool.isPageReady(acc.id), !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            store.pool.probeQuota(accountId: acc.id, force: true)
            let quotaDeadline = Date().addingTimeInterval(8)
            while Date() < quotaDeadline, !Task.isCancelled {
                if (store.account(acc.id)?.quota?.updatedAtMs ?? 0) > before { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            store.pool.release(acc.id)
            if !existed && acc.id != store.state.activeAccountId {
                store.pool.destroyView(acc.id)
            }
            result.checked += 1
            guard let now = store.account(acc.id) else { continue }
            if (now.quota?.updatedAtMs ?? 0) > before { result.refreshed += 1 }
            if now.authState == "logged_out" { result.signedOut.append(now.alias) }
            if let r = now.remainingPercent, r < floor { result.lowQuota.append(String(localized: "\(now.alias)（\(r)%）")) }
        }

        store.mutate { $0.lastPatrolAtMs = nowMs() }
        lastSummary = result.summary
        if reason == .manual {
            store.show(result.summary)
        } else if result.hasIssues {
            store.notify(title: String(localized: "背景巡檢結果"), body: result.summary)
        }
        return result
    }
}
