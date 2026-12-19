import Foundation

final class XtreamProvider: IPTVProvider {
    let profile: Profile
    private let password: String
    private let server: String

    private var liveCache: [LiveChannel]?
    private var vodCache: [VodItem]?
    private var seriesCache: [SeriesItem]?
    /// Some panels rewrite the base URL in user_info/server_info.
    private var streamBase: String

    init(profile: Profile, password: String) {
        self.profile = profile
        self.password = password
        self.server = profile.url.normalizedServer
        self.streamBase = profile.url.normalizedServer
    }

    private var u: String { profile.username.urlEncoded }
    private var p: String { password.urlEncoded }

    private func api(_ action: String? = nil, _ extra: [String: String] = [:]) throws -> URL {
        var s = "\(server)/player_api.php?username=\(u)&password=\(p)"
        if let action { s += "&action=\(action)" }
        for (k, v) in extra { s += "&\(k)=\(v.urlEncoded)" }
        guard let url = URL(string: s) else { throw ProviderError.badURL }
        return url
    }

    private func getArray(_ action: String, _ extra: [String: String] = [:]) async throws -> [[String: Any]] {
        let any = try await HTTP.json(try api(action, extra))
        if let a = any as? [[String: Any]] { return a }
        if let d = any as? [String: Any] { return d.values.compactMap { $0 as? [String: Any] } }
        return []
    }

    func login() async throws -> AccountInfo {
        let any = try await HTTP.json(try api())
        guard let root = any as? [String: Any], let ui = root.dict("user_info") else {
            throw ProviderError.auth("This doesn't look like an Xtream Codes server. Check the address.")
        }
        if ui.int("auth") == 0 {
            throw ProviderError.auth("Wrong username or password.")
        }
        let status = ui.str("status")
        if let status, status.lowercased() != "active" {
            throw ProviderError.auth("Account status: \(status).")
        }
        if let si = root.dict("server_info"), let host = si.str("url"), let port = si.str("port") {
            let proto = si.str("server_protocol") ?? (server.hasPrefix("https") ? "https" : "http")
            let portPart = (proto == "https" ? si.str("https_port") : port) ?? port
            // Only trust the advertised base when it is a plain host; keeps user-entered URL otherwise.
            if !host.contains("/"), !host.isEmpty, profile.url.normalizedServer.contains(host) {
                streamBase = "\(proto)://\(host):\(portPart)"
            }
        }
        return AccountInfo(
            status: status,
            expires: ui.dbl("exp_date").map { Date(timeIntervalSince1970: $0) },
            maxConnections: ui.int("max_connections"),
            activeConnections: ui.int("active_cons"),
            note: ui.str("message"))
    }

    // MARK: Categories
    private func cats(_ action: String) async throws -> [MediaCategory] {
        try await getArray(action).compactMap { d in
            guard let id = d.str("category_id"), let name = d.str("category_name") else { return nil }
            return MediaCategory(id: id, name: name)
        }
    }
    func liveCategories() async throws -> [MediaCategory] { try await cats("get_live_categories") }
    func vodCategories() async throws -> [MediaCategory] { try await cats("get_vod_categories") }
    func seriesCategories() async throws -> [MediaCategory] { try await cats("get_series_categories") }

    // MARK: Live
    func liveChannels(category: String?) async throws -> [LiveChannel] {
        if liveCache == nil {
            liveCache = try await getArray("get_live_streams").compactMap { d in
                guard let id = d.str("stream_id") else { return nil }
                return LiveChannel(id: id, name: d.str("name") ?? "Channel \(id)", number: d.int("num"),
                                   logo: d.url("stream_icon"), categoryId: d.str("category_id"),
                                   epgId: d.str("epg_channel_id"), source: id,
                                   hasArchive: d.bool("tv_archive"))
            }
        }
        let all = liveCache ?? []
        guard let category else { return all }
        return all.filter { $0.categoryId == category }
    }

    func liveURL(_ id: String, ext: String) -> URL? {
        URL(string: "\(streamBase)/live/\(u)/\(p)/\(id).\(ext)")
    }

    func resolve(live: LiveChannel) async throws -> URL {
        guard let url = liveURL(live.source, ext: "m3u8") else { throw ProviderError.badURL }
        return url
    }

