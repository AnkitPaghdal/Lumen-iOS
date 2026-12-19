import Foundation

/// Stalker / Ministra middleware (MAG emulation). The identity (MAC, serial, device ids)
/// comes from the profile — either one the provider issued or a generated one.
final class StalkerProvider: IPTVProvider {
    let profile: Profile
    private let base: String          // e.g. http://host:port
    private var endpoint: String?     // resolved load.php / portal.php URL
    private var token: String = ""
    private var authed = false
    private var liveCache: [LiveChannel]?
    private var vodPages: [String: [VodItem]] = [:]
    private var seriesPages: [String: [SeriesItem]] = [:]
    private var livePages: [String: [LiveChannel]] = [:]
    /// Series that the portal lists inside VOD (older portals): id -> (cmd, episode numbers)
    private var vodSeries: [String: (String, [Int])] = [:]
    private var loginTask: Task<AccountInfo, Error>?
    private var endpointKey: String { "stalker-endpoint-\(profile.id.uuidString)" }

    static let userAgent = "Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 (KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 1812 Safari/533.3"

    init(profile: Profile) {
        self.profile = profile
        var s = profile.url.normalizedServer
        for suffix in ["/c", "/stalker_portal/c", "/portal.php", "/server/load.php", "/stalker_portal/server/load.php"] {
            if s.lowercased().hasSuffix(suffix) { s = String(s.dropLast(suffix.count)); break }
        }
        base = s
    }

    var mac: String { profile.mac.uppercased() }
    var serial: String {
        if !profile.serial.isEmpty { return profile.serial }
        return String(Hashing.sha256Hex(mac).prefix(13))
    }
    var deviceId: String { profile.deviceId.isEmpty ? Hashing.sha256Hex(mac) : profile.deviceId }
    var deviceId2: String { profile.deviceId2.isEmpty ? deviceId : profile.deviceId2 }
    var signature: String {
        if let s = profile.signature, !s.isEmpty { return s }
        return Hashing.sha256Hex(serial + mac)
    }
    var model: String { (profile.stbModel?.isEmpty == false ? profile.stbModel : nil) ?? "MAG250" }
    var agent: String { (profile.userAgent?.isEmpty == false ? profile.userAgent : nil) ?? Self.userAgent }
    var tz: String { (profile.timezone?.isEmpty == false ? profile.timezone : nil) ?? TimeZone.current.identifier }
    var lang: String { (profile.language?.isEmpty == false ? profile.language : nil) ?? "en" }

    private var headers: [String: String] {
        var h: [String: String] = [
            "User-Agent": agent,
            "X-User-Agent": "Model: \(model); Link: WiFi",
            "Referer": base + "/c/",
            "Accept": "*/*",
            "Cookie": "mac=\(mac.urlEncoded); stb_lang=\(lang); timezone=\(tz.urlEncoded)"
        ]
        if !token.isEmpty { h["Authorization"] = "Bearer \(token)" }
        return h
    }

    private func url(_ ep: String, _ params: [(String, String)]) throws -> URL {
        var s = ep + "?"
        s += params.map { "\($0.0)=\($0.1.urlEncoded)" }.joined(separator: "&")
        s += "&JsHttpRequest=1-xml"
        guard let u = URL(string: s) else { throw ProviderError.badURL }
        return u
    }

    private func call(_ params: [(String, String)]) async throws -> Any? {
        guard let ep = endpoint else { throw ProviderError.message("Not connected to the portal yet.") }
        let any = try await HTTP.json(try url(ep, params), headers: headers)
        return (any as? [String: Any])?["js"]
    }

    private func findEndpoint() async throws {
        if endpoint != nil { return }
        var candidates = ["/portal.php", "/server/load.php", "/stalker_portal/server/load.php", "/c/portal.php"]
        if let forced = profile.portalPath, !forced.isEmpty {
            candidates = [forced.hasPrefix("/") ? forced : "/" + forced]
        }
        // Try the path that worked last time first.
        if let saved = UserDefaults.standard.string(forKey: endpointKey), let i = candidates.firstIndex(of: saved) {
            candidates.remove(at: i)
            candidates.insert(saved, at: 0)
        }
        var lastError: Error = ProviderError.message("No Stalker portal found at this address.")
        for c in candidates {
            let ep = base + c
            do {
                let u = try url(ep, [("type", "stb"), ("action", "handshake"), ("token", ""), ("prehash", "0")])
                let any = try await HTTP.json(u, headers: headers)
                if let js = (any as? [String: Any])?.dict("js"), let t = js.str("token") {
                    endpoint = ep
                    token = t
                    UserDefaults.standard.set(c, forKey: endpointKey)
                    return
                }
            } catch { lastError = error }
        }
        throw lastError
    }

