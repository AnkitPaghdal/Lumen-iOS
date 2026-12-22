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
    /// A fresh link after playback failed (attempt 1, 2, 3…); nil when nothing is left to try.
    var retryLink: ((Int) async throws -> URL?)?

    init(id: String, title: String, subtitle: String? = nil, artwork: URL? = nil, type: MediaType, progressKey: String,
         channel: LiveChannel? = nil, vod: VodItem? = nil, episode: Episode? = nil, series: SeriesItem? = nil,
         retryLink: ((Int) async throws -> URL?)? = nil,
         resolve: @escaping () async throws -> (URL, URL?)) {
        self.id = id; self.title = title; self.subtitle = subtitle; self.artwork = artwork; self.type = type
        self.progressKey = progressKey; self.channel = channel; self.vod = vod; self.episode = episode
        self.series = series; self.retryLink = retryLink; self.resolve = resolve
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
    /// false until the library check after connecting has finished (or was skipped)
    @Published var libraryReady = false
    @Published var steps: [LibraryStep] = []
    @Published var resumeOffer: LastPlayed?
    private var resumeChecked = false

    @AppStorage("liveFormat") var liveFormat: String = LiveFormatPref.hls.rawValue

    func connect(_ p: Profile, secret: String) async -> Bool {
        connecting = true
        lastError = nil
        defer { connecting = false }
        provider = nil
        account = nil
        libraryReady = false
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
        libraryReady = false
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
                // Hosts that refused .m3u8 before start on .ts straight away (no 4-second detour).
                if preferTS || HlsMemory.refused(url) { return (ts ?? url, url) }
                return (url, ts)
            }
            return (url, nil)
        }
    }

    func item(vod v: VodItem) -> PlayItem {
        let prov = provider
        return PlayItem(id: "vod-\(v.id)", title: v.name, subtitle: v.year, artwork: v.poster, type: .movie,
                        progressKey: progressKey("vod-\(v.id)"), vod: v,
                        retryLink: { n in try await prov?.retryLink(vod: v, attempt: n) }) {
            guard let prov else { throw ProviderError.message("Not connected.") }
            return (try await prov.resolve(vod: v), nil)
        }
    }

    func item(episode e: Episode, series s: SeriesItem) -> PlayItem {
        let prov = provider
        return PlayItem(id: "ep-\(e.id)", title: s.name, subtitle: "S\(e.season) · E\(e.number) — \(e.title)",
                        artwork: e.still ?? s.poster, type: .series,
                        progressKey: progressKey("ep-\(e.id)"), episode: e, series: s,
                        retryLink: { n in try await prov?.retryLink(episode: e, of: s, attempt: n) }) {
            guard let prov else { throw ProviderError.message("Not connected.") }
            return (try await prov.resolve(episode: e, of: s), nil)
        }
    }

    func progressKey(_ raw: String) -> String { "\(profile?.id.uuidString ?? "-")|\(raw)" }

    // MARK: Last played

    func recordLastPlayed(_ it: PlayItem) {
        guard let pid = profile?.id else { return }
        let lp = LastPlayed(profileId: pid, title: it.title, subtitle: it.subtitle, artwork: it.series?.poster ?? it.artwork,
                            channel: it.channel, vod: it.vod, episode: it.episode, series: it.series, date: Date())
        Disk.save(lp, "last-played-\(pid.uuidString).json")
    }

    /// Offered once per launch, right after the library is ready.
    func checkResumeOffer() {
        guard !resumeChecked, let pid = profile?.id else { return }
        resumeChecked = true
        resumeOffer = Disk.load("last-played-\(pid.uuidString).json", as: LastPlayed.self)
    }

    func resume(_ lp: LastPlayed) {
        resumeOffer = nil
        if let c = lp.channel { play([item(live: c)], at: 0) }
        else if let v = lp.vod { play([item(vod: v)], at: 0) }
        else if let e = lp.episode, let s = lp.series { play([item(episode: e, series: s)], at: 0) }
    }

    // MARK: Library check

    /// Before Home opens, ask the server for every section at once, so we know what it returns
    /// and the screens open from memory instead of waiting one by one.
    func prepareLibrary() async {
        guard let prov = provider, let pid = profile?.id.uuidString else { libraryReady = true; return }
        let stalker = profile?.kind == .stalker
        steps = stalker
            ? [LibraryStep(id: "live", title: "Live TV categories"),
               LibraryStep(id: "vodcats", title: "VOD categories"),
               LibraryStep(id: "movies", title: "Latest movies"),
               LibraryStep(id: "series", title: "Latest series")]
            : [LibraryStep(id: "live", title: "Live TV categories"),
               LibraryStep(id: "vodcats", title: "Movie categories"),
               LibraryStep(id: "seriescats", title: "Series categories"),
               LibraryStep(id: "movies", title: "Latest movies"),
               LibraryStep(id: "series", title: "Latest series")]
        func set(_ id: String, _ state: LibraryStep.State) {
            if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].state = state }
        }
        func key(_ name: String) -> String { "cache-\(pid)-\(name).json" }
        let all = MediaCategory(id: "__all", name: "All")

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                do { let c = try await prov.liveCategories(); Disk.save(c, key("live-cats")); set("live", c.isEmpty ? .empty : .ok(c.count)) }
                catch { set("live", .failed(error.localizedDescription)) }
            }
            group.addTask { @MainActor in
                do { let c = try await prov.vodCategories(); Disk.save([all] + c, key("vod-cats")); set("vodcats", c.isEmpty ? .empty : .ok(c.count)) }
                catch { set("vodcats", .failed(error.localizedDescription)) }
            }
            if !stalker { group.addTask { @MainActor in
                do { let c = try await prov.seriesCategories(); Disk.save([all] + c, key("series-cats")); set("seriescats", c.isEmpty ? .empty : .ok(c.count)) }
                catch { set("seriescats", .failed(error.localizedDescription)) }
            } }
            group.addTask { @MainActor in
                async let m = Result(asyncCatching: { try await prov.vodItems(category: nil) })
                async let s = Result(asyncCatching: { try await prov.series(category: nil) })
                let (mr, sr) = await (m, s)
                switch mr { case .success(let v): set("movies", v.isEmpty ? .empty : .ok(v.count)); case .failure(let e): set("movies", .failed(e.localizedDescription)) }
                switch sr { case .success(let v): set("series", v.isEmpty ? .empty : .ok(v.count)); case .failure(let e): set("series", .failed(e.localizedDescription)) }
                Disk.save(HomeData.build(movies: (try? mr.get()) ?? [], shows: (try? sr.get()) ?? []), key("home"))
            }
        }
        libraryReady = true
    }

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

struct LibraryStep: Identifiable, Equatable {
    enum State: Equatable { case loading, ok(Int), empty, failed(String) }
    var id: String
    var title: String
    var state: State = .loading
}

extension Result where Failure == Error {
    init(asyncCatching body: () async throws -> Success) async {
        do { self = .success(try await body()) } catch { self = .failure(error) }
    }
}
