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
    /// Advanced Stalker identity. Optional so profiles saved by older builds still load.
    var stbModel: String? = nil        // stb_type, e.g. MAG250, MAG254, MAG322
    var signature: String? = nil       // overrides the computed signature
    var userAgent: String? = nil       // overrides the MAG user agent
    var timezone: String? = nil        // e.g. America/Halifax
    var language: String? = nil        // stb_lang, e.g. en
    var imageVersion: String? = nil    // image_version
    var hwVersion: String? = nil       // hw_version
    var portalPath: String? = nil      // forces e.g. /portal.php or /server/load.php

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
    /// Stalker: `is_series == 1`, a show folder. Opens the series screen, never plays.
    var isSeries: Bool? = nil
    var genre: String? = nil

    /// The same folder as a series, for the series screen.
    var asSeries: SeriesItem {
        SeriesItem(id: "vod:" + id, name: name, poster: poster, categoryId: categoryId, rating: rating,
                   year: year, plot: plot, added: added)
    }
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

// MARK: - Profile sharing (QR / link between Lumen apps)

struct ProfileShare: Codable {
    var v: Int = 1
    var name: String
    var kind: ProviderKind
    var url: String
    var username: String?
    var password: String?
    var mac: String?
    var serial: String?
    var deviceId: String?
    var deviceId2: String?
    var stbModel: String?
    var signature: String?
    var userAgent: String?
    var timezone: String?
    var language: String?
    var imageVersion: String?
    var hwVersion: String?
    var portalPath: String?

    static let scheme = "lumen://profile?d="

    init(profile p: Profile, password: String?) {
        name = p.name; kind = p.kind; url = p.url
        username = p.username.isEmpty ? nil : p.username
        self.password = password?.isEmpty == false ? password : nil
        if p.kind == .stalker {
            mac = p.mac; serial = p.serial.isEmpty ? nil : p.serial
            deviceId = p.deviceId.isEmpty ? nil : p.deviceId
            deviceId2 = p.deviceId2.isEmpty ? nil : p.deviceId2
            stbModel = p.stbModel; signature = p.signature; userAgent = p.userAgent
            timezone = p.timezone; language = p.language; imageVersion = p.imageVersion
            hwVersion = p.hwVersion; portalPath = p.portalPath
        }
    }

    /// A link that fits in a QR code: lumen://profile?d=<base64url JSON>
    var link: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = (try? enc.encode(self)) ?? Data()
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Self.scheme + b64
    }

    static func parse(_ text: String) -> ProfileShare? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let r = t.range(of: "d=") , t.lowercased().hasPrefix("lumen://") else { return nil }
        var b64 = String(t[r.upperBound...])
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONDecoder().decode(ProfileShare.self, from: data)
    }

    /// Builds a new profile. `keepIdentity` false gives the Stalker profile a fresh MAC.
    func makeProfile(keepIdentity: Bool) -> Profile {
        var p = Profile(name: name, kind: kind, url: url)
        p.username = username ?? ""
        if kind == .stalker {
            if keepIdentity {
                p.mac = mac ?? Profile.randomMAC(); p.serial = serial ?? ""
                p.deviceId = deviceId ?? ""; p.deviceId2 = deviceId2 ?? ""; p.signature = signature
            } else {
                p.mac = Profile.randomMAC()
            }
            p.stbModel = stbModel; p.userAgent = userAgent; p.timezone = timezone
            p.language = language; p.imageVersion = imageVersion; p.hwVersion = hwVersion; p.portalPath = portalPath
        }
        return p
    }
}
