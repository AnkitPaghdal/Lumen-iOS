import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Real episode names from TVmaze, for portals that only say "Episode 3".
enum TVMaze {
    private static let cache = Locked([String: [String: String]]())

    static let dropWords: Set<String> = [
        "hindi", "tamil", "telugu", "malayalam", "kannada", "bengali", "marathi", "punjabi", "gujarati", "urdu",
        "english", "eng", "dubbed", "dub", "multi", "audio", "dual", "subbed", "sub", "subs", "hd", "fhd", "uhd",
        "4k", "1080p", "720p", "480p", "hevc", "x264", "x265", "complete", "all", "episodes", "web", "series",
        "tv", "show", "netflix", "amazon", "prime", "hotstar", "zee5", "org"]

    /// Several cleaned versions of a portal title, best first.
    static func cleanedNames(_ raw: String) -> [String] {
        var s = raw
        // Bracketed tags: [4K], (2019), {Hindi}
        s = s.replacingOccurrences(of: "\\[[^\\]]*\\]|\\([^)]*\\)|\\{[^}]*\\}", with: " ", options: .regularExpression)
        // Prefixes like "EN | " or "IN - "
        s = s.replacingOccurrences(of: "^[A-Za-z]{2,3}\\s*[|:-]\\s*", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)web\\s*series", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "(?i)\\b(season|s)\\s*\\d+.*$", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[._|]+", with: " ", options: .regularExpression)
        let words = s.split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        let kept = words.filter { !dropWords.contains($0.lowercased()) && !($0.count == 4 && Int($0) != nil) }
        var out: [String] = []
        func add(_ v: String) {
            let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.count >= 2 && !out.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) { out.append(t) }
        }
        add(kept.joined(separator: " "))
        if let colon = kept.joined(separator: " ").split(separator: ":").first { add(String(colon)) }
        add(words.joined(separator: " "))
        if kept.count > 2 { add(kept.prefix(2).joined(separator: " ")) }
        return out
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: "and")
            .replacingOccurrences(of: "[^a-z0-9]", with: "", options: .regularExpression)
    }

    static func closeMatch(_ a: String, _ b: String) -> Bool {
        let x = normalize(a), y = normalize(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let (short, long) = x.count < y.count ? (x, y) : (y, x)
        return long.hasPrefix(short) && Double(short.count) / Double(long.count) >= 0.8
    }

    static func key(_ season: Int, _ number: Int) -> String { "\(season)x\(number)" }

    /// "1x3" -> episode name. Empty when no close match is found.
    static func episodeNames(for show: String) async -> [String: String] {
        let cacheKey = show.lowercased()
        if let hit = cache.with({ $0[cacheKey] }) { return hit }
        var result: [String: String] = [:]
        for name in cleanedNames(show).prefix(4) {
            guard let q = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://api.tvmaze.com/singlesearch/shows?embed=episodes&q=\(q)"),
                  let any = try? await HTTP.json(url),
                  let d = any as? [String: Any],
                  let found = d.str("name"), closeMatch(found, name) else { continue }
            for e in d.dict("_embedded")?.arr("episodes") ?? [] {
                if let s = e.int("season"), let n = e.int("number"), let t = e.str("name") { result[key(s, n)] = t }
            }
            if !result.isEmpty { break }
        }
        cache.with { $0[cacheKey] = result }
        return result
    }

    static func isGeneric(_ title: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || t.range(of: "^(episode|ep\\.?|серия|episodio|épisode)\\s*\\d+$", options: [.regularExpression, .caseInsensitive]) != nil
            || Int(t) != nil
    }
}
