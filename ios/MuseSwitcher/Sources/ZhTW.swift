import Foundation

/// Simplified → Taiwan Traditional (Taiwan IT terms) converter, same tables and
/// algorithm as the desktop zh-TW display layer (zh_tw_table.json).
final class ZhTW {
    static let shared = ZhTW()

    private var chars: [Character: String] = [:]
    private var phrases: [String: String] = [:]
    private var overrides: [(String, String)] = []
    private var regexes: [(NSRegularExpression, String)] = []
    private var maxPhraseLen = 1

    private init() {
        guard let url = Bundle.main.url(forResource: "zh_tw_table", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let c = obj["chars"] as? [String: String] {
            for (k, v) in c { if let ch = k.first, k.count == 1 { chars[ch] = v } }
        }
        phrases = obj["phrases"] as? [String: String] ?? [:]
        maxPhraseLen = phrases.keys.map(\.count).max() ?? 1
        if let o = obj["overrides"] as? [[String]] {
            overrides = o.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
        }
        if let r = obj["regex"] as? [[String]] {
            regexes = r.compactMap { pair in
                guard pair.count == 2, let rx = try? NSRegularExpression(pattern: pair[0]) else { return nil }
                return (rx, pair[1])
            }
        }
    }

    private static func isCJK(_ ch: Character) -> Bool {
        guard let s = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        return (0x3400...0x9FFF).contains(Int(s.value))
    }

    private func convertRun(_ run: [Character]) -> String {
        let key = String(run)
        if let hit = phrases[key] { return hit }
        var out = ""
        var i = 0
        while i < run.count {
            var matched = false
            var len = min(maxPhraseLen, run.count - i)
            while len >= 2 {
                if let hit = phrases[String(run[i..<(i + len)])] {
                    out += hit
                    i += len
                    matched = true
                    break
                }
                len -= 1
            }
            if !matched {
                out += chars[run[i]] ?? String(run[i])
                i += 1
            }
        }
        return out
    }

    func convert(_ text: String) -> String {
        guard text.contains(where: Self.isCJK) else { return text }
        var out = ""
        var run: [Character] = []
        for ch in text {
            if Self.isCJK(ch) {
                run.append(ch)
            } else {
                if !run.isEmpty { out += convertRun(run); run.removeAll() }
                out.append(ch)
            }
        }
        if !run.isEmpty { out += convertRun(run) }
        for (a, b) in overrides where out.contains(a) {
            out = out.replacingOccurrences(of: a, with: b)
        }
        for (rx, rep) in regexes {
            let range = NSRange(out.startIndex..., in: out)
            out = rx.stringByReplacingMatches(in: out, range: range, withTemplate: rep)
        }
        return out
    }
}

extension String {
    /// Taiwan Traditional when the app shows Traditional Chinese; unchanged otherwise.
    var zhTW: String { AppLanguage.convertsToTraditional ? ZhTW.shared.convert(self) : self }
    /// For text sent to Muse (quick prompts): also asks for Traditional instead of Simplified
    /// Chinese replies, like upstream translateZhPromptToTw / ZhTw.convertPrompt.
    var zhTWPrompt: String {
        AppLanguage.convertsToTraditional ? zhTW.replacingOccurrences(of: "簡體中文", with: "繁體中文") : self
    }
}
