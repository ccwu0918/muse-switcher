import Foundation
import UIKit

/// What the public download branch says is the newest build.
struct UpdateInfo: Codable, Identifiable, Equatable {
    var version: String
    var build: Int
    var url: String
    var sha256: String?
    var notes: String?
    var id: Int { build }
}

/// Checks the fork's public `ios-builds` branch for a newer build. Only reads a small
/// JSON file over https (no cookies, no account data); it never installs anything.
@MainActor
final class UpdateChecker: ObservableObject {
    static let manifestURL = URL(string: "https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/latest.json")!
    static let releasesPage = URL(string: "https://github.com/ccwu0918/muse-switcher/tree/ios-builds")!
    /// AltStore-format source: add it in SideStore or AltStore to get one-tap updates there.
    static let sideStoreSource = "https://raw.githubusercontent.com/ccwu0918/muse-switcher/ios-builds/source.json"

    @Published var available: UpdateInfo?
    @Published private(set) var checking = false
    /// Newest build found by the last check when it is newer than this one (kept after "skip"),
    /// so Settings can always offer the download.
    @Published private(set) var newer: UpdateInfo?
    /// Outcome of the last check, shown under the button in Settings.
    @Published private(set) var lastResult: String?

    private let lastCheckKey = "updateLastCheckMs"
    private let skippedKey = "updateSkippedBuild"

    static var currentVersion: String { (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "-" }
    static var currentBuild: Int { Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "") ?? 0 }
    static var versionText: String { "\(currentVersion) (\(currentBuild))" }

    var lastCheckMs: Int64 { Int64(UserDefaults.standard.double(forKey: lastCheckKey)) }

    /// Automatic check: at most every 12 hours, and a build you skipped is not offered again.
    func checkIfDue(enabled: Bool) {
        guard enabled else { return }
        let now = nowMs()
        guard now - lastCheckMs > 12 * 3600_000 else { return }
        Task { _ = await check(manual: false) }
    }

    /// Returns a message for a manual check; nil when an update was found (the alert shows it).
    func check(manual: Bool) async -> String? {
        if checking {
            // An automatic check is already running: wait for it and report its outcome.
            while checking { try? await Task.sleep(nanoseconds: 200_000_000) }
            return lastResult
        }
        checking = true
        defer { checking = false }
        let result = await fetch(manual: manual)
        lastResult = result
        return result
    }

    private func fetch(manual: Bool) async -> String {
        UserDefaults.standard.set(Double(nowMs()), forKey: lastCheckKey)
        var comps = URLComponents(url: Self.manifestURL, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "t", value: String(nowMs() / 60_000))]
        var req = URLRequest(url: comps.url!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral)
        do {
            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200, data.count < 64_000 else {
                return String(localized: "無法取得版本資訊，請稍後再試")
            }
            let info = try JSONDecoder().decode(UpdateInfo.self, from: data)
            guard Self.isTrustedDownload(info.url) else { return String(localized: "版本資訊的下載網址無效") }
            if info.build > Self.currentBuild {
                newer = info
                if manual || UserDefaults.standard.integer(forKey: skippedKey) != info.build {
                    available = info
                }
                return String(localized: "有新版本：\(info.version)（build \(info.build)）")
            }
            newer = nil
            return String(localized: "已是最新版本（\(Self.versionText)）")
        } catch {
            return String(localized: "無法取得版本資訊，請稍後再試")
        }
    }

    func skip(_ info: UpdateInfo) {
        UserDefaults.standard.set(info.build, forKey: skippedKey)
        available = nil
    }

    /// Link of the last download opened, shown in Settings so it can be copied again.
    @Published private(set) var lastDownloadLink: String?

    /// Opens the IPA link in Safari and also copies it, for sideloading tools on a computer.
    func openDownload(_ info: UpdateInfo) {
        if let url = URL(string: info.url), Self.isTrustedDownload(info.url) {
            UIPasteboard.general.string = info.url
            lastDownloadLink = info.url
            UIApplication.shared.open(url)
        }
        available = nil
    }

    /// Downloads are only opened from this project's GitHub.
    static func isTrustedDownload(_ s: String) -> Bool {
        guard let u = URL(string: s), u.scheme == "https", let host = u.host?.lowercased() else { return false }
        let okHost = host == "github.com" || host == "raw.githubusercontent.com" || host == "objects.githubusercontent.com"
        return okHost && u.path.lowercased().contains("/ccwu0918/muse-switcher/")
    }
}
