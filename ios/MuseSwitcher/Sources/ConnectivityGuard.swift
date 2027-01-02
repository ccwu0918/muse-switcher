import Foundation
import Network

/// Checks that Muse can be reached from this network before anything talks to it.
///
/// Muse is not offered in every country or region, and Meta services are often unreachable
/// from some networks. Many failing connections from several accounts at once could look
/// unusual to Meta, so when Muse can't be reached the app pauses everything that contacts
/// it: batch tasks, patrol, quota checks and page loads. The check is the same as the
/// desktop one-liner `curl -o /dev/null -w "%{http_code}" --connect-timeout 10 https://api.muse.ai`:
/// any HTTP status (api.muse.ai answers 404 at its root) means the server was reached;
/// a DNS, TLS, timeout or connection error means it was not. The request carries no cookies
/// and no account data.
@MainActor
final class ConnectivityGuard: ObservableObject {
    enum State: Equatable {
        case unknown
        case checking
        case reachable
        /// The device has no network at all.
        case offline
        /// There is a network, but neither Muse address answered.
        case blocked(String)
    }

    @Published private(set) var state: State = .unknown
    @Published private(set) var lastCheckedAt: Date?
    /// Shows the alert once per block; the banner stays until Muse is reachable again.
    @Published var showAlert = false

    /// Called when Muse becomes unreachable, so the store can pause its services.
    var onBlocked: (() -> Void)?

    /// Every Muse host the app needs. All must answer: on some networks (seen on a mobile
    /// network without VPN, build 20) api.muse.ai answered while auth.muse.ai, needed to
    /// sign in and load the app, dropped the connection. The muse.ai page is downloaded in
    /// full, because a filtered connection can pass a tiny reply and drop a bigger one.
    static let targets: [(url: URL, fullPage: Bool)] = [
        (URL(string: "https://api.muse.ai")!, false),
        (URL(string: "https://auth.muse.ai/")!, false),
        (URL(string: "https://muse.ai/")!, true),
    ]

    /// Recent network failures of Muse pages in the web views (see pageLoadFailed).
    private var pageFailures: [Date] = []

    private let monitor = NWPathMonitor()
    private var pathSatisfied = true
    private var running: Task<State, Never>?

