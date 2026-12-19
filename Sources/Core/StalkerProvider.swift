import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Stalker / Ministra middleware (MAG emulation). The identity (MAC, serial, device ids)
/// comes from the profile — either one the provider issued or a generated one.
///
/// This portal type has Live TV and one VOD section. Items with `is_series == 1` in VOD are
/// show folders (seasons -> episodes -> files). `type=series` is never called.
final class StalkerProvider: IPTVProvider {
    let profile: Profile
    private let base: String          // e.g. http://host:port

    private struct Auth {
        var endpoint: String?
        var token = ""
        var authed = false
        var generation = 0
        var loginTask: Task<AccountInfo, Error>?
    }
    private let auth = Locked(Auth())

    private let liveCache = Locked<[LiveChannel]?>(nil)
    private let livePages = Locked([String: [LiveChannel]]())
    private let vodPages = Locked([String: [VodItem]]())
    private let vodCats = Locked<[MediaCategory]?>(nil)
    /// Old portals: a show folder with `cmd` and a `series` array of episode numbers.
    private let legacySeries = Locked([String: (String, [Int])]())
    private let seriesDetails = Locked([String: SeriesDetail]())
    /// Playable files of a title, best quality first: title key -> file ids
    private let titleFiles = Locked([String: [String]]())
    /// Last link per file, reused if asked again within 1.5 s (a new link cuts off the old one).
    private let recentLinks = Locked([String: (URL, Date)]())
    private let linkTasks = Locked([String: Task<URL, Error>]())
    private let searches = Locked([String: ([VodItem], [SeriesItem])]())

    private var endpointKey: String { "stalker-endpoint-\(profile.id.uuidString)" }

    static let userAgent = "Mozilla/5.0 (QtEmbedded; U; Linux; C) AppleWebKit/533.3 (KHTML, like Gecko) MAG200 stbapp ver: 2 rev: 1812 Safari/533.3"