    func shortEPG(_ channel: LiveChannel) async throws -> [EPGEntry] {
        let any = try await HTTP.json(try api("get_short_epg", ["stream_id": channel.id, "limit": "6"]))
        guard let root = any as? [String: Any], let list = root.arr("epg_listings") else { return [] }
        return list.compactMap { d in
            guard let s = d.dbl("start_timestamp"), let e = d.dbl("stop_timestamp") else { return nil }
            return EPGEntry(title: Self.b64(d.str("title")) ?? "", description: Self.b64(d.str("description")),
                            start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: e))
        }
    }

    static func b64(_ s: String?) -> String? {
        guard let s else { return nil }
        if let d = Data(base64Encoded: s), let t = String(data: d, encoding: .utf8) { return t }
        return s
    }

    // MARK: VOD
    func vodItems(category: String?) async throws -> [VodItem] {
        if vodCache == nil {
            vodCache = try await getArray("get_vod_streams").compactMap { d in
                guard let id = d.str("stream_id") else { return nil }
                return VodItem(id: id, name: d.str("name") ?? "Movie", poster: d.url("stream_icon"),
                               categoryId: d.str("category_id"), rating: d.dbl("rating"),
                               year: d.str("year"), plot: nil,
                               added: d.dbl("added").map { Date(timeIntervalSince1970: $0) },
                               containerExtension: d.str("container_extension"), source: id)
            }
        }
        let all = vodCache ?? []
        guard let category else { return all }
        return all.filter { $0.categoryId == category }
    }

    func vodDetail(_ item: VodItem) async throws -> VodDetail {
        let any = try await HTTP.json(try api("get_vod_info", ["vod_id": item.id]))
        guard let root = any as? [String: Any] else { return VodDetail(item: item) }
        let info = root.dict("info") ?? [:]
        var it = item
        if let ext = root.dict("movie_data")?.str("container_extension") { it.containerExtension = ext }
        if it.poster == nil { it.poster = info.url("movie_image") ?? info.url("cover_big") }
        let backdrop: URL? = (info["backdrop_path"] as? [String])?.first.flatMap(URL.init(string:))
        return VodDetail(item: it, plot: info.str("plot") ?? info.str("description"), cast: info.str("cast") ?? info.str("actors"),
                         director: info.str("director"), genre: info.str("genre"),
                         durationText: info.str("duration"), backdrop: backdrop)
    }

    func resolve(vod: VodItem) async throws -> URL {
        let ext = vod.containerExtension ?? "mp4"
        guard let url = URL(string: "\(streamBase)/movie/\(u)/\(p)/\(vod.source).\(ext)") else { throw ProviderError.badURL }
        return url
    }

    // MARK: Series
    func series(category: String?) async throws -> [SeriesItem] {
        if seriesCache == nil {
            seriesCache = try await getArray("get_series").compactMap { d in
                guard let id = d.str("series_id") else { return nil }
                return SeriesItem(id: id, name: d.str("name") ?? "Series", poster: d.url("cover"),
                                  categoryId: d.str("category_id"), rating: d.dbl("rating"),
                                  year: d.str("year") ?? d.str("releaseDate").map { String($0.prefix(4)) },
                                  plot: d.str("plot"),
                                  added: d.dbl("last_modified").map { Date(timeIntervalSince1970: $0) })
            }
        }
        let all = seriesCache ?? []
        guard let category else { return all }
        return all.filter { $0.categoryId == category }
    }

    func seriesDetail(_ s: SeriesItem) async throws -> SeriesDetail {
        let any = try await HTTP.json(try api("get_series_info", ["series_id": s.id]))
        guard let root = any as? [String: Any] else { throw ProviderError.parse("series info") }
        var item = s
        if let info = root.dict("info") {
            item.plot = info.str("plot") ?? item.plot
            if item.poster == nil { item.poster = info.url("cover") }
        }
        var seasons: [Int: [Episode]] = [:]
        // episodes can be a dict {"1": [...]} or an array of arrays
        var groups: [(Int?, [[String: Any]])] = []
        if let dict = root["episodes"] as? [String: Any] {
            for (k, v) in dict { if let a = v as? [[String: Any]] { groups.append((Int(k), a)) } }
        } else if let arr = root["episodes"] as? [[[String: Any]]] {
            for a in arr { groups.append((nil, a)) }
        }
        for (key, eps) in groups {
            for e in eps {
                guard let id = e.str("id") else { continue }
                let season = e.int("season") ?? key ?? 1
                let info = e.dict("info") ?? [:]
                let ext = e.str("container_extension") ?? "mp4"
                let ep = Episode(id: id, title: e.str("title") ?? "Episode", season: season,
                                 number: e.int("episode_num") ?? 0, plot: info.str("plot"),
                                 still: info.url("movie_image"), durationSecs: info.int("duration_secs"),
                                 source: "\(streamBase)/series/\(u)/\(p)/\(id).\(ext)")
                seasons[season, default: []].append(ep)
            }
        }
        for k in seasons.keys { seasons[k]?.sort { $0.number < $1.number } }
        return SeriesDetail(series: item, seasons: seasons)
    }

    func resolve(episode: Episode, of series: SeriesItem) async throws -> URL { try directURL(episode.source) }
}
