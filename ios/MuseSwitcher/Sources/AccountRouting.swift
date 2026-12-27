import Foundation

/// Best-quota routing and cross-account Continue handoff (port of Android AccountRouting).
enum AccountRouting {
    static let maxTranscriptChars = 3600

    static func remainingQuotaPercent(_ account: AccountRecord) -> Int? {
        guard let q = account.quota else { return nil }
        if let r = q.remainingPercent { return min(max(r, 0), 100) }
        if let u = q.usedPercent { return min(max(100 - u, 0), 100) }
        return nil
    }

    /// Healthiest account with the most remaining quota; skips logged-out accounts
    /// and, optionally, the current one.
    static func pickBestQuotaAccount(_ accounts: [AccountRecord], excluding excludeId: String? = nil) -> AccountRecord? {
        let candidates = accounts.filter { $0.id != excludeId && $0.authState != "logged_out" }
        func rank(_ a: AccountRecord) -> (Int, Int, Int, Int64) {
            let rem = remainingQuotaPercent(a)
            let tier: Int
            if let r = rem { tier = r > 0 ? 2 : 0 } else { tier = 1 }
            return (tier, rem ?? -1, a.pinned ? 1 : 0, -a.createdAtMs)
        }
        return candidates.max { rank($0) < rank($1) }
    }

    static func buildContinueHandoffPrompt(rawTranscript: String, sourceAlias: String) -> String {
        var cleaned = rawTranscript.replacingOccurrences(of: "\r\n", with: "\n")
        while cleaned.contains("\n\n\n") { cleaned = cleaned.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = cleaned.count > maxTranscriptChars ? "…\n" + String(cleaned.suffix(maxTranscriptChars)) : cleaned
        let alias = sourceAlias.trimmingCharacters(in: .whitespaces).isEmpty ? "Muse" : sourceAlias
        var lines: [String] = []
        lines.append("【跨帳號接續對話 · 來自「\(alias)」】")
        lines.append("以下是上一個帳號最近的對話內容，請直接接續進度繼續處理：")
        lines.append("")
        lines.append(clipped.isEmpty ? "（沒有擷取到最近的對話內容，請繼續我剛才的任務）" : clipped)
        lines.append("")
        lines.append("請確認你已理解上述內容，並直接進行下一步。")
        return lines.joined(separator: "\n")
    }
}