    init(profile: Profile) {
        self.profile = profile
        var s = profile.url.normalizedServer
        for suffix in ["/stalker_portal/c", "/stalker_portal/server/load.php", "/stalker_portal", "/c", "/portal.php", "/server/load.php"] {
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
        let token = auth.with { $0.token }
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

    // MARK: Session

    /// One request, no re-login.
    private func rawCall(_ params: [(String, String)]) async throws -> Any? {
        guard let ep = auth.with({ $0.endpoint }) else { throw ProviderError.message("Not connected to the portal yet.") }
        let any = try await HTTP.json(try url(ep, params), headers: headers)
        if let s = any as? String, Self.isAuthText(s) { throw ProviderError.auth("Authorization failed") }
        let js = (any as? [String: Any])?["js"]
        if let s = js as? String, Self.isAuthText(s) { throw ProviderError.auth("Authorization failed") }
        return js
    }

    static func isAuthText(_ s: String) -> Bool {
        let l = s.lowercased()
        return l.contains("authorization failed") || l.contains("not_valid_token") || l.contains("not valid token")
    }

    static func isAuthFailure(_ e: Error) -> Bool {
        switch e as? ProviderError {
        case .http(let c): return c == 401 || c == 403
        case .parse(let m): return isAuthText(m)
        case .auth(let m): return isAuthText(m)
        default: return false
        }
    }

    /// Every content call: if the portal says the session is gone, sign in again once and retry once.
    private func call(_ params: [(String, String)]) async throws -> Any? {
        try await ensure()
        let gen = auth.with { $0.generation }
        do {
            return try await rawCall(params)
        } catch where Self.isAuthFailure(error) {
            try await reauth(seen: gen)
            return try await rawCall(params)
        }
    }

    /// Only one re-login, however many calls failed at once: a new session cuts off the others.
    private func reauth(seen gen: Int) async throws {
        let stale = auth.with { $0.generation == gen }
        if stale { _ = try await login() }
    }

    private func handshake(_ ep: String) async throws -> String? {
        let u = try url(ep, [("type", "stb"), ("action", "handshake"), ("token", ""), ("prehash", "0")])
        var h = headers
        h["Authorization"] = nil
        let any = try await HTTP.json(u, headers: h)
        return (any as? [String: Any])?.dict("js")?.str("token")
    }

    private func findEndpoint() async throws {
        if let ep = auth.with({ $0.endpoint }), let t = try? await handshake(ep) {
            auth.with { $0.token = t }
            return
        }
        var candidates = ["/stalker_portal/server/load.php", "/portal.php", "/server/load.php", "/c/portal.php"]
        if let forced = profile.portalPath, !forced.isEmpty {
            candidates = [forced.hasPrefix("/") ? forced : "/" + forced]
        }
        if let saved = UserDefaults.standard.string(forKey: endpointKey), let i = candidates.firstIndex(of: saved) {
            candidates.remove(at: i)
            candidates.insert(saved, at: 0)
        }
        var lastError: Error = ProviderError.message("No Stalker portal found at this address.")
        for c in candidates {
            do {
                if let t = try await handshake(base + c) {
                    auth.with { $0.endpoint = base + c; $0.token = t }
                    UserDefaults.standard.set(c, forKey: endpointKey)
                    return
                }
            } catch { lastError = error }
        }
        throw lastError
    }

    /// Several screens may ask at once; they all share one login.
    func login() async throws -> AccountInfo {
        let task: Task<AccountInfo, Error> = auth.with { a in
            if let t = a.loginTask { return t }
            let t = Task { try await self.performLogin() }
            a.loginTask = t
            return t
        }
        defer { auth.with { if $0.loginTask == task { $0.loginTask = nil } } }
        return try await task.value
    }

    private func performLogin() async throws -> AccountInfo {
        guard !mac.isEmpty else { throw ProviderError.auth("This portal needs a MAC address.") }
        auth.with { $0.authed = false; $0.token = "" }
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
            let js = try await rawCall(params) as? [String: Any]
            if let t2 = js?.str("token"), !t2.isEmpty { auth.with { $0.token = t2 } }
            let status = js?.int("status") ?? 0
            lastStatus = status
            if status == 2 {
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

        async let accountJS = try? rawCall([("type", "account_info"), ("action", "get_main_info")])
        _ = try await rawCall([("type", "itv"), ("action", "get_genres")])
        auth.with { $0.authed = true; $0.generation += 1 }
        if let host = URL(string: base)?.host { ImageHeaders.set(host: host, headers) }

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

    private func ensure() async throws { if !auth.with({ $0.authed }) { _ = try await login() } }

    private func abs(_ s: String?) -> URL? {
        guard let s, !s.isEmpty else { return nil }
        if s.hasPrefix("http") { return URL(string: s) }
        let origin = URL(string: base).map { "\($0.scheme ?? "http")://\($0.host ?? "")\($0.port.map { ":\($0)" } ?? "")" } ?? base
        return URL(string: origin + (s.hasPrefix("/") ? "" : "/") + s)
    }

    private func genres(_ type: String, action: String) async throws -> [MediaCategory] {
        let js = try await call([("type", type), ("action", action)])
        let arr = js as? [[String: Any]] ?? []
        return arr.compactMap { d in
            guard let id = d.str("id"), let t = d.str("title") ?? d.str("name") else { return nil }
            if id == "*" { return nil }
            return MediaCategory(id: id, name: t)
        }
    }

    /// Page 1 first (sortby, then without it if empty), the rest in parallel, 8 at a time.
    private func orderedList(_ extra: [(String, String)], maxPages: Int, sort: String? = "added",
                             onFirst: (([[String: Any]]) async -> Void)? = nil) async throws -> [[String: Any]] {
        func page(_ n: Int, _ sort: String?) async throws -> [String: Any]? {
            var p: [(String, String)] = [("action", "get_ordered_list")] + extra + [("p", String(n))]
            if let sort { p.append(("sortby", sort)) }
            return try await call(p) as? [String: Any]
        }
        var useSort = sort
        var first = try await page(1, useSort)
        if (first?.arr("data") ?? []).isEmpty, useSort != nil {
            useSort = nil
            first = try await page(1, nil)
        }
        var out = first?.arr("data") ?? []
        await onFirst?(out)
        let total = first?.int("total_items") ?? 0
        let per = max(first?.int("max_page_items") ?? 14, 1)
        let pages = min(maxPages, (total + per - 1) / per)
        guard !out.isEmpty, pages > 1 else { return out }
        var results: [Int: [[String: Any]]] = [:]
        var next = 2
        let s = useSort
        while next <= pages {
            let batch = Array(next...min(next + 7, pages))
            await withTaskGroup(of: (Int, [[String: Any]]).self) { group in
                for n in batch { group.addTask { (n, (try? await page(n, s))?.arr("data") ?? []) } }
                for await (n, data) in group { results[n] = data }
            }
            next += batch.count
        }
        for n in 2...pages { out += results[n] ?? [] }
        return out
    }

    // MARK: Live

    func liveCategories() async throws -> [MediaCategory] { try await genres("itv", action: "get_genres") }

    private func mapChannel(_ d: [String: Any], category: String?) -> LiveChannel? {
        guard let id = d.str("id"), let cmd = d.str("cmd") else { return nil }
        return LiveChannel(id: id, name: d.str("name") ?? "Channel", number: d.int("number"),
                           logo: abs(d.str("logo")), categoryId: d.str("tv_genre_id") ?? category,
                           epgId: d.str("xmltv_id"), source: cmd, hasArchive: d.bool("tv_archive"))
    }

    func liveChannels(category: String?) async throws -> [LiveChannel] {
        if let category, liveCache.with({ $0 }) == nil {
            if let c = livePages.with({ $0[category] }) { return c }
            let data = try await orderedList([("type", "itv"), ("genre", category), ("fav", "0"), ("hd", "0")],
                                             maxPages: 60, sort: "number")
            let list = data.compactMap { mapChannel($0, category: category) }
            livePages.with { $0[category] = list }
            return list
        }
        if liveCache.with({ $0 }) == nil {
            let js = try await call([("type", "itv"), ("action", "get_all_channels")]) as? [String: Any]
            let list = (js?.arr("data") ?? []).compactMap { mapChannel($0, category: nil) }
            liveCache.with { $0 = list }
        }
        let all = liveCache.with { $0 } ?? []
        guard let category else { return all }
        return all.filter { $0.categoryId == category }
    }

    func shortEPG(_ channel: LiveChannel) async throws -> [EPGEntry] {
        let js = try await call([("type", "itv"), ("action", "get_short_epg"), ("ch_id", channel.id), ("size", "6")])
        let arr = js as? [[String: Any]] ?? []
        return arr.compactMap { d in
            guard let s = d.dbl("start_timestamp"), let e = d.dbl("stop_timestamp") else { return nil }
            return EPGEntry(title: d.str("name") ?? "", description: d.str("descr"),
                            start: Date(timeIntervalSince1970: s), end: Date(timeIntervalSince1970: e))
        }
    }

    /// Strips "ffmpeg " and similar: everything before "http".
    static func cleanLink(_ s: String) -> String {
        var link = s.trimmingCharacters(in: .whitespaces)
        if let r = link.range(of: "http") { link = String(link[r.lowerBound...]) }
        else {
            for prefix in ["ffmpeg ", "ffrt ", "ffrt2 ", "ffrt3 ", "ffrt4 ", "auto "] where link.hasPrefix(prefix) {
                link = String(link.dropFirst(prefix.count))
            }
        }
        return link.trimmingCharacters(in: .whitespaces)
    }

    private func createLink(type: String, cmd: String, series: String? = nil) async throws -> URL {
        var p: [(String, String)] = [("type", type), ("action", "create_link"), ("cmd", cmd)]
        if let series, !series.isEmpty { p.append(("series", series)) }
        p += [("forced_storage", "undefined"), ("disable_ad", "0"), ("download", "0")]
        let js = try await call(p) as? [String: Any]
        if let err = js?.str("error"), !err.isEmpty {
            throw ProviderError.message(err == "nothing_to_play" ? "The portal has nothing to play for this title." : "Portal: \(err)")
        }
        let link = Self.cleanLink(js?.str("cmd") ?? cmd)
        if link.contains("stream=&") || link.hasSuffix("stream=") || !link.hasPrefix("http") {
            throw ProviderError.message("The portal didn't return a stream for this item.")
        }
        return try directURL(link)
    }

    func resolve(live: LiveChannel) async throws -> URL { try await createLink(type: "itv", cmd: live.source) }

    // MARK: VOD (one list: movies and show folders)

    func vodCategories() async throws -> [MediaCategory] {
        if let c = vodCats.with({ $0 }) { return c }
        let c = try await genres("vod", action: "get_categories")
        vodCats.with { $0 = c }
        return c
    }

    private func mapVod(_ data: [[String: Any]], category: String?) -> [VodItem] {
        var seen = Set<String>()
        return data.compactMap { d in
            guard let id = d.str("id"), seen.insert(id).inserted else { return nil }
            let series = d.bool("is_series")
            let cmd = d.str("cmd") ?? ""
            if series {
                let nums: [Int] = (d["series"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue ?? Int("\($0)") } ?? []
                if !cmd.isEmpty { legacySeries.with { $0[id] = (cmd, nums) } }
            } else if cmd.isEmpty { return nil }
            return VodItem(id: id, name: d.str("name") ?? (series ? "Series" : "Movie"), poster: abs(d.str("screenshot_uri")),
                           categoryId: d.str("category_id") ?? category, rating: d.dbl("rating_imdb") ?? d.dbl("rating_kinopoisk"),
                           year: d.str("year"), plot: d.str("description"),
                           added: d.str("added").flatMap { Self.dateFormatter.date(from: $0) },
                           containerExtension: nil, source: cmd, isSeries: series, genre: d.str("genres_str"))
        }
    }

    private static let listParams: [(String, String)] = [("type", "vod")]

    func vodItems(category: String?) async throws -> [VodItem] {
        try await vodItems(category: category, onFirst: { _ in })
    }

    func vodItems(category: String?, onFirst: @escaping ([VodItem]) async -> Void) async throws -> [VodItem] {
        let key = category ?? "*"
        if let c = vodPages.with({ $0[key] }) { return c }
        let data = try await orderedList(Self.listParams + [("category", key)], maxPages: category == nil ? 6 : 200) { first in
            await onFirst(self.mapVod(first, category: category))
        }
        var items = mapVod(data, category: category)
        if category == nil && items.isEmpty {
            // Portal doesn't support "all": combine the first page of the first few categories instead.
            for c in ((try? await vodCategories()) ?? []).prefix(4) {
                items += ((try? await vodItems(category: c.id)) ?? []).prefix(20)
            }
        }
        vodPages.with { $0[key] = items }
        return items
    }

    func vodDetail(_ item: VodItem) async throws -> VodDetail {
        VodDetail(item: item, plot: item.plot, genre: item.genre)
    }

    // MARK: Series (show folders inside VOD; type=series is never used)

    func seriesCategories() async throws -> [MediaCategory] { [] }

    func series(category: String?) async throws -> [SeriesItem] {
        try await vodItems(category: category).filter { $0.isSeries == true }.map(\.asSeries)
    }

    func seriesDetail(_ s: SeriesItem) async throws -> SeriesDetail {
        guard s.id.hasPrefix("vod:") else { return SeriesDetail(series: s, seasons: [:]) }
        if let hit = seriesDetails.with({ $0[s.id] }) { return hit }
        let folder = String(s.id.dropFirst(4))
        async let names = TVMaze.episodeNames(for: s.name)

        let level1 = try await orderedList(Self.listParams + [("movie_id", folder)], maxPages: 20)
        var seasons: [Int: [Episode]] = [:]
        let seasonRows = level1.filter { $0.bool("is_season") || ($0["season_number"] != nil && !$0.bool("is_episode") && !$0.bool("is_file")) }

        if !seasonRows.isEmpty {
            // Every season at once; each season's pages in parallel too.
            let fetched = await withTaskGroup(of: (Int, [Episode]).self) { group -> [(Int, [Episode])] in
                for (i, row) in seasonRows.enumerated() {
                    guard let sid = row.str("id") else { continue }
                    let sn = row.int("season_number") ?? Self.firstNumber(in: row.str("name")) ?? (i + 1)
                    group.addTask {
                        let rows = (try? await self.orderedList(Self.listParams + [("movie_id", folder), ("season_id", sid)], maxPages: 40)) ?? []
                        let eps = rows.enumerated().compactMap { (j, e) -> Episode? in
                            guard let eid = e.str("id"), !e.bool("is_season"), !e.bool("is_file") else { return nil }
                            let n = e.int("series_number") ?? Self.firstNumber(in: e.str("name")) ?? (j + 1)
                            return Episode(id: "\(folder)-\(sid)-\(eid)", title: e.str("name") ?? "Episode \(n)", season: sn, number: n,
                                           plot: e.str("description"), still: self.abs(e.str("screenshot_uri")), durationSecs: nil,
                                           source: "file|\(folder)|\(sid)|\(eid)|\(e.str("cmd") ?? "")")
                        }
                        return (sn, eps)
                    }
                }
                var all: [(Int, [Episode])] = []
                for await r in group { all.append(r) }
                return all
            }
            for (sn, eps) in fetched where !eps.isEmpty { seasons[sn, default: []] += eps }
        } else if let (cmd, nums) = legacySeries.with({ $0[folder] }) {
            // Older portals: the folder's own cmd with a list of episode numbers.
            let list = nums.isEmpty ? [1] : nums
            seasons[1] = list.map { n in
                Episode(id: "\(folder)-\(n)", title: "Episode \(n)", season: 1, number: n, plot: nil, still: s.poster,
                        durationSecs: nil, source: "\(cmd)|\(nums.isEmpty ? "" : String(n))")
            }
        }

        let real = await names
        for k in seasons.keys {
            seasons[k]?.sort { $0.number < $1.number }
            if !real.isEmpty, let eps = seasons[k] {
                seasons[k] = eps.map { e in
                    var e = e
                    if TVMaze.isGeneric(e.title), let t = real[TVMaze.key(e.season, e.number)] { e.title = t }
                    return e
                }
            }
        }
        let detail = SeriesDetail(series: s, seasons: seasons)
        if !seasons.isEmpty { seriesDetails.with { $0[s.id] = detail } }
        return detail
    }

    static func firstNumber(in s: String?) -> Int? {
        guard let s else { return nil }
        let digits = s.split(whereSeparator: { !$0.isNumber }).first
        return digits.flatMap { Int($0) }
    }

    // MARK: Playing: list the title's files, then create_link for /media/file_<id>.mpg

    static func qualityRank(_ q: String?) -> Int {
        guard let q = q?.lowercased(), !q.isEmpty else { return 0 }
        if q.contains("4k") || q.contains("uhd") || q.contains("2160") { return 2160 }
        if q.contains("fhd") || q.contains("1080") { return 1080 }
        if let n = firstNumber(in: q), n >= 100 { return n }
        if q.contains("hd") || q.contains("720") { return 720 }
        if q.contains("sd") { return 480 }
        return firstNumber(in: q) ?? 0
    }

    /// File ids of a title, highest quality first.
    private func files(key: String, params: [(String, String)]) async -> [String] {
        if let f = titleFiles.with({ $0[key] }) { return f }
        let rows = (try? await orderedList(Self.listParams + params, maxPages: 3)) ?? []
        let list = rows.filter { $0.bool("is_file") }
            .sorted { Self.qualityRank($0.str("quality")) > Self.qualityRank($1.str("quality")) }
            .compactMap { $0.str("id") }
        titleFiles.with { $0[key] = list }
        return list
    }

    /// Never two links for the same file in quick succession: a second ask within 1.5 s gets the first link.
    private func fileLink(_ fileId: String, fresh: Bool) async throws -> URL {
        if !fresh, let (u, t) = recentLinks.with({ $0[fileId] }), Date().timeIntervalSince(t) < 1.5 { return u }
        if let running = linkTasks.with({ $0[fileId] }) { return try await running.value }
        let task = Task { try await self.createLink(type: "vod", cmd: "/media/file_\(fileId).mpg") }
        linkTasks.with { $0[fileId] = task }
        defer { linkTasks.with { $0[fileId] = nil } }
        let u = try await task.value
        recentLinks.with { $0[fileId] = (u, Date()) }
        return u
    }

    private func titleParams(vod: VodItem) -> (String, [(String, String)]) {
        ("m-\(vod.id)", [("movie_id", vod.id)])
    }

    private func titleParams(episode: Episode) -> (String, [(String, String)])? {
        let p = episode.source.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard p.count >= 4, p[0] == "file" else { return nil }
        return ("e-\(p[1])-\(p[2])-\(p[3])", [("movie_id", p[1]), ("season_id", p[2]), ("episode_id", p[3])])
    }

    /// Best file first; the item's own cmd only for older titles with no file link.
    private func play(key: String, params: [(String, String)], ownCmd: String?, series: String? = nil) async throws -> URL {
        let ids = await files(key: key, params: params)
        var lastError: Error?
        for id in ids {
            do { return try await fileLink(id, fresh: false) } catch { lastError = error }
        }
        if let cmd = ownCmd, !cmd.isEmpty {
            do { return try await createLink(type: "vod", cmd: cmd, series: series) } catch { lastError = error }
        }
        throw lastError ?? ProviderError.message("The portal has no playable file for this title.")
    }

    func resolve(vod: VodItem) async throws -> URL {
        if vod.isSeries == true { throw ProviderError.message("This is a series. Open it to pick an episode.") }
        let (key, params) = titleParams(vod: vod)
        return try await play(key: key, params: params, ownCmd: vod.source)
    }

    func resolve(episode: Episode, of series: SeriesItem) async throws -> URL {
        if let (key, params) = titleParams(episode: episode) {
            let own = episode.source.split(separator: "|", omittingEmptySubsequences: false).dropFirst(4).joined(separator: "|")
            return try await play(key: key, params: params, ownCmd: own.isEmpty ? nil : own)
        }
        // Older portals: folder cmd + episode number.
        let parts = episode.source.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        return try await createLink(type: "vod", cmd: String(parts.first ?? ""), series: parts.count > 1 ? String(parts[1]) : "")
    }

    /// After a 403/404 in playback: up to 3 fresh links for the same file, then the next file if the title has one.
    private func retry(key: String, params: [(String, String)], attempt: Int, legacy: (() async throws -> URL)?) async throws -> URL? {
        let ids = await files(key: key, params: params)
        if ids.isEmpty {
            guard attempt <= 3, let legacy else { return nil }
            return try await legacy()
        }
        let idx = (attempt - 1) / 3
        guard idx < ids.count else { return nil }
        if idx > 0 && ids.count < 2 { return nil }
        return try await fileLink(ids[idx], fresh: true)
    }

    func retryLink(vod: VodItem, attempt: Int) async throws -> URL? {
        let (key, params) = titleParams(vod: vod)
        return try await retry(key: key, params: params, attempt: attempt) { [vod] in
            try await self.createLink(type: "vod", cmd: vod.source)
        }
    }

    func retryLink(episode: Episode, of series: SeriesItem, attempt: Int) async throws -> URL? {
        if let (key, params) = titleParams(episode: episode) {
            return try await retry(key: key, params: params, attempt: attempt, legacy: nil)
        }
        guard attempt <= 3 else { return nil }
        return try await resolve(episode: episode, of: series)
    }

    // MARK: Search: pages 1-3 at once, no category, every typed word must match

    func searchTitles(_ q: String, movies: Bool, series: Bool) async throws -> ([VodItem], [SeriesItem]) {
        let key = q.trimmingCharacters(in: .whitespaces).lowercased()
        if let hit = searches.with({ $0[key] }) { return hit }
        let pages = try await withThrowingTaskGroup(of: (Int, [[String: Any]]).self) { group -> [[String: Any]] in
            for n in 1...3 {
                group.addTask {
                    let js = try await self.call([("type", "vod"), ("action", "get_ordered_list"), ("search", key), ("p", String(n))]) as? [String: Any]
                    return (n, js?.arr("data") ?? [])
                }
            }
            var r: [Int: [[String: Any]]] = [:]
            for try await (n, d) in group { r[n] = d }
            return (1...3).flatMap { r[$0] ?? [] }
        }
        try Task.checkCancellation()
        let items = mapVod(pages, category: nil).filter { Self.matches($0.name, key) }
        let result = (items.filter { $0.isSeries != true }, items.filter { $0.isSeries == true }.map(\.asSeries))
        searches.with { $0[key] = result }
        return result
    }

    static func matches(_ name: String, _ query: String) -> Bool {
        let n = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return query.split(separator: " ").allSatisfy {
            n.contains(String($0).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil))
        }
    }

    func searchVod(_ q: String) async throws -> [VodItem] { try await searchTitles(q, movies: true, series: false).0 }
    func searchSeries(_ q: String) async throws -> [SeriesItem] { try await searchTitles(q, movies: false, series: true).1 }
}
