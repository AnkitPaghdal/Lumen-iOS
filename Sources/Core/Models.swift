import Foundation

enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case xtream, stalker, m3u
    var id: String { rawValue }
    var title: String {
        switch self {
        case .xtream: return "Xtream Codes"
        case .stalker: return "Stalker portal"
        case .m3u: return "M3U playlist"
        }
    }
}

/// A saved provider account. Secrets (password) live in the Keychain, not in this struct's JSON.
struct Profile: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var kind: ProviderKind
    /// Xtream: server URL. Stalker: portal URL. M3U: playlist URL.
    var url: String
    var username: String = ""
    /// Stalker identity
    var mac: String = ""
    var serial: String = ""
    var deviceId: String = ""
    var deviceId2: String = ""
    /// Optional XMLTV guide URL (M3U)
    var epgURL: String = ""
    var createdAt: Date = Date()

    static func randomMAC() -> String {
        // MAG prefix 00:1A:79 is what most Stalker portals expect.
        var parts = ["00", "1A", "79"]
        for _ in 0..<3 { parts.append(String(format: "%02X", Int.random(in: 0...255))) }
        return parts.joined(separator: ":")
    }
}

struct MediaCategory: Identifiable, Hashable, Codable {
    var id: String
    var name: String
}

enum MediaType: String, Codable { case live, movie, series }

struct LiveChannel: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var number: Int?
    var logo: URL?
    var categoryId: String?
    var epgId: String?
    /// Direct URL (Xtream/M3U) or Stalker `cmd` (resolved via create_link).
    var source: String
    var hasArchive: Bool = false
}

struct VodItem: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var poster: URL?
    var categoryId: String?
    var rating: Double?
    var year: String?
    var plot: String?
    var added: Date?
    var containerExtension: String?
    /// Direct URL or Stalker cmd
    var source: String
}

struct SeriesItem: Identifiable, Hashable, Codable {
    var id: String
    var name: String
    var poster: URL?
    var categoryId: String?
    var rating: Double?
    var year: String?
    var plot: String?
    var added: Date?
}

struct Episode: Identifiable, Hashable, Codable {
    var id: String
    var title: String
    var season: Int
    var number: Int
    var plot: String?
    var still: URL?
    var durationSecs: Int?
    var source: String
}

struct SeriesDetail: Hashable {
    var series: SeriesItem
    var seasons: [Int: [Episode]]
    var sortedSeasons: [Int] { seasons.keys.sorted() }
}

struct VodDetail: Hashable {
    var item: VodItem
    var plot: String?
    var cast: String?
    var director: String?
    var genre: String?
    var durationText: String?
    var backdrop: URL?
}

struct EPGEntry: Identifiable, Hashable {
    var id: String { "\(start.timeIntervalSince1970)-\(title)" }
    var title: String
    var description: String?
    var start: Date
    var end: Date
    var isNow: Bool { let n = Date(); return start <= n && n < end }
}

/// Something the player can open.
struct Playable: Identifiable, Hashable {
    var id: String
    var title: String
    var subtitle: String?
    var url: URL
    /// Tried automatically if `url` fails (e.g. MPEG-TS when HLS is refused).
    var fallbackURL: URL? = nil
    var type: MediaType
    var artwork: URL?
    /// Key for resume position storage
    var progressKey: String
}

enum ProviderError: LocalizedError {
    case badURL
    case http(Int)
    case auth(String)
    case parse(String)
    case unsupported(String)
    case message(String)

    var errorDescription: String? {
        switch self {
        case .badURL: return "The server address isn't valid. Check it includes http:// or https://."
        case .http(let c): return "The server answered with HTTP \(c)."
        case .auth(let m): return m
        case .parse(let m): return "Couldn't read the server's reply (\(m))."
        case .unsupported(let m): return m
        case .message(let m): return m
        }
    }
}
