import Foundation

struct AccountInfo: Hashable {
    var status: String?
    var expires: Date?
    var maxConnections: Int?
    var activeConnections: Int?
    var note: String?
}

/// One interface for Xtream, Stalker and M3U.
protocol IPTVProvider: AnyObject {
    var profile: Profile { get }

    func login() async throws -> AccountInfo

    func liveCategories() async throws -> [MediaCategory]
    func liveChannels(category: String?) async throws -> [LiveChannel]

    func vodCategories() async throws -> [MediaCategory]
    func vodItems(category: String?) async throws -> [VodItem]
    func vodDetail(_ item: VodItem) async throws -> VodDetail

    func seriesCategories() async throws -> [MediaCategory]
    func series(category: String?) async throws -> [SeriesItem]
    func seriesDetail(_ s: SeriesItem) async throws -> SeriesDetail

    func shortEPG(_ channel: LiveChannel) async throws -> [EPGEntry]
    func searchVod(_ q: String) async throws -> [VodItem]
    func searchSeries(_ q: String) async throws -> [SeriesItem]

    /// Turns a stored source (URL or Stalker cmd) into a playable URL.
    func resolve(live: LiveChannel) async throws -> URL
    func resolve(vod: VodItem) async throws -> URL
    func resolve(episode: Episode, of series: SeriesItem) async throws -> URL

    func searchTitles(_ q: String, movies: Bool, series: Bool) async throws -> ([VodItem], [SeriesItem])
    func vodItems(category: String?, onFirst: @escaping ([VodItem]) async -> Void) async throws -> [VodItem]
    func retryLink(vod: VodItem, attempt: Int) async throws -> URL?
    func retryLink(episode: Episode, of series: SeriesItem, attempt: Int) async throws -> URL?
}

extension IPTVProvider {
    func shortEPG(_ channel: LiveChannel) async throws -> [EPGEntry] { [] }

    func searchVod(_ q: String) async throws -> [VodItem] {
        try await vodItems(category: nil).filter { $0.name.localizedCaseInsensitiveContains(q) }
    }
    func searchSeries(_ q: String) async throws -> [SeriesItem] {
        try await series(category: nil).filter { $0.name.localizedCaseInsensitiveContains(q) }
    }
    func vodDetail(_ item: VodItem) async throws -> VodDetail { VodDetail(item: item, plot: item.plot) }

    /// Movies and series together, for the Search tab.
    func searchTitles(_ q: String, movies: Bool, series: Bool) async throws -> ([VodItem], [SeriesItem]) {
        async let m: [VodItem] = movies ? ((try? await searchVod(q)) ?? []) : []
        async let s: [SeriesItem] = series ? ((try? await searchSeries(q)) ?? []) : []
        return await (m, s)
    }

    /// Calls `onFirst` with page 1 as soon as it arrives, then returns the full list.
    func vodItems(category: String?, onFirst: @escaping ([VodItem]) async -> Void) async throws -> [VodItem] {
        try await vodItems(category: category)
    }

    /// A fresh link after playback failed (attempt 1, 2, 3…). nil when there is nothing left to try.
    func retryLink(vod: VodItem, attempt: Int) async throws -> URL? { nil }
    func retryLink(episode: Episode, of series: SeriesItem, attempt: Int) async throws -> URL? { nil }

    func directURL(_ s: String) throws -> URL {
        guard let u = URL(string: s) ?? s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:)) else {
            throw ProviderError.badURL
        }
        return u
    }
}

enum ProviderFactory {
    static func make(_ p: Profile, secret: String) -> IPTVProvider {
        switch p.kind {
        case .xtream: return XtreamProvider(profile: p, password: secret)
        case .stalker: return StalkerProvider(profile: p)
        case .m3u: return M3UProvider(profile: p)
        }
    }
}
