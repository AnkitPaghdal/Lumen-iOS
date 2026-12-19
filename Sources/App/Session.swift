import Foundation
import SwiftUI

/// Something the player can open; resolves its URL lazily (Stalker needs create_link per play).
final class PlayItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let artwork: URL?
    let type: MediaType
    let progressKey: String
    let channel: LiveChannel?
    let vod: VodItem?
    let episode: Episode?
    let series: SeriesItem?
    let resolve: () async throws -> (URL, URL?)

    init(id: String, title: String, subtitle: String? = nil, artwork: URL? = nil, type: MediaType, progressKey: String,
         channel: LiveChannel? = nil, vod: VodItem? = nil, episode: Episode? = nil, series: SeriesItem? = nil,
         resolve: @escaping () async throws -> (URL, URL?)) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.artwork = artwork; self.type = type
        self.progressKey = progressKey; self.channel = channel; self.vod = vod; self.episode = episode
        self.series = series; self.resolve = resolve
    }
}

struct PlayerRequest: Identifiable {
    let id = UUID()
    let items: [PlayItem]
    let index: Int
    var startOver = false
}

@MainActor
final class Session: ObservableObject {
    @Published var profile: Profile?
    @Published var provider: IPTVProvider?
    @Published var account: AccountInfo?
    @Published var connecting = false
    @Published var lastError: String?
    @Published var player: PlayerRequest?

    @AppStorage("liveFormat") var liveFormat: String = LiveFormatPref.hls.rawValue

    func connect(_ p: Profile, secret: String) async -> Bool {
        connecting = true
        lastError = nil
        defer { connecting = false }
        provider = nil
        account = nil
        let prov = ProviderFactory.make(p, secret: secret)
        // A profile that has worked before opens straight away from its saved lists;
        // the login finishes in the background.
        if Disk.exists("cache-\(p.id.uuidString)-live-chans.json") {
            provider = prov
            profile = p
            Task {
                do { account = try await prov.login() }
                catch { if provider === prov { lastError = error.localizedDescription } }
            }
            return true
        }
        do {
            account = try await prov.login()
            provider = prov
            profile = p
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func disconnect() {
        provider = nil
        profile = nil
        account = nil
        lastError = nil
    }

    func cacheKey(_ name: String) -> String? {
        profile.map { "\($0.id.uuidString)-\(name)" }
    }

    // MARK: Building play items

    func item(live c: LiveChannel) -> PlayItem {
        let prov = provider
        let isXtream = profile?.kind == .xtream
        let preferTS = liveFormat == LiveFormatPref.ts.rawValue
        return PlayItem(id: "live-\(c.id)", title: c.name, subtitle: c.number.map { "Channel \($0)" }, artwork: c.logo,
                        type: .live, progressKey: "live-\(c.id)", channel: c) {
            guard let prov else { throw ProviderError.message("Not connected.") }
            let url = try await prov.resolve(live: c)
            if isXtream, url.pathExtension == "m3u8" {
                let ts = URL(string: url.absoluteString.replacingOccurrences(of: ".m3u8", with: ".ts"))
                if preferTS { return (ts ?? url, url) }
                return (url, ts)
            }
            return (url, nil)
        }
    }

    func item(vod v: VodItem) -> PlayItem {
        let prov = provider
        return PlayItem(id: "vod-\(v.id)", title: v.name, subtitle: v.year, artwork: v.poster, type: .movie,
                        progressKey: progressKey("vod-\(v.id)"), vod: v) {
            guard let prov else { throw ProviderError.message("Not connected.") }
            return (try await prov.resolve(vod: v), nil)
        }
    }

    func item(episode e: Episode, series s: SeriesItem) -> PlayItem {
        let prov = provider
        return PlayItem(id: "ep-\(e.id)", title: s.name, subtitle: "S\(e.season) · E\(e.number) — \(e.title)",
                        artwork: e.still ?? s.poster, type: .series,
                        progressKey: progressKey("ep-\(e.id)"), episode: e, series: s) {
            guard let prov else { throw ProviderError.message("Not connected.") }
            return (try await prov.resolve(episode: e, of: s), nil)
        }
    }

    func progressKey(_ raw: String) -> String { "\(profile?.id.uuidString ?? "-")|\(raw)" }

    func play(_ items: [PlayItem], at index: Int, startOver: Bool = false) {
        guard !items.isEmpty else { return }
        player = PlayerRequest(items: items, index: min(max(index, 0), items.count - 1), startOver: startOver)
    }
}

/// Generic async loader used by list screens.
/// With a cache key, the last result is shown at once from disk and refreshed in the background.
@MainActor
final class Loader<T>: ObservableObject {
    @Published var value: T?
    @Published var error: String?
    @Published var loading = false

    func load(force: Bool = false, _ work: @escaping () async throws -> T) async {
        if value != nil && !force { return }
        loading = true
        error = nil
        do { value = try await work() } catch { if !(error is CancellationError) { self.error = error.localizedDescription } }
        loading = false
    }
}

extension Loader where T: Codable {
    func load(cache key: String?, force: Bool = false, _ work: @escaping () async throws -> T) async {
        guard let key else { await load(force: force, work); return }
        let file = "cache-\(key).json"
        var fromDisk = false
        if value == nil, let cached = Disk.load(file, as: T.self) {
            value = cached
            fromDisk = true
        }
        if value != nil && !force && !fromDisk { return }
        loading = true
        error = nil
        do {
            let fresh = try await work()
            value = fresh
            Disk.save(fresh, file)
        } catch {
            // Keep showing what we have; only report when there is nothing on screen.
            if value == nil && !(error is CancellationError) { self.error = error.localizedDescription }
        }
        loading = false
    }
}