    /// Several screens may ask at once; they all share one login.
    func login() async throws -> AccountInfo {
        if let t = loginTask { return try await t.value }
        let t = Task { try await self.performLogin() }
        loginTask = t
        defer { loginTask = nil }
        return try await t.value
    }

    private func performLogin() async throws -> AccountInfo {
        guard !mac.isEmpty else { throw ProviderError.auth("This portal needs a MAC address.") }
        authed = false
        token = ""
        endpoint = nil
        try await findEndpoint()

        let metrics = "{\"mac\":\"\(mac)\",\"sn\":\"\(serial)\",\"type\":\"STB\",\"model\":\"\(model)\",\"uid\":\"\(deviceId)\",\"random\":\"\"}"
        var lastStatus = 0
        for attempt in 0..<4 {
            let ts = String(Int(Date().timeIntervalSince1970))  // seconds — ms triggers "Time out of sync"
            let params: [(String, String)] = [
                ("type", "stb"), ("action", "get_profile"), ("hd", "1"),
                ("ver", "ImageDescription: 0.2.18-r23-250; ImageDate: Thu Sep 13 11:31:16 EEST 2018; PORTAL version: 5.6.2; API Version: JS API version: 343; STB API version: 146; Player Engine version: 0x58c"),
                ("num_banks", "2"), ("sn", serial), ("stb_type", model), ("client_type", "STB"),
                ("image_version", profile.imageVersion ?? "220"), ("video_out", "hdmi"), ("device_id", deviceId), ("device_id2", deviceId2),
                ("signature", signature), ("auth_second_step", attempt == 0 ? "0" : "1"), ("hw_version", profile.hwVersion ?? "1.7-BD-00"),
                ("not_valid_token", "0"), ("metrics", metrics), ("hw_version_2", String(Hashing.sha256Hex(mac).lowercased().prefix(40))),
                ("timestamp", ts), ("api_signature", "262"), ("prehash", "")
            ]
            let js = try await call(params) as? [String: Any]
            if let t2 = js?.str("token"), !t2.isEmpty { token = t2 }
            let status = js?.int("status") ?? 0
            lastStatus = status
            if status == 2 {
                // "Authentication request" — portal may want a second step; retry shortly.
                try? await Task.sleep(nanoseconds: 300_000_000)
                continue
            }
            if status != 0, let blocked = js?.str("block_msg") ?? js?.str("msg") {
                throw ProviderError.auth("Portal says: \(blocked)")
            }
            break
        }
        if lastStatus == 2 {
            throw ProviderError.auth("The portal keeps asking for authentication (status 2). This line is usually locked to the provider's own app or needs the MAC registered with your provider.")
        }

        // Verify with a real content call before declaring success (account info is fetched alongside).
        async let accountJS = try? call([("type", "account_info"), ("action", "get_main_info")])
        _ = try await call([("type", "itv"), ("action", "get_genres")])
        authed = true

        var info = AccountInfo()
        if let acc = await accountJS as? [String: Any] {
            info.note = acc.str("phone") ?? acc.str("fname")
            if let end = acc.str("end_date"), let d = Self.dateFormatter.date(from: end) { info.expires = d }
        }
        info.status = "Active"
        return info
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.locale = Locale(identifier: "en_US_POSIX"); return f
    }()

    private func ensure() async throws { if !authed { _ = try await login() } }

    private func abs(_ s: String?) -> URL? {
        guard let s, !s.isEmpty else { return nil }
        if s.hasPrefix("http") { return URL(string: s) }
        return URL(string: base + (s.hasPrefix("/") ? "" : "/") + s)
    }

    private func genres(_ type: String, action: String) async throws -> [MediaCategory] {
        try await ensure()
        let js = try await call([("type", type), ("action", action)])
        let arr = js as? [[String: Any]] ?? []
        return arr.compactMap { d in
            guard let id = d.str("id"), let t = d.str("title") ?? d.str("name") else { return nil }
            if id == "*" { return nil }
            return MediaCategory(id: id, name: t)
        }
    }

    // MARK: Live
    func liveCategories() async throws -> [MediaCategory] { try await genres("itv", action: "get_genres") }

