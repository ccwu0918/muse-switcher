import Foundation
import SwiftUI
import UIKit
import WebKit

/// Saves files that Muse pages download (port of Android MediaDownloadHelper, simplified):
/// - https links and `Content-Disposition: attachment` responses go through WKDownload,
///   which keeps the account's own cookies;
/// - blob: / data: files (exported documents, .ovpn, .txt …) arrive from muse_bridge.js.
/// Files land in Documents/Downloads (visible in the Files app under "On My iPhone") and the
/// share sheet opens so the user can keep them elsewhere.
@MainActor
final class DownloadCenter: NSObject, ObservableObject {
    static let shared = DownloadCenter()
    static let maxBytes = 50 * 1024 * 1024

    struct SharedFile: Identifiable {
        let id = UUID()
        let url: URL
    }

    @Published var shareFile: SharedFile?
    weak var store: AppStore?

    private var destinations: [ObjectIdentifier: URL] = [:]

    var downloadsDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - File names

    static func safeFileName(_ raw: String, fallbackExtension: String? = nil) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        name = name.components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)).joined(separator: "_")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty { name = "download" }
        if name.count > 120 {
            let ext = (name as NSString).pathExtension
            let stem = String((name as NSString).deletingPathExtension.prefix(100))
            name = ext.isEmpty ? stem : "\(stem).\(ext)"
        }
        if (name as NSString).pathExtension.isEmpty, let ext = fallbackExtension, !ext.isEmpty {
            name += ".\(ext)"
        }
        return name
    }

    static func fileExtension(forMime mime: String) -> String? {
        let m = mime.lowercased().split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
        let table: [String: String] = [
            "text/plain": "txt", "text/markdown": "md", "text/csv": "csv", "text/html": "html",
            "application/json": "json", "application/pdf": "pdf", "application/zip": "zip",
            "image/png": "png", "image/jpeg": "jpg", "image/gif": "gif", "image/webp": "webp",
            "audio/mpeg": "mp3", "audio/wav": "wav", "video/mp4": "mp4",
            "application/x-openvpn-profile": "ovpn",
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document": "docx",
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": "xlsx",
            "application/vnd.openxmlformats-officedocument.presentationml.presentation": "pptx",
        ]
        return table[m]
    }

    func uniqueURL(for fileName: String) -> URL {
        let dir = downloadsDir
        var candidate = dir.appendingPathComponent(fileName)
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path), n < 999 {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    // MARK: - data: URLs

    /// Decodes a `data:` URL (base64 or percent-encoded). Returns nil for malformed input.
    static func decodeDataURL(_ raw: String) -> (data: Data, mime: String)? {
        guard raw.hasPrefix("data:"), let comma = raw.firstIndex(of: ",") else { return nil }
        let meta = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<comma])
        let payload = String(raw[raw.index(after: comma)...])
        let parts = meta.split(separator: ";").map { String($0) }
        let mime = parts.first.flatMap { $0.contains("/") ? $0 : nil } ?? "application/octet-stream"
        if parts.contains(where: { $0.lowercased() == "base64" }) {
            guard let d = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) else { return nil }
            return (d, mime)
        }
        guard let text = payload.removingPercentEncoding else { return nil }
        return (Data(text.utf8), mime)
    }

    // MARK: - Saving

    @discardableResult
    func save(_ data: Data, suggestedName: String, mime: String) -> URL? {
        guard data.count <= Self.maxBytes else {
            store?.show(String(localized: "檔案超過 50 MB，無法在 iPhone 上儲存"))
            return nil
        }
        let name = Self.safeFileName(suggestedName, fallbackExtension: Self.fileExtension(forMime: mime))
        let url = uniqueURL(for: name)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            finished(url)
            return url
        } catch {
            store?.show(String(localized: "儲存檔案失敗：\(error.localizedDescription)"))
            return nil
        }
    }

    private func finished(_ url: URL) {
        store?.show(String(localized: "已下載「\(url.lastPathComponent)」"))
        shareFile = SharedFile(url: url)
    }

    /// Handles a `download_request` message from muse_bridge.js.
    func handleBridgeRequest(webView: WKWebView, url raw: String, fileName: String, mimeType: String) {
        if raw.hasPrefix("data:") {
            guard let (data, mime) = Self.decodeDataURL(raw) else {
                store?.show(String(localized: "無法解析下載內容"))
                return
            }
            save(data, suggestedName: fileName, mime: mimeType.isEmpty ? mime : mimeType)
        } else if raw.hasPrefix("blob:") {
            Task { await fetchBlob(webView: webView, url: raw, fileName: fileName, mimeType: mimeType) }
        } else if let url = URL(string: raw), url.scheme?.lowercased() == "https" {
            webView.startDownload(using: URLRequest(url: url)) { [weak self] download in
                guard let self else { return }
                if !fileName.isEmpty { self.pendingNames[ObjectIdentifier(download)] = fileName }
                download.delegate = self
            }
        }
    }

    private var pendingNames: [ObjectIdentifier: String] = [:]

    /// blob: URLs only exist inside the page, so the page reads the blob and hands back a data: URL.
    private func fetchBlob(webView: WKWebView, url: String, fileName: String, mimeType: String) async {
        let js = """
        const r = await fetch(u);
        const b = await r.blob();
        if (b.size > max) { return { error: "too_large" }; }
        return await new Promise((resolve, reject) => {
          const fr = new FileReader();
          fr.onload = () => resolve({ data: String(fr.result || ""), type: b.type || "" });
          fr.onerror = () => reject(fr.error);
          fr.readAsDataURL(b);
        });
        """
        do {
            let result = try await webView.callAsyncJavaScript(js, arguments: ["u": url, "max": Self.maxBytes],
                                                               contentWorld: .page)
            guard let dict = result as? [String: Any] else { throw URLError(.cannotDecodeContentData) }
            if dict["error"] as? String == "too_large" {
                store?.show(String(localized: "檔案超過 50 MB，無法在 iPhone 上儲存"))
                return
            }
            guard let dataURL = dict["data"] as? String, let (data, mime) = Self.decodeDataURL(dataURL) else {
                throw URLError(.cannotDecodeContentData)
            }
            let type = (dict["type"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mime
            save(data, suggestedName: fileName, mime: mimeType.isEmpty ? type : mimeType)
        } catch {
            store?.show(String(localized: "下載失敗：\(error.localizedDescription)"))
        }
    }
}

extension DownloadCenter: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String) async -> URL? {
        if response.expectedContentLength > Int64(Self.maxBytes) {
            store?.show(String(localized: "檔案超過 50 MB，無法在 iPhone 上儲存"))
            return nil
        }
        let key = ObjectIdentifier(download)
        let preferred = pendingNames.removeValue(forKey: key) ?? suggestedFilename
        let name = Self.safeFileName(preferred, fallbackExtension: response.mimeType.flatMap(Self.fileExtension(forMime:)))
        let url = uniqueURL(for: name)
        destinations[key] = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        finished(url)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = ObjectIdentifier(download)
        if let url = destinations.removeValue(forKey: key) { try? FileManager.default.removeItem(at: url) }
        pendingNames[key] = nil
        store?.show(String(localized: "下載失敗：\(error.localizedDescription)"))
    }
}

/// Share sheet for a downloaded file (save to Files, AirDrop, open in another app).
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
