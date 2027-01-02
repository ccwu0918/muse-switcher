import SwiftUI
import UIKit
import WebKit

/// One isolated WKWebView per Muse account (port of Android ProfileWebViewPool).
/// Each account gets its own persistent WKWebsiteDataStore (iOS 17+), so cookies,
/// localStorage and IndexedDB never mix between accounts.
@MainActor
final class WebViewPool: NSObject, ObservableObject {
    static let museHome = URL(string: "https://muse.ai/")!
    static let desktopUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    weak var store: AppStore?

    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var canGoBack = false
    @Published var popup: PopupItem?

    private var views: [String: WKWebView] = [:]
    /// One data-store object per account, reused for the web view and for cookie import,
    /// so cookies are written into the same WebKit session the page will use.
    private var dataStores: [String: WKWebsiteDataStore] = [:]
    private var lastQuotaProbe: [String: Date] = [:]
    private var quotaTimer: Timer?
    private var accountIdByView: [ObjectIdentifier: String] = [:]
    private var lru: [String] = []
    private var observations: [String: [NSKeyValueObservation]] = [:]
    private(set) var activeAccountId: String?
    /// Accounts whose web view must not be evicted (batch jobs, patrol).
    private var keepAlive: [String: Int] = [:]

    private lazy var bridgeScriptSource: String = {
        let shim = """
        (function () {
          if (!/^(?:.+\\.)?muse\\.ai$/i.test(location.hostname)) return;
          if (!window.MuseAndroidBridge) {
            window.MuseAndroidBridge = {
              postMessage: function (s) {
                try { window.webkit.messageHandlers.museBridge.postMessage(String(s)); } catch (_) {}
              }
            };
          }
        })();
        """
        func resource(_ name: String) -> String {
            Bundle.main.url(forResource: name, withExtension: "js")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        }
        return shim + "\n" + resource("muse_bridge") + "\n" + resource("ios_quota_probe") + "\n" + resource("ios_batch")
    }()

    /// Sets the auto-approve switches and the theme read by muse_bridge.js. Runs before the bridge.
    private func autoApproveScriptSource() -> String {
        let s = store?.state.settings ?? AppSettings()
        return """
        (function () {
          if (!/^(?:.+\\.)?muse\\.ai$/i.test(location.hostname)) return;
          window.__museAutoApproveEnabled = \(s.autoApproveEnabled ? "true" : "false");
          window.__museAutoApprovePreferAlways = \(s.autoApprovePreferAlways ? "true" : "false");
          window.__museAutoApproveAllTools = \(s.autoApproveAllTools ? "true" : "false");
          window.__museDarkModeEnabled = \(isDarkModeEnabled() ? "true" : "false");
        })();
        """
    }