    func liveChannels(category: String?) async throws -> [LiveChannel] {
        try await ensure()
        // One category: ask the portal for just that genre, page by page in parallel. This is far
        // quicker than downloading every channel on big portals.
        if let category, liveCache == nil {
            if let c = livePages[category] { return c }
            let data = try await orderedList(type: "itv", extra: [("genre", category), ("fav", "0"), ("hd", "0")],
                                             maxPages: 60, sort: "number")
            let list: [LiveChannel] = data.compactMap { d in
                guard let id = d.str("id"), let cmd = d.str("cmd") else { return nil }
                return LiveChannel(id: id, name: d.str("name") ?? "Channel", number: d.int("number"),
                                   logo: abs(d.str("logo")), categoryId: d.str("tv_genre_id") ?? category,
                                   epgId: d.str("xmltv_id"), source: cmd, hasArchive: d.bool("tv_archive"))
            }
            livePages[category] = list
            return list
        }
        if liveCache == nil {
            let js = try await call([("type", "itv"), ("action", "get_all_channels")]) as? [String: Any]
            let data = js?.arr("data") ?? []
            liveCache = data.compactMap { d in
                guard let id = d.str("id"), let cmd = d.str("cmd") else { return nil }
                return LiveChannel(id: id, name: d.str("name") ?? "Channel", number: d.int("number"),
                                   logo: abs(d.str("logo")), categoryId: d.str("tv_genre_id"),
                                   epgId: d.str("xmltv_id"), source: cmd, hasArchive: d.bool("tv_archive"))
            }
        }
        let all = liveCache ?? []
        guard let category else { return all }
        return all.filter { $0.categoryId == category }
    }

