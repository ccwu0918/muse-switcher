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

    // MARK: - Batch pipeline

    /// Next account for a batch job: selected (or all), signed in, not busy, not
    /// already tried for this job, past its cooldown and above the quota floor.
    /// Unknown quota counts as 50%. Highest remaining quota wins.
    static func pickBatchAccount(_ accounts: [AccountRecord], selected: [String], busy: Set<String>,
                                 tried: Set<String>, minRemaining: Int,
                                 availableAtMs: [String: Int64], now: Int64) -> AccountRecord? {
        let candidates = accounts.filter { a in
            if !selected.isEmpty && !selected.contains(a.id) { return false }
            if a.authState == "logged_out" { return false }
            if busy.contains(a.id) || tried.contains(a.id) { return false }
            if let t = availableAtMs[a.id], t > now { return false }
            if let r = remainingQuotaPercent(a), r < max(1, minRemaining) { return false }
            return true
        }
        return candidates.max { a, b in
            let ra = remainingQuotaPercent(a) ?? 50, rb = remainingQuotaPercent(b) ?? 50
            if ra != rb { return ra < rb }
            return a.createdAtMs > b.createdAtMs
        }
    }

    /// Splits pasted text into prompts: one per line, one per blank-line paragraph,
    /// or the whole text repeated. At most 200.
    static func splitPrompts(_ text: String, mode: Int, repeatCount: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        switch mode {
        case 2:
            return Array(repeating: trimmed, count: min(200, max(1, repeatCount)))
        case 1:
            let normalized = trimmed.replacingOccurrences(of: "\r\n", with: "\n")
            var parts: [String] = []
            var current: [String] = []
            for line in normalized.components(separatedBy: "\n") {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    if !current.isEmpty { parts.append(current.joined(separator: "\n")); current = [] }
                } else {
                    current.append(line)
                }
            }
            if !current.isEmpty { parts.append(current.joined(separator: "\n")) }
            return Array(parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.prefix(200))
        default:
            return Array(trimmed.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .prefix(200))
        }
    }
}