    /// Effective theme for Muse pages: the setting, or the system appearance for "system".
    func isDarkModeEnabled() -> Bool {
        switch store?.state.settings.darkMode ?? "system" {
        case "dark": return true
        case "light": return false
        default:
            let style = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.traitCollection.userInterfaceStyle }
                .first ?? UITraitCollection.current.userInterfaceStyle
            return style == .dark
        }
    }

    /// Applies the theme to open pages now (the bridge keeps it on later DOM changes).
    func applyDarkModeToAll() {
        let dark = isDarkModeEnabled() ? "true" : "false"
        let js = "window.__museDarkModeEnabled = \(dark); if (typeof window.__museApplyDarkTheme === 'function') { window.__museApplyDarkTheme(\(dark)); }"
        for wv in views.values {
            installUserScripts(wv.configuration.userContentController)
            if Self.isMuse(wv.url) { wv.evaluateJavaScript(js) }
        }
    }

    private func installUserScripts(_ ucc: WKUserContentController) {
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: autoApproveScriptSource(), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: bridgeScriptSource, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    /// Applies changed auto-approve settings to open pages now and to later page loads.
    func applyAutoApproveToAll() {
        let js = autoApproveScriptSource()
        for wv in views.values {
            installUserScripts(wv.configuration.userContentController)
            if Self.isMuse(wv.url) { wv.evaluateJavaScript(js) }
        }
    }

    struct PopupItem: Identifiable {
        let id = UUID()
        let webView: WKWebView
    }

    // MARK: - Data stores

    func dataStore(for account: AccountRecord) -> WKWebsiteDataStore {
        if let ds = dataStores[account.id] { return ds }
        let ds = WKWebsiteDataStore(forIdentifier: account.dataStoreUUID)
        dataStores[account.id] = ds
        return ds
    }

    // MARK: - Views

    func webView(for account: AccountRecord) -> WKWebView {
        webView(for: account, load: true)
    }

    /// A web page that is not on screen has no size and is not in a window, so Muse's
    /// input box and send button measure 0×0 and the batch and patrol can't find them.
    /// Pages used in the background are parked, full size, behind the app's own views.
    private var parkingView: UIView?

    func parkIfDetached(_ accountId: String) {
        guard let wv = views[accountId], wv.window == nil || wv.bounds.width < 10 else { return }
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        let park: UIView
        if let p = parkingView, p.window === window {
            park = p
        } else {
            park = UIView(frame: window.bounds)
            park.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            park.isUserInteractionEnabled = false
            park.accessibilityElementsHidden = true
            window.insertSubview(park, at: 0)
            parkingView = park
        }
        wv.removeFromSuperview()
        wv.translatesAutoresizingMaskIntoConstraints = true
        wv.frame = park.bounds
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        park.addSubview(wv)
    }

    /// False while Muse is unreachable (see ConnectivityGuard): nothing loads or probes then.
    private var allowed: Bool { !(store?.reach.isPaused ?? false) }

    func stopAllLoading() {
        for wv in views.values { wv.stopLoading() }
    }

    func webView(for account: AccountRecord, load: Bool) -> WKWebView {
        let load = load && allowed
        if let wv = views[account.id] {
            touch(account.id)
            if load, wv.url == nil, !wv.isLoading { wv.load(URLRequest(url: Self.museHome)) }
            return wv
        }
        let wv = makeWebView(for: account)
        views[account.id] = wv
        accountIdByView[ObjectIdentifier(wv)] = account.id
        touch(account.id)
        evictExcess()
        if load { wv.load(URLRequest(url: Self.museHome)) }
        startQuotaTimer()
        return wv
    }

    // MARK: - Quota probe

    /// Asks the page to fetch its own subscription usage (see ios_quota_probe.js).
    func probeQuota(accountId: String, force: Bool = false) {
        guard allowed, let wv = views[accountId], Self.isMuse(wv.url), !wv.isLoading else { return }
        if !force, let last = lastQuotaProbe[accountId], Date().timeIntervalSince(last) < 120 { return }
        lastQuotaProbe[accountId] = Date()
        wv.evaluateJavaScript("(function(){ try { if (typeof window.__museIosProbeQuota === 'function') window.__museIosProbeQuota(); } catch(_) {} return true; })()")
    }

    func probeAllQuotas(force: Bool = false) {
        for id in views.keys { probeQuota(accountId: id, force: force) }
    }

    private func startQuotaTimer() {
        guard quotaTimer == nil else { return }
        quotaTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.store?.appIsActive ?? true else { return }
                self.probeAllQuotas(force: true)
            }
        }
    }

    func setActive(_ accountId: String?) {
        activeAccountId = accountId
        refreshNavState()
    }

    var activeWebView: WKWebView? { activeAccountId.flatMap { views[$0] } }

    private func touch(_ id: String) {
        lru.removeAll { $0 == id }
        lru.append(id)
    }

    private func evictExcess() {
        let limit = max(2, store?.state.settings.maxWarmWebViews ?? 4)
        while lru.count > limit {
            guard let victim = lru.first(where: { $0 != activeAccountId && keepAlive[$0] == nil }) else { break }
            destroyView(victim)
        }
    }

    func destroyView(_ id: String) {
        lru.removeAll { $0 == id }
        observations[id] = nil
        if let wv = views.removeValue(forKey: id) {
            accountIdByView[ObjectIdentifier(wv)] = nil
            wv.stopLoading()
            wv.configuration.userContentController.removeAllScriptMessageHandlers()
            wv.removeFromSuperview()
        }
    }

    func destroyAll() {
        for id in Array(views.keys) { destroyView(id) }
    }

    func applyUserAgentToAll() {
        let desktop = store?.state.settings.desktopUserAgent ?? false
        for wv in views.values { wv.customUserAgent = desktop ? Self.desktopUA : nil }
    }

    private func makeWebView(for account: AccountRecord) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = dataStore(for: account)
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = true

        let ucc = WKUserContentController()
        installUserScripts(ucc)
        ucc.add(WeakScriptHandler(pool: self), contentWorld: .page, name: "museBridge")
        config.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        wv.allowsBackForwardNavigationGestures = true
        wv.isInspectable = false
        if store?.state.settings.desktopUserAgent == true { wv.customUserAgent = Self.desktopUA }

        let id = account.id
        observations[id] = [
            wv.observe(\.estimatedProgress, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshNavState() }
            },
            wv.observe(\.isLoading, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshNavState() }
            },
            wv.observe(\.canGoBack, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.refreshNavState() }
            },
        ]
        return wv
    }

    private func refreshNavState() {
        let wv = activeWebView
        progress = wv?.estimatedProgress ?? 0
        isLoading = wv?.isLoading ?? false
        canGoBack = wv?.canGoBack ?? false
    }

    // MARK: - Navigation helpers

    func reloadActive() { activeWebView?.reload() }
    func goBackActive() { activeWebView?.goBack() }
    func goHomeActive() { activeWebView?.load(URLRequest(url: Self.museHome)) }

    // MARK: - JS bridge

    fileprivate func handleBridgeMessage(_ message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        let origin = message.frameInfo.securityOrigin
        let host = origin.host.lowercased()
        guard origin.protocol == "https", host == "muse.ai" || host.hasSuffix(".muse.ai") else { return }
        guard let wv = message.webView, let accountId = accountIdByView[ObjectIdentifier(wv)] else { return }
        guard let raw = message.body as? String, raw.count <= 700_000,
              let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["type"] as? String else { return }
        switch type {
        case "status":
            let auth = Self.normalizeAuth(obj["authState"] as? String ?? "")
            let bot = Self.normalizeBot(obj["botState"] as? String ?? "")
            store?.updateStatus(accountId: accountId, authState: auth, botState: bot)
            if auth == "authenticated" { probeQuota(accountId: accountId) }
        case "autoApproved":
            let label = String((obj["label"] as? String ?? "").prefix(60))
            store?.recordAutoApprove(accountId: accountId, label: label)
        case "quota":
            guard let q = obj["quotaJson"] as? String, q.count <= 4096,
                  let qd = q.data(using: .utf8),
                  let quota = try? JSONDecoder().decode(QuotaInfo.self, from: qd) else { return }
            store?.updateQuota(accountId: accountId, quota: quota)
        case "download_request":
            guard let url = obj["url"] as? String, !url.isEmpty else { return }
            DownloadCenter.shared.handleBridgeRequest(
                webView: wv, url: url,
                fileName: String((obj["fileName"] as? String ?? "").prefix(200)),
                mimeType: String((obj["mimeType"] as? String ?? "").prefix(120)))
        default:
            break
        }
    }

    static func normalizeAuth(_ s: String) -> String {
        switch s {
        case "authenticated", "ok": return "authenticated"
        case "logged_out": return "logged_out"
        default: return "unknown"
        }
    }

    static func normalizeBot(_ s: String) -> String {
        ["working", "needs_auth", "idle"].contains(s) ? s : "idle"
    }

    static func isMuse(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", let host = url.host?.lowercased() else { return false }
        return host == "muse.ai" || host.hasSuffix(".muse.ai")
    }

    // MARK: - Automation helpers (batch pipeline, patrol)

    func retain(_ accountId: String) { keepAlive[accountId, default: 0] += 1 }

    func release(_ accountId: String) {
        guard let n = keepAlive[accountId] else { return }
        if n <= 1 { keepAlive[accountId] = nil } else { keepAlive[accountId] = n - 1 }
        evictExcess()
    }

    func hasView(_ accountId: String) -> Bool { views[accountId] != nil }

    func isPageReady(_ accountId: String) -> Bool {
        guard let wv = views[accountId] else { return false }
        return Self.isMuse(wv.url) && !wv.isLoading
    }

    /// Address of the account's page (the conversation once Muse opens one).
    func currentURL(_ accountId: String) -> URL? { views[accountId]?.url }

    /// Opens a Muse address (a saved conversation) in the account's page.
    func load(_ account: AccountRecord, url: URL) {
        guard Self.isMuse(url), allowed else { return }
        webView(for: account, load: false).load(URLRequest(url: url))
    }

    /// Calls a page helper with one string argument.
    func call(_ accountId: String, _ fn: String, _ arg: String) async -> Any? {
        guard let data = try? JSONSerialization.data(withJSONObject: [arg]),
              var json = String(data: data, encoding: .utf8) else { return nil }
        json = String(json.dropFirst().dropLast())
        return await evaluate(accountId, "(function(){ try { return typeof window.\(fn) === 'function' ? window.\(fn)(\(json)) : null; } catch(_) { return null; } })()")
    }

    func loadHome(_ account: AccountRecord) {
        guard allowed else { return }
        webView(for: account, load: false).load(URLRequest(url: Self.museHome))
    }

    /// Runs a small expression in the account's page; nil when the page is not ready.
    func evaluate(_ accountId: String, _ js: String) async -> Any? {
        guard let wv = views[accountId], Self.isMuse(wv.url) else { return nil }
        return try? await wv.evaluateJavaScript(js)
    }

    func call(_ accountId: String, _ fn: String) async -> Any? {
        await evaluate(accountId, "(function(){ try { return typeof window.\(fn) === 'function' ? window.\(fn)() : null; } catch(_) { return null; } })()")
    }

    /// Waits until the page has loaded and shows a composer.
    func waitForComposer(_ accountId: String, timeout: TimeInterval) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if isPageReady(accountId), (await call(accountId, "__museIosComposerReady") as? Bool) == true { return true }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return false
    }

    /// Fills the composer without loading the home page first (the caller prepared the page).
    func fillComposer(_ accountId: String, text: String) async -> Bool {
        guard let argData = try? JSONSerialization.data(withJSONObject: [text]),
              var arg = String(data: argData, encoding: .utf8) else { return false }
        arg = String(arg.dropFirst().dropLast())
        let js = "(function(){ try { return typeof window.__museFillComposer === 'function' ? !!window.__museFillComposer(\(arg)) : false; } catch(_) { return false; } })()"
        return (await evaluate(accountId, js) as? Bool) == true
    }

    // MARK: - Transcript / composer

    func extractActiveTranscript() async -> String {
        guard let wv = activeWebView, Self.isMuse(wv.url) else { return "" }
        let js = "(function(){ try { return typeof window.__museExtractTranscript === 'function' ? String(window.__museExtractTranscript() || '') : ''; } catch(_) { return ''; } })()"
        let result = try? await wv.evaluateJavaScript(js)
        return (result as? String) ?? ""
    }

    /// Fills the composer of `account` with `text` (does not send). Retries while the page loads.
    func injectText(into account: AccountRecord, text: String) async -> Bool {
        let wv = webView(for: account)
        guard let argData = try? JSONSerialization.data(withJSONObject: [text]),
              var arg = String(data: argData, encoding: .utf8) else { return false }
        arg = String(arg.dropFirst().dropLast()) // JSON string literal without the array brackets
        let js = "(function(){ try { return typeof window.__museFillComposer === 'function' ? !!window.__museFillComposer(\(arg)) : false; } catch(_) { return false; } })()"
        for _ in 0..<20 {
            if Self.isMuse(wv.url), !wv.isLoading {
                if let ok = try? await wv.evaluateJavaScript(js) as? Bool, ok { return true }
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        return false
    }

    // MARK: - Cookies / session

    struct CookieImportResult {
        var written = 0
        var readBack = 0
    }

    /// Writes cookies through a web view's own data store (WebKit only syncs cookies
    /// reliably into a session that a WKWebView is using), then reads them back.
    /// Session cookies (no expiry) are given a 30-day expiry, otherwise iOS drops them
    /// as soon as the web view is released and the account would need to sign in again.
    func importCookies(_ cookies: [CookieSpec], into account: AccountRecord) async -> CookieImportResult {
        destroyView(account.id)
        let wv = webView(for: account, load: false)
        let cookieStore = wv.configuration.websiteDataStore.httpCookieStore
        var result = CookieImportResult()
        var names = Set<String>()
        let fallbackExpiry = Date().addingTimeInterval(30 * 24 * 3600)
        for c in cookies {
            let rawDomain = c.domain.trimmingCharacters(in: .whitespaces)
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: c.name,
                .value: c.value,
                .domain: rawDomain.isEmpty ? ".muse.ai" : rawDomain,
                .path: c.path.isEmpty ? "/" : c.path,
            ]
            if c.secure || c.name.hasPrefix("__Secure-") || c.name.hasPrefix("__Host-") { props[.secure] = "TRUE" }
            if let exp = c.expirationDate, exp > Date().timeIntervalSince1970 {
                props[.expires] = Date(timeIntervalSince1970: exp)
            } else if c.expirationDate == nil || c.expirationDate == 0 {
                props[.expires] = fallbackExpiry
            } else {
                continue // already expired on the desktop
            }
            if let ss = c.sameSite?.lowercased() {
                switch ss {
                case "lax": props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteLax.rawValue
                case "strict": props[.sameSitePolicy] = HTTPCookieStringPolicy.sameSiteStrict.rawValue
                default: break
                }
            }
            if c.httpOnly { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
            guard let cookie = HTTPCookie(properties: props) else { continue }
            await cookieStore.setCookie(cookie)
            names.insert(c.name)
            result.written += 1
        }
        let stored = await cookieStore.allCookies()
        result.readBack = stored.filter { names.contains($0.name) }.count
        if account.id == activeAccountId {
            wv.load(URLRequest(url: Self.museHome))
        } else {
            destroyView(account.id)
        }
        return result
    }

    func exportCookies(from account: AccountRecord) async -> [CookieSpec] {
        let cookies = await dataStore(for: account).httpCookieStore.allCookies()
        return cookies.filter { c in
            let d = c.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return d == "muse.ai" || d.hasSuffix(".muse.ai")
        }.map { c in
            var sameSite: String?
            if let p = c.sameSitePolicy {
                sameSite = p == .sameSiteStrict ? "strict" : "lax"
            }
            return CookieSpec(name: c.name, value: c.value, domain: c.domain, path: c.path,
                              secure: c.isSecure, httpOnly: c.isHTTPOnly, sameSite: sameSite,
                              expirationDate: c.expiresDate?.timeIntervalSince1970)
        }
    }

    /// Signs the account out on this device by wiping its website data.
    func clearSession(for account: AccountRecord) async {
        destroyView(account.id)
        lastQuotaProbe[account.id] = nil
        let ds = dataStore(for: account)
        await ds.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    /// Deletes the account's data store entirely.
    func deleteDataStore(for account: AccountRecord) async {
        destroyView(account.id)
        dataStores[account.id] = nil
        try? await WKWebsiteDataStore.remove(forIdentifier: account.dataStoreUUID)
    }
}

// MARK: - Delegates

extension WebViewPool: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else { return .cancel }
        // <a download> and similar: save the file instead of navigating.
        if navigationAction.shouldPerformDownload, ["http", "https", "blob", "data"].contains(scheme) { return .download }
        if ["http", "https", "about", "blob", "data"].contains(scheme) { return .allow }
        // Only user-tapped mailto: links leave the app; other custom schemes are blocked.
        if scheme == "mailto", navigationAction.navigationType == .linkActivated {
            await UIApplication.shared.open(url)
        }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // Attachments (Content-Disposition) and types the web view cannot show become downloads.
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.lowercased().hasPrefix("attachment") {
            return .download
        }
        return navigationResponse.canShowMIMEType ? .allow : .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = DownloadCenter.shared
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = DownloadCenter.shared
    }

    /// Muse voice calls and dictation: microphone only, only for muse.ai. The system still asks
    /// the user once for microphone access (NSMicrophoneUsageDescription).
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let host = origin.host.lowercased()
        guard origin.protocol == "https", host == "muse.ai" || host.hasSuffix(".muse.ai") else { return .deny }
        return type == .microphone ? .grant : .prompt
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(webView, error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        reportLoadFailure(webView, error)
    }

    /// Network failures of Muse pages feed the connectivity check (see ConnectivityGuard).
    private func reportLoadFailure(_ webView: WKWebView, _ error: Error) {
        if webView === activeWebView { refreshNavState() }
        let failingURL = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url
        guard Self.isMuse(failingURL) else { return }
        store?.reach.pageLoadFailed(error)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === activeWebView { refreshNavState() }
        guard let id = accountIdByView[ObjectIdentifier(webView)] else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self.probeQuota(accountId: id, force: true)
        }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // OAuth / Google Drive popups and target=_blank links open in a sheet that shares
        // the same account data store (WebKit requires using the given configuration).
        let pop = WKWebView(frame: .zero, configuration: configuration)
        pop.navigationDelegate = self
        pop.uiDelegate = self
        pop.customUserAgent = webView.customUserAgent
        popup = PopupItem(webView: pop)
        return pop
    }

    func webViewDidClose(_ webView: WKWebView) {
        if popup?.webView === webView { popup = nil }
    }
}

/// Breaks the WKUserContentController → handler retain cycle.
@MainActor
final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var pool: WebViewPool?

    init(pool: WebViewPool) {
        self.pool = pool
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        pool?.handleBridgeMessage(message)
    }
}

/// Hosts an existing WKWebView inside SwiftUI.
struct WebViewContainer: UIViewRepresentable {
    let webView: WKWebView

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .systemBackground
        attach(to: host)
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if webView.superview !== uiView {
            uiView.subviews.forEach { $0.removeFromSuperview() }
            attach(to: uiView)
        }
    }

    private func attach(to host: UIView) {
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            webView.topAnchor.constraint(equalTo: host.topAnchor),
            webView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
    }
}
