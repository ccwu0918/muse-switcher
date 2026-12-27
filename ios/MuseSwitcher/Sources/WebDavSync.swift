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
            case .notConfigured: return "請先填寫 WebDAV 網址、帳號與密碼"
            case .insecureURL: return "WebDAV 網址必須以 https:// 開頭"
            case .http(let code): return "WebDAV 伺服器回應錯誤（HTTP \(code)）"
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
        let (_, resp) = try await session.upload(for: req, from: data)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw SyncError.http(code) }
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