    /// True while Muse must not be contacted. Unknown counts as allowed so a slow first
    /// check doesn't hold up normal use; checking keeps the last answer.
    var isPaused: Bool {
        switch state {
        case .offline, .blocked: return true
        default: return false
        }
    }

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let ok = path.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                let changed = ok != self.pathSatisfied
                self.pathSatisfied = ok
                if changed { await self.check() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "muse.connectivity"))
    }

    /// Runs the check (joining one already running) and returns the result.
    @discardableResult
    func check() async -> State {
        if let running { return await running.value }
        let wasPaused = isPaused
        let previous = state
        if state != .reachable { state = .checking }
        let task = Task { @MainActor [pathSatisfied] () -> State in
            guard pathSatisfied else { return .offline }
            // All hosts at once; one failure is enough to pause.
            let results = await withTaskGroup(of: (URL, Result<Int, URLError>).self) { group in
                for t in Self.targets {
                    group.addTask { (t.url, await Self.probe(t.url, fullPage: t.fullPage)) }
                }
                var out: [(URL, Result<Int, URLError>)] = []
                for await r in group { out.append(r) }
                return out
            }
            var failures: [String] = []
            for (url, r) in results {
                if case .failure(let err) = r {
                    if err.code == .notConnectedToInternet || err.code == .dataNotAllowed { return .offline }
                    failures.append("\(url.host ?? url.absoluteString)：\(err.localizedDescription)")
                }
            }
            return failures.isEmpty ? .reachable : .blocked(failures.sorted().joined(separator: "\n"))
        }
        running = task
        let result = await task.value
        running = nil
        state = result
        lastCheckedAt = Date()
        if isPaused && (!wasPaused || previous == .unknown) {
            showAlert = true
            onBlocked?()
        }
        return result
    }

    /// A Muse page in a web view failed to load for a network reason. Two such failures
    /// within a minute (any accounts) trigger a fresh check, since the check itself can
    /// pass on a network that still drops Muse's bigger pages.
    func pageLoadFailed(_ error: Error) {
        let code = (error as NSError).code
        let network: Set<Int> = [
            NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut, NSURLErrorCannotConnectToHost,
            NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed,
            NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
            NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed,
        ]
        guard (error as NSError).domain == NSURLErrorDomain, network.contains(code) else { return }
        let now = Date()
        pageFailures = pageFailures.filter { now.timeIntervalSince($0) < 60 } + [now]
        if pageFailures.count >= 2 || code == NSURLErrorNotConnectedToInternet {
            pageFailures = []
            Task { await check(retries: 1) }
        }
    }

    /// Runs the check; when it passes but pages are failing, tries once more a moment later
    /// so a connection that drops intermittently is still caught.
    @discardableResult
    func check(retries: Int) async -> State {
        var result = await check()
        var left = retries
        while result == .reachable && left > 0 {
            left -= 1
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            result = await check()
        }
        return result
    }

    /// One request, like `curl --connect-timeout 10`; any HTTP answer counts as reached.
    /// With fullPage the whole body must arrive and look like the Muse page.
    private nonisolated static func probe(_ url: URL, fullPage: Bool) async -> Result<Int, URLError> {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = fullPage ? 25 : 15
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg)
        defer { session.finishTasksAndInvalidate() }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if fullPage {
                // A block page or a cut-off reply is not the Muse app.
                let text = String(decoding: data.prefix(400_000), as: UTF8.self).lowercased()
                guard status == 200, data.count > 20_000, text.contains("muse") else {
                    return .failure(URLError(.badServerResponse))
                }
            }
            return .success(status)
        } catch let e as URLError {
            return .failure(e)
        } catch {
            return .failure(URLError(.unknown))
        }
    }

    var message: String {
        switch state {
        case .offline:
            return String(localized: "目前沒有網路連線。已暫停所有帳號的任務、巡檢與額度查詢。連上網路後會自動重新檢查。")
        case .blocked:
            return String(localized: "無法連線到 Muse（api.muse.ai）。目前的網路或所在地區可能無法使用 Muse：Muse 尚未在部分國家或地區開放，Meta 的服務在部分網路也無法連線。為避免大量失敗的連線觸發 Meta 的帳號安全機制，已暫停所有帳號的任務、巡檢、額度查詢與網頁載入。確認網路後請按「重新檢查」。")
        default:
            return ""
        }
    }

    var detail: String? {
        if case .blocked(let why) = state, !why.isEmpty { return why }
        return nil
    }
}

import SwiftUI

/// Red banner shown while Muse can't be reached, with a button to check again.
struct ConnectivityBanner: View {
    @EnvironmentObject var reach: ConnectivityGuard

    var body: some View {
        if reach.isPaused {
            VStack(alignment: .leading, spacing: 6) {
                Label(reach.state == .offline ? "沒有網路連線，已暫停" : "無法連線到 Muse，已暫停所有服務",
                      systemImage: "pause.circle.fill")
                    .font(.footnote.weight(.semibold))
                Text(reach.state == .offline
                     ? String(localized: "任務、巡檢與額度查詢都已暫停。")
                     : String(localized: "所在網路或地區可能無法使用 Muse。任務、巡檢、額度查詢與網頁載入都已暫停。"))
                    .font(.caption)
                Button {
                    Task { await reach.check() }
                } label: {
                    Label(reach.state == .checking ? "檢查中…" : "重新檢查", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
                .disabled(reach.state == .checking)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
    }
}

/// Alert for the first time Muse turns out to be unreachable.
struct ConnectivityAlert: ViewModifier {
    @ObservedObject var reach: ConnectivityGuard

    func body(content: Content) -> some View {
        content.alert("無法連線到 Muse", isPresented: $reach.showAlert) {
            Button("重新檢查") { Task { await reach.check() } }
            Button("知道了", role: .cancel) {}
        } message: {
            Text([reach.message, reach.detail].compactMap { $0 }.joined(separator: "\n\n"))
        }
    }
}

extension View {
    func connectivityAlert(_ reach: ConnectivityGuard) -> some View { modifier(ConnectivityAlert(reach: reach)) }
}
