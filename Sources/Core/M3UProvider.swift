import Foundation

/// Plain M3U / M3U8 playlists. Entries are split into live, movies and series by their URL
/// (`/movie/`, `/series/`) or file extension, and grouped by `group-title`.
final class M3UProvider: IPTVProvider {
    let profile: Profile
    private var loaded = false
    private var live: [LiveChannel] = []
    private var vod: [VodItem] = []
    private var seriesList: [SeriesItem] = []
    private var episodes: [String: [Episode]] = [:]
    private var liveCats: [MediaCategory] = []
    private var vodCats: [MediaCategory] = []
    private var seriesCats: [MediaCategory] = []

    init(profile: Profile) { self.profile = profile }

    struct Entry { var name: String; var attrs: [String: String]; var url: String }

    static func parse(_ text: String) -> [Entry] {
        var out: [Entry] = []
        var pendingName: String?
        var pendingAttrs: [String: String] = [:]
        let attrRegex = try? NSRegularExpression(pattern: "([a-zA-Z0-9_-]+)=\"([^\"]*)\"")
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXTINF") {
                var attrs: [String: String] = [:]
                let ns = line as NSString
                attrRegex?.enumerateMatches(in: line, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
                    guard let m else { return }
                    attrs[ns.substring(with: m.range(at: 1)).lowercased()] = ns.substring(with: m.range(at: 2))
                }
                // Name is after the last comma that is outside quotes.
                var name = ""
                var inQuote = false
                var lastComma: String.Index?
                for i in line.indices {
                    if line[i] == "\"" { inQuote.toggle() }
                    else if line[i] == ",", !inQuote { lastComma = i }
                }
                if let c = lastComma { name = String(line[line.index(after: c)...]).trimmingCharacters(in: .whitespaces) }
                pendingName = name.isEmpty ? (attrs["tvg-name"] ?? "Untitled") : name
                pendingAttrs = attrs
            } else if line.hasPrefix("#EXTGRP:") {
                pendingAttrs["group-title"] = pendingAttrs["group-title"] ?? String(line.dropFirst(8))
            } else if line.hasPrefix("#") {
                continue
            } else {
                out.append(Entry(name: pendingName ?? line, attrs: pendingAttrs, url: line))
                pendingName = nil
                pendingAttrs = [:]
            }
        }
        return out
    }

    static func kind(of e: Entry) -> MediaType {
        let u = e.url.lowercased()
        if u.contains("/series/") { return .series }
        if u.contains("/movie/") || u.contains("/movies/") { return .movie }
        for ext in [".mp4", ".mkv", ".avi", ".mov", ".m4v", ".webm"] where u.hasSuffix(ext) { return .movie }
        return .live
    }

    private static let seRegex = try? NSRegularExpression(pattern: "^(.*?)[\\s._-]*[Ss](\\d{1,2})\\s*[Ee](\\d{1,3})")

    private func load() async throws {
        if loaded { return }
        guard let url = URL(string: profile.url.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw ProviderError.badURL }
        let data = try await HTTP.data(url, headers: ["User-Agent": "Lumen/1.0 (iOS)"])
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw ProviderError.parse("not text")
        }
        guard text.contains("#EXTM3U") || text.contains("#EXTINF") else {
            throw ProviderError.parse("not an M3U playlist")
        }
        let entries = Self.parse(text)
        var lc: [String: String] = [:], vc: [String: String] = [:], sc: [String: String] = [:]
        var lcOrder: [String] = [], vcOrder: [String] = [], scOrder: [String] = []
        var seriesMap: [String: SeriesItem] = [:]
        var seriesOrder: [String] = []
        var n = 0
        func catId(_ name: String, _ dict: inout [String: String], _ order: inout [String]) -> String {
            if let id = dict[name] { return id }
            let id = "\(order.count + 1)"
            dict[name] = id; order.append(name); return id
        }
        for e in entries {
            n += 1
            let group = e.attrs["group-title"].flatMap { $0.isEmpty ? nil : $0 } ?? "Uncategorised"
            let logo = e.attrs["tvg-logo"].flatMap { URL(string: $0) }
            switch Self.kind(of: e) {
            case .live:
                let cid = catId(group, &lc, &lcOrder)
                live.append(LiveChannel(id: "l\(n)", name: e.name, number: Int(e.attrs["tvg-chno"] ?? "") ?? live.count + 1,
                                        logo: logo, categoryId: cid, epgId: e.attrs["tvg-id"], source: e.url))
            case .movie:
                let cid = catId(group, &vc, &vcOrder)
                let ext = (e.url as NSString).pathExtension
                vod.append(VodItem(id: "m\(n)", name: e.name, poster: logo, categoryId: cid, rating: nil, year: nil,
                                   plot: nil, added: nil, containerExtension: ext.isEmpty ? nil : ext, source: e.url))
            case .series:
                let cid = catId(group, &sc, &scOrder)
                var showName = e.name, season = 1, number = episodes.count + 1
                let ns = e.name as NSString
                if let m = Self.seRegex?.firstMatch(in: e.name, range: NSRange(location: 0, length: ns.length)) {
                    showName = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
                    season = Int(ns.substring(with: m.range(at: 2))) ?? 1
                    number = Int(ns.substring(with: m.range(at: 3))) ?? number
                }
                if showName.isEmpty { showName = e.name }
                let sid = "s-\(cid)-\(showName.lowercased())"
                if seriesMap[sid] == nil {
                    seriesMap[sid] = SeriesItem(id: sid, name: showName, poster: logo, categoryId: cid, rating: nil, year: nil, plot: nil, added: nil)
                    seriesOrder.append(sid)
                }
                episodes[sid, default: []].append(Episode(id: "e\(n)", title: e.name, season: season, number: number,
                                                          plot: nil, still: logo, durationSecs: nil, source: e.url))
            }
        }
        liveCats = lcOrder.map { MediaCategory(id: lc[$0]!, name: $0) }
        vodCats = vcOrder.map { MediaCategory(id: vc[$0]!, name: $0) }
        seriesCats = scOrder.map { MediaCategory(id: sc[$0]!, name: $0) }
        seriesList = seriesOrder.compactMap { seriesMap[$0] }
        loaded = true
    }

    func login() async throws -> AccountInfo {
        loaded = false
        live = []; vod = []; seriesList = []; episodes = [:]
        try await load()
        return AccountInfo(status: "Playlist loaded", note: "\(live.count) channels · \(vod.count) movies · \(seriesList.count) series")
    }

    func liveCategories() async throws -> [MediaCategory] { try await load(); return liveCats }
    func liveChannels(category: String?) async throws -> [LiveChannel] {
        try await load()
        guard let category else { return live }
        return live.filter { $0.categoryId == category }
    }
    func vodCategories() async throws -> [MediaCategory] { try await load(); return vodCats }
    func vodItems(category: String?) async throws -> [VodItem] {
        try await load()
        guard let category else { return vod }
        return vod.filter { $0.categoryId == category }
    }
    func seriesCategories() async throws -> [MediaCategory] { try await load(); return seriesCats }
    func series(category: String?) async throws -> [SeriesItem] {
        try await load()
        guard let category else { return seriesList }
        return seriesList.filter { $0.categoryId == category }
    }
    func seriesDetail(_ s: SeriesItem) async throws -> SeriesDetail {
        try await load()
        var seasons: [Int: [Episode]] = [:]
        for e in episodes[s.id] ?? [] { seasons[e.season, default: []].append(e) }
        for k in seasons.keys { seasons[k]?.sort { $0.number < $1.number } }
        return SeriesDetail(series: s, seasons: seasons)
    }

    func resolve(live: LiveChannel) async throws -> URL { try directURL(live.source) }
    func resolve(vod: VodItem) async throws -> URL { try directURL(vod.source) }
    func resolve(episode: Episode, of series: SeriesItem) async throws -> URL { try directURL(episode.source) }
}