    func shortEPG(_ channel: LiveChannel) async throws -> [EPGEntry] {
        try await ensure()
        let js = try await call([("type", "itv"), ("action", "get_short_epg"), ("ch_id", channel.id), ("size", "6")])
        let arr = js as? [[String: Any]] ?? []
        return arr.compactMap { d in
            guard let s = d.dbl("start_timestamp"), let e = d.dbl("stop_timestamp") else { return nil }
            return EPGEntry(title: d.str("name") ?? "", description: d.str("descr"),
                            start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: e))
        }
    }

    private func createLink(type: String, cmd: String, series: String = "") async throws -> URL {
        try await ensure()
        // Some portals already give a direct URL inside cmd ("ffmpeg http://...") that needs no create_link.
        let js = try await call([("type", type), ("action", "create_link"), ("cmd", cmd), ("series", series),
                                 ("forced_storage", "undefined"), ("disable_ad", "0"), ("download", "0")]) as? [String: Any]
        var link = js?.str("cmd") ?? cmd
        for prefix in ["ffmpeg ", "ffrt ", "ffrt2 ", "ffrt3 ", "ffrt4 ", "auto "] where link.hasPrefix(prefix) {
            link = String(link.dropFirst(prefix.count))
        }
        link = link.trimmingCharacters(in: .whitespaces)
        if link.contains("stream=&") || link.hasSuffix("stream=") {
            throw ProviderError.message("The portal didn't return a stream for this item.")
        }
        return try directURL(link)
    }

    func resolve(live: LiveChannel) async throws -> URL { try await createLink(type: "itv", cmd: live.source) }

    // MARK: VOD
    private var rawVodCats: [MediaCategory]?
    /// VOD categories that look like series when the portal has no separate series section.
    private var seriesCatIds: Set<String> = []

    static let seriesWords = try? NSRegularExpression(
        pattern: "series|serie\\b|seasons?|episod|tv ?shows?|\\bshows?\\b|dizi|novela|kdrama|k-drama|anime",
        options: [.caseInsensitive])

    static func looksLikeSeries(_ name: String) -> Bool {
        let r = NSRange(location: 0, length: (name as NSString).length)
        return seriesWords?.firstMatch(in: name, range: r) != nil
    }

    private func allVodCategories() async throws -> [MediaCategory] {
        if let c = rawVodCats { return c }
        let c = try await genres("vod", action: "get_categories")
        rawVodCats = c
        return c
    }

    /// Movies only: series-looking categories go to the Series tab when the portal mixes them in VOD.
    func vodCategories() async throws -> [MediaCategory] {
        let all = try await allVodCategories()
        _ = try? await seriesCategories()
        guard seriesViaVod, !seriesCatIds.isEmpty else { return all }
        return all.filter { !seriesCatIds.contains($0.id) }
    }

    /// Page 1 tells us how many pages exist; the rest are fetched in parallel, 6 at a time.
    private func orderedList(type: String, extra: [(String, String)], maxPages: Int, sort: String = "added") async throws -> [[String: Any]] {
        try await ensure()
        func page(_ n: Int) async throws -> [String: Any]? {
            try await call([("type", type), ("action", "get_ordered_list"), ("sortby", sort), ("p", String(n))] + extra) as? [String: Any]
        }
        let first = try await page(1)
        var out = first?.arr("data") ?? []
        let total = first?.int("total_items") ?? 0
        let per = max(first?.int("max_page_items") ?? 14, 1)
        let pages = min(maxPages, (total + per - 1) / per)
        guard !out.isEmpty, pages > 1 else { return out }
        var results: [Int: [[String: Any]]] = [:]
        var next = 2
        while next <= pages {
            let batch = Array(next...min(next + 5, pages))
            try await withThrowingTaskGroup(of: (Int, [[String: Any]]).self) { group in
                for n in batch { group.addTask { (n, (try? await page(n))?.arr("data") ?? []) } }
                for try await (n, data) in group { results[n] = data }
            }
            next += batch.count
        }
        for n in 2...pages { out += results[n] ?? [] }
        return out
    }

    private static let vodParams: [(String, String)] = [("movie_id", "0"), ("season_id", "0"), ("episode_id", "0"),
                                                         ("row", "0"), ("fav", "0"), ("hd", "0"), ("not_ended", "0")]

    private func mapVod(_ data: [[String: Any]], category: String?) -> [VodItem] {
        data.compactMap { d in
            guard let id = d.str("id"), let cmd = d.str("cmd") else { return nil }
            if d.bool("is_series") { return nil }
            return VodItem(id: id, name: d.str("name") ?? "Movie", poster: abs(d.str("screenshot_uri")),
                           categoryId: d.str("category_id") ?? category, rating: d.dbl("rating_imdb") ?? d.dbl("rating_kinopoisk"),
                           year: d.str("year"), plot: d.str("description"),
                           added: d.str("added").flatMap { Self.dateFormatter.date(from: $0) },
                           containerExtension: nil, source: cmd)
        }
    }

    func vodItems(category: String?) async throws -> [VodItem] {
        let key = category ?? "*"
        if let c = vodPages[key] { return c }
        let data = try await orderedList(type: "vod", extra: [("category", key)] + Self.vodParams, maxPages: category == nil ? 4 : 30)
        var items = mapVod(data, category: category)
        if category == nil && !seriesCatIds.isEmpty {
            items = items.filter { !seriesCatIds.contains($0.categoryId ?? "") }
        }
        if category == nil && items.isEmpty {
            // Portal doesn't support "all": combine the first page of the first few categories instead.
            let cats = Array(((try? await vodCategories()) ?? []).prefix(4))
            for c in cats { items += (try? await vodItems(category: c.id).prefix(20)).map(Array.init) ?? [] }
        }
        vodPages[key] = items
        return items
    }

    func searchVod(_ q: String) async throws -> [VodItem] {
        let data = try await orderedList(type: "vod", extra: [("category", "*"), ("search", q)] + Self.vodParams, maxPages: 3)
        let items = searchVodFiltered(mapVod(data, category: nil))
        if !items.isEmpty { return items }
        return (vodPages["*"] ?? []).filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    func vodDetail(_ item: VodItem) async throws -> VodDetail {
        VodDetail(item: item, plot: item.plot)
    }

    func resolve(vod: VodItem) async throws -> URL { try await createLink(type: "vod", cmd: vod.source) }

    // MARK: Series
    private var seriesViaVod = false
    private var seriesCatsLoaded: [MediaCategory]?
    /// Episodes grouped from plain VOD items named like "Show S01E02": series id -> episodes
    private var groupedEpisodes: [String: [Episode]] = [:]

    func seriesCategories() async throws -> [MediaCategory] {
        if let c = seriesCatsLoaded { return c }
        let cats = (try? await genres("series", action: "get_categories")) ?? []
        if !cats.isEmpty { seriesCatsLoaded = cats; return cats }
        // No series section: this portal keeps series inside VOD. Use the VOD categories whose names
        // look like series; if none do, offer all of them and keep only items marked as series.
        seriesViaVod = true
        let vod = (try? await allVodCategories()) ?? []
        let named = vod.filter { Self.looksLikeSeries($0.name) }
        seriesCatIds = Set(named.map(\.id))
        let result = named.isEmpty ? vod : named
        seriesCatsLoaded = result
        return result
    }

    private static let seRegex = try? NSRegularExpression(
        pattern: "^(.*?)[\\s._-]*(?:[Ss](\\d{1,2})\\s*[Ee](\\d{1,3})|(\\d{1,2})x(\\d{1,3})|[Ss]eason\\s*(\\d{1,2}).*?[Ee]p(?:isode)?\\s*(\\d{1,3}))")

    /// Splits "Show S01E02" into (show, season, episode).
    static func episodeInfo(_ name: String) -> (String, Int, Int)? {
        let ns = name as NSString
        guard let m = seRegex?.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)) else { return nil }
        func g(_ i: Int) -> String? { m.range(at: i).location == NSNotFound ? nil : ns.substring(with: m.range(at: i)) }
        let show = (g(1) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " -_.|:"))
        let season = Int(g(2) ?? g(4) ?? g(6) ?? "1") ?? 1
        let ep = Int(g(3) ?? g(5) ?? g(7) ?? "1") ?? 1
        return (show.isEmpty ? name : show, season, ep)
    }

    private func mapSeries(_ data: [[String: Any]], category: String?, fromVod: Bool) -> [SeriesItem] {
        var out: [SeriesItem] = []
        var groups: [String: Int] = [:]
        let inSeriesCat = category.map { seriesCatIds.contains($0) } ?? false
        for d in data {
            guard let id = d.str("id") else { continue }
            let poster = abs(d.str("screenshot_uri"))
            let added = d.str("added").flatMap { Self.dateFormatter.date(from: $0) }
            if !fromVod {
                out.append(SeriesItem(id: id, name: d.str("name") ?? "Series", poster: poster,
                                      categoryId: d.str("category_id") ?? category, rating: d.dbl("rating_imdb"),
                                      year: d.str("year"), plot: d.str("description"), added: added))
                continue
            }
            guard let cmd = d.str("cmd") else { continue }
            let name = d.str("name") ?? "Series"
            if d.bool("is_series") {
                let nums: [Int] = (d["series"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue ?? Int("\($0)") } ?? []
                vodSeries[id] = (cmd, nums)
                out.append(SeriesItem(id: "vod:" + id, name: name, poster: poster, categoryId: d.str("category_id") ?? category,
                                      rating: d.dbl("rating_imdb"), year: d.str("year"), plot: d.str("description"), added: added))
            } else if inSeriesCat {
                // A plain VOD item inside a series category: group episodes of the same show together.
                let (show, season, ep) = Self.episodeInfo(name) ?? (name, 1, 1)
                let key = "grp:\(category ?? "")|\(show.lowercased())"
                let episode = Episode(id: id, title: name, season: season, number: ep, plot: d.str("description"),
                                      still: poster, durationSecs: nil, source: "\(cmd)|")
                if groupedEpisodes[key] == nil || groups[key] == nil {
                    groupedEpisodes[key] = []
                    groups[key] = out.count
                    out.append(SeriesItem(id: key, name: show, poster: poster, categoryId: category,
                                          rating: d.dbl("rating_imdb"), year: d.str("year"), plot: d.str("description"), added: added))
                }
                groupedEpisodes[key]?.append(episode)
            }
        }
        return out
    }

    func series(category: String?) async throws -> [SeriesItem] {
        let key = category ?? "*"
        if let c = seriesPages[key] { return c }
        _ = try? await seriesCategories()
        var items: [SeriesItem] = []
        if !seriesViaVod {
            let data = (try? await orderedList(type: "series", extra: [("category", key)] + Self.vodParams, maxPages: category == nil ? 4 : 30)) ?? []
            items = mapSeries(data, category: category, fromVod: false)
        } else if category == nil && !seriesCatIds.isEmpty {
            // "All series": the first few series categories together.
            for c in (seriesCatsLoaded ?? []).prefix(4) { items += ((try? await series(category: c.id)) ?? []).prefix(30) }
        } else {
            let data = try await orderedList(type: "vod", extra: [("category", key)] + Self.vodParams, maxPages: category == nil ? 4 : 30)
            items = mapSeries(data, category: category, fromVod: true)
        }
        seriesPages[key] = items
        return items
    }

    func searchSeries(_ q: String) async throws -> [SeriesItem] {
        _ = try? await seriesCategories()
        var items: [SeriesItem] = []
        if !seriesViaVod {
            let data = (try? await orderedList(type: "series", extra: [("category", "*"), ("search", q)] + Self.vodParams, maxPages: 3)) ?? []
            items = mapSeries(data, category: nil, fromVod: false)
        }
        if items.isEmpty {
            let v = (try? await orderedList(type: "vod", extra: [("category", "*"), ("search", q)] + Self.vodParams, maxPages: 3)) ?? []
            items = mapSeries(v, category: nil, fromVod: true)
            // Plain items from series categories, grouped by show.
            let fromCats = v.filter { seriesCatIds.contains($0.str("category_id") ?? "") }
            var byCat: [String: [[String: Any]]] = [:]
            for d in fromCats { byCat[d.str("category_id") ?? "", default: []].append(d) }
            for (c, list) in byCat { items += mapSeries(list.filter { !$0.bool("is_series") }, category: c, fromVod: true) }
        }
        return items
    }

    func searchVodFiltered(_ items: [VodItem]) -> [VodItem] {
        seriesCatIds.isEmpty ? items : items.filter { !seriesCatIds.contains($0.categoryId ?? "") }
    }

    func seriesDetail(_ s: SeriesItem) async throws -> SeriesDetail {
        var seasons: [Int: [Episode]] = [:]
        if s.id.hasPrefix("grp:") {
            for e in groupedEpisodes[s.id] ?? [] { seasons[e.season, default: []].append(e) }
            for k in seasons.keys { seasons[k]?.sort { $0.number < $1.number } }
            return SeriesDetail(series: s, seasons: seasons)
        }
        if s.id.hasPrefix("vod:") {
            let id = String(s.id.dropFirst(4))
            if let (cmd, nums) = vodSeries[id] {
                if nums.isEmpty {
                    seasons[1] = [Episode(id: id, title: s.name, season: 1, number: 1, plot: s.plot, still: s.poster,
                                          durationSecs: nil, source: "\(cmd)|")]
                } else {
                    seasons[1] = nums.map { n in
                        Episode(id: "\(id)-\(n)", title: "Episode \(n)", season: 1, number: n,
                                plot: nil, still: s.poster, durationSecs: nil, source: "\(cmd)|\(n)")
                    }
                }
            }
            return SeriesDetail(series: s, seasons: seasons)
        }
        let data = try await orderedList(type: "series", extra: [("movie_id", s.id), ("season_id", "0"), ("episode_id", "0")], maxPages: 10)
        for (idx, d) in data.enumerated() {
            let seasonNum = d.int("season_number") ?? Self.firstNumber(in: d.str("name")) ?? (idx + 1)
            let nums: [Int] = (d["series"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue ?? Int("\($0)") } ?? []
            if let cmd = d.str("cmd"), !nums.isEmpty {
                for n in nums {
                    seasons[seasonNum, default: []].append(
                        Episode(id: "\(d.str("id") ?? "\(seasonNum)")-\(n)", title: "Episode \(n)", season: seasonNum, number: n,
                                plot: nil, still: nil, durationSecs: nil, source: "\(cmd)|\(n)"))
                }
            } else if let seasonId = d.str("id") {
                // Newer portals: ask for the season's own episode list.
                let eps = (try? await orderedList(type: "series", extra: [("movie_id", s.id), ("season_id", seasonId), ("episode_id", "0")], maxPages: 10)) ?? []
                for (j, e) in eps.enumerated() {
                    guard let cmd = e.str("cmd") else { continue }
                    let n = e.int("series_number") ?? Self.firstNumber(in: e.str("name")) ?? (j + 1)
                    seasons[seasonNum, default: []].append(
                        Episode(id: e.str("id") ?? "\(seasonId)-\(n)", title: e.str("name") ?? "Episode \(n)", season: seasonNum,
                                number: n, plot: e.str("description"), still: abs(e.str("screenshot_uri")), durationSecs: nil,
                                source: "\(cmd)|"))
                }
            }
        }
        for k in seasons.keys { seasons[k]?.sort { $0.number < $1.number } }
        return SeriesDetail(series: s, seasons: seasons)
    }

    static func firstNumber(in s: String?) -> Int? {
        guard let s else { return nil }
        let digits = s.split(whereSeparator: { !$0.isNumber }).first
        return digits.flatMap { Int($0) }
    }

    func resolve(episode: Episode, of series: SeriesItem) async throws -> URL {
        let parts = episode.source.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        let cmd = String(parts.first ?? "")
        let num = parts.count > 1 ? String(parts[1]) : ""
        return try await createLink(type: "vod", cmd: cmd, series: num)
    }
}
