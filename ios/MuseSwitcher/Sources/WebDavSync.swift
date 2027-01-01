import Foundation

/// Uploads / downloads the encrypted `.musebackup` file to a WebDAV server.
/// Only HTTPS is accepted and redirects are refused, so Basic credentials never
/// travel in clear text or to another host.
enum WebDavSync {
    enum SyncError: LocalizedError {
        case notConfigured
        case insecureURL
        case http(Int)

        var errorDescription: String? {
            switch self {
            case .notConfigured: return String(localized: "請先填寫 WebDAV 網址、帳號與密碼")
            case .insecureURL: return String(localized: "WebDAV 網址必須以 https:// 開頭")
            case .http(let code): return String(localized: "WebDAV 伺服器回應錯誤（HTTP \(code)）")
            }
        }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func fileURL(_ cfg: WebDavConfig) throws -> URL {
        let base = cfg.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty, !cfg.username.isEmpty else { throw SyncError.notConfigured }
        guard base.lowercased().hasPrefix("https://"), var url = URL(string: base) else { throw SyncError.insecureURL }
        let name = cfg.filename.trimmingCharacters(in: .whitespaces)
        url.appendPathComponent(name.isEmpty ? "muse-switcher-sync.musebackup" : name)
        return url
    }

    private static func request(_ url: URL, method: String, cfg: WebDavConfig, password: String) -> URLRequest {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        let token = Data("\(cfg.username):\(password)".utf8).base64EncodedString()
        req.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        return req
    }

    static func upload(_ data: Data, cfg: WebDavConfig, password: String) async throws {
        guard !password.isEmpty else { throw SyncError.notConfigured }
        let url = try fileURL(cfg)
        var req = request(url, method: "PUT", cfg: cfg, password: password)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        var (_, resp) = try await session.upload(for: req, from: data)
        var code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        // Missing parent folder (409 Conflict / 404): create it with MKCOL and retry once (upstream #39).
        if code == 409 || code == 404 {
            await ensureParentDirs(of: url, cfg: cfg, password: password, session: session)
            (_, resp) = try await session.upload(for: req, from: data)
            code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        }
        guard (200..<300).contains(code) else { throw SyncError.http(code) }
    }

    /// MKCOL each folder above the file, outermost first. A leading "dav" segment (e.g. Jianguoyun)
    /// is the server root and is skipped. Errors are ignored: existing folders answer 405.
    static func parentDirURLs(of fileURL: URL) -> [URL] {
        let segs = fileURL.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        guard segs.count >= 2 else { return [] }
        let dirs = Array(segs.dropLast())
        let start = (dirs.first?.lowercased() == "dav" && dirs.count >= 2) ? 1 : 0
        guard var comps = URLComponents(url: fileURL, resolvingAgainstBaseURL: false) else { return [] }
        comps.query = nil
        comps.fragment = nil
        var out: [URL] = []
        for end in start..<dirs.count {
            comps.path = "/" + dirs[0...end].joined(separator: "/") + "/"
            if let u = comps.url { out.append(u) }
        }
        return out
    }

    private static func ensureParentDirs(of fileURL: URL, cfg: WebDavConfig, password: String, session: URLSession) async {
        for dir in parentDirURLs(of: fileURL) {
            let req = request(dir, method: "MKCOL", cfg: cfg, password: password)
            _ = try? await session.data(for: req)
        }
    }

    static func download(cfg: WebDavConfig, password: String) async throws -> Data {
        guard !password.isEmpty else { throw SyncError.notConfigured }
        let url = try fileURL(cfg)
        let req = request(url, method: "GET", cfg: cfg, password: password)
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw SyncError.http(code) }
        return data
    }
}
