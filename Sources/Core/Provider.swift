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
