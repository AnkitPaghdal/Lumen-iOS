import Foundation
import SwiftUI
import UIKit
import AVKit
import MediaPlayer

@MainActor
final class PlayerModel: ObservableObject {
    enum Phase: Equatable { case resolving, loading, playing, paused, failed(String), finished }

    @Published var index: Int
    @Published var phase: Phase = .resolving
    @Published var time: Double = 0
    @Published var duration: Double = 0
    @Published var buffering = false
    @Published var scrubbing = false
    @Published var scrubTime: Double = 0
    @Published var engineKind: EngineKind = .apple
    @Published var engineVersion = 0           // bumps when the engine (and its view) changes
    @Published var epg: [EPGEntry] = []
    @Published var rate: Float = 1
    @Published var fill = false
    @Published var toast: String?
    @Published var resumedFrom: Double?
    /// What the user asked for. Pause/play follows this, not the engine's guess.
    @Published var userPaused = false
    /// Seconds the live picture is behind real time (after a pause or a jump back).
    @Published var liveDelay: Double = 0
    @Published var audioTracks: [MediaTrack] = []
    @Published var subtitleTracks: [MediaTrack] = []
    private var pauseStarted: Date?
    private var lastTrackRefresh = Date.distantPast
    private var recorded = false

    let items: [PlayItem]
    private(set) var engine: PlayerEngine?
    private var attempts: [(URL, EngineKind)] = []
    private var attemptIndex = 0
    private var loadStarted = Date()
    private var pendingSeek: Double?
    private var lastSaved = Date.distantPast
    private var lastTimeSeen: Double = -1
    private var lastAdvance = Date()
    private var started = false
    private var reconnects = 0
    /// Fresh links asked for after playback failed (Stalker: a new link per retry).
    private var linkRetries = 0
    /// While a seek is in flight the bar shows the target, not the engine's old clock.
    private var seekTarget: Double?
    private var seekDeadline = Date.distantPast
    private var seekDebounce: Task<Void, Never>?
    private var timer: Timer?
    private var startOver: Bool
    private weak var session: Session?
    private weak var progress: ProgressStore?
    var pipController: AVPictureInPictureController?

    var item: PlayItem { items[index] }
    var isLive: Bool { item.type == .live }
    var canPrev: Bool { index > 0 }
    var canNext: Bool { index + 1 < items.count }

    init(request: PlayerRequest) {
        items = request.items
        index = request.index
        startOver = request.startOver
    }

    var isRunning: Bool { timer != nil }

    func start(session: Session, progress: ProgressStore) {
        if timer != nil { return }
        self.session = session
        self.progress = progress
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        open(index)
    }

    func shutdown() {
        saveProgress(force: true)
        timer?.invalidate()
        timer = nil
        engine?.stop()
        engine = nil
        pipController = nil
    }

    // MARK: Opening

    func open(_ i: Int) {
        saveProgress(force: true)
        index = i
        phase = .resolving
        time = 0; duration = 0; epg = []; resumedFrom = nil
        pendingSeek = nil
        userPaused = false
        buffering = false
        reconnects = 0
        linkRetries = 0
        seekTarget = nil
        seekDebounce?.cancel()
        liveDelay = 0
        pauseStarted = nil
        recorded = false
        audioTracks = []; subtitleTracks = []
        let it = items[i]
        if !isLive, !startOver, let saved = progress?.position(it.progressKey), saved.position > 20, saved.fraction < 0.95 {
            pendingSeek = saved.position
        }
        startOver = false
        Task {
            do {
                let (url, fallback) = try await it.resolve()
                guard it === self.item else { return }
                let pref = PlayerEnginePref(rawValue: UserDefaults.standard.string(forKey: "playerEngine") ?? "") ?? .auto
                attempts = Self.attemptOrder(url: url, fallback: fallback, live: it.type == .live, pref: pref)
                attemptIndex = 0
                startAttempt()
            } catch {
                guard it === self.item else { return }
                phase = .failed(error.localizedDescription)
            }
        }
        if isLive, let ch = it.channel, let prov = session?.provider {
            Task {
                let list = (try? await prov.shortEPG(ch)) ?? []
                if it === self.item { self.epg = list }
            }
        }
    }

    /// Live TV: Apple's player first (HLS preferred, picture in picture works), VLC as the fallback.
    /// Movies and series: VLC first (plays MKV, AVI and most codecs), Apple's player as the fallback.
    static func isHLSURL(_ u: URL) -> Bool { u.absoluteString.lowercased().contains(".m3u8") }

    static func attemptOrder(url: URL, fallback: URL?, live: Bool, pref: PlayerEnginePref) -> [(URL, EngineKind)] {
        let urls = [url] + (fallback.map { [$0] } ?? [])
        let isHLS: (URL) -> Bool = { $0.absoluteString.lowercased().contains(".m3u8") }
        var list: [(URL, EngineKind)] = []
        let vlc = VLCAvailability.isAvailable
        switch pref {
        case .apple:
            list = urls.map { ($0, .apple) }
        case .vlc where vlc:
            list = urls.map { ($0, .vlc) }
        default:
            if live && !isHLS(url) && vlc {
                // .ts first (host refuses HLS, or the user chose TS): VLC plays MPEG-TS, Apple's player takes the HLS fallback.
                list += [(url, .vlc)]
                if let f = fallback { list += [(f, .apple)] }
            } else if live {
                list += urls.sorted { isHLS($0) && !isHLS($1) }.map { ($0, .apple) }
                if vlc { list += urls.sorted { !isHLS($0) && isHLS($1) }.map { ($0, .vlc) } }
            } else if isHLS(url) {
                // HLS (Stalker VOD links): Apple's player first, VLC as the fallback.
                list += urls.map { ($0, .apple) }
                if vlc { list += urls.map { ($0, .vlc) } }
            } else {
                if vlc { list += urls.map { ($0, .vlc) } }
                list += urls.map { ($0, .apple) }
            }
        }
        var seen = Set<String>()
        return list.filter { seen.insert("\($0.0.absoluteString)|\($0.1.rawValue)").inserted }
    }

    private var headers: [String: String] {
        if session?.profile?.kind == .stalker { return ["User-Agent": StalkerProvider.userAgent] }
        return ["User-Agent": "OnyxTV/1.3 (iPhone)"]
    }

    private func startAttempt() {
        guard attemptIndex < attempts.count else { return }
        let (url, kind) = attempts[attemptIndex]
        if engine?.kind != kind || engine == nil {
            engine?.stop()
            engine = EngineFactory.make(kind)
            engineKind = engine!.kind
            engineVersion += 1
            pipController = nil
        }
        engine?.setRate(rate)
        engine?.load(url, headers: headers)
        if fill { engine?.setFill(true) }
        // Picture in picture starts by itself when the app goes to the background (Apple player only).
        if let apple = engine as? AppleEngine, AVPictureInPictureController.isPictureInPictureSupported() {
            if pipController == nil {
                pipController = AVPictureInPictureController(playerLayer: apple.playerLayer)
            }
            pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
        liveDelay = 0
        pauseStarted = nil
        loadStarted = Date()
        lastTimeSeen = -1
        lastAdvance = Date()
        started = false
        phase = .loading
    }

    private func failCurrent(_ message: String) {
        // Live HLS refused (many Xtream panels answer .m3u8 with HTTP 405): remember the host so the next
        // channel on it starts on .ts at once.
        if isLive, attemptIndex < attempts.count, Self.isHLSURL(attempts[attemptIndex].0),
           attempts.dropFirst(attemptIndex + 1).contains(where: { !Self.isHLSURL($0.0) }) {
            HlsMemory.markRefused(attempts[attemptIndex].0)
        }
        if attemptIndex + 1 < attempts.count {
            attemptIndex += 1
            showToast("Trying another way to play…")
            startAttempt()
            return
        }
        // Every engine tried: ask the portal for a fresh link (Stalker links expire or get cut off).
        let it = item
        if !isLive, let retry = it.retryLink, linkRetries < 6 {
            linkRetries += 1
            let n = linkRetries
            engine?.stop()
            phase = .resolving
            showToast("Getting a new link…")
            Task {
                let url = try? await retry(n)
                guard it === self.item else { return }
                if let url {
                    let pref = PlayerEnginePref(rawValue: UserDefaults.standard.string(forKey: "playerEngine") ?? "") ?? .auto
                    self.attempts = Self.attemptOrder(url: url, fallback: nil, live: false, pref: pref)
                    self.attemptIndex = 0
                    if self.pendingSeek == nil, self.time > 5 { self.pendingSeek = self.time }
                    self.startAttempt()
                } else {
                    self.phase = .failed(message)
                }
            }
            return
        }
        engine?.stop()
        phase = .failed(message)
    }

    func retry() { open(index) }
    func restart() { startOver = true; open(index) }

    // MARK: Ticking

    private func tick() {
        guard let e = engine else { return }
        switch phase {
        case .loading, .playing, .paused: break
        default: return
        }
        if let f = e.failure {
            if started && isLive && reconnects < 3 { reconnect(); return }
            failCurrent(f); return
        }
        let t = e.currentTime
        if let target = seekTarget, abs(t - target) < 2 || Date() > seekDeadline { seekTarget = nil }
        if !scrubbing && seekTarget == nil { time = t }
        let d = e.duration
        if d > 0 { duration = d }

        // Progress is judged by the clock moving, which works the same for VLC and AVPlayer.
        if abs(t - lastTimeSeen) > 0.05 {
            if lastTimeSeen >= 0 || t > 0.3 { started = true }
            lastTimeSeen = t
            lastAdvance = Date()
        }
        if e.isPlaying && e.kind == .apple { started = true }
        if started && !recorded {
            recorded = true
            session?.recordLastPlayed(item)
        }
        if started && Date().timeIntervalSince(lastTrackRefresh) > 3 {
            lastTrackRefresh = Date()
            let a = e.audioTracks(), st = e.subtitleTracks()
            if a != audioTracks { audioTracks = a }
            if st != subtitleTracks { subtitleTracks = st }
        }
        if pauseStarted != nil { objectWillChange.send() }   // keeps the "behind live" counter moving

        if phase == .loading {
            if started {
                phase = userPaused ? .paused : .playing
                if let s = pendingSeek, !isLive {
                    pendingSeek = nil
                    e.seek(to: s)
                    resumedFrom = s
                    showToast("Resumed at \(s.clock)")
                }
            } else if Date().timeIntervalSince(loadStarted) > (e.kind == .vlc ? 15 : 20) {
                failCurrent("The stream didn't start. The server may be offline or the format isn't supported.")
                return
            }
        }
        buffering = !userPaused && (phase == .loading || Date().timeIntervalSince(lastAdvance) > 1.5)

        // A live stream that stalls for a long time gets reconnected.
        if isLive, phase == .playing, !userPaused, Date().timeIntervalSince(lastAdvance) > 12, reconnects < 3 {
            reconnect(); return
        }

        if e.ended {
            if isLive {
                if reconnects < 3 { reconnect() } else { failCurrent("The channel stopped streaming.") }
                return
            }
            saveProgress(force: true, finished: true)
            if item.type == .series && canNext && UserDefaults.standard.object(forKey: "autoplayNext") as? Bool ?? true {
                showToast("Next episode")
                open(index + 1)
            } else {
                phase = .finished
            }
            return
        }
        saveProgress(force: false)
    }

    private func reconnect() {
        reconnects += 1
        liveDelay = 0
        pauseStarted = nil
        showToast("Reconnecting…")
        startAttempt()
    }

    // MARK: Controls

    func togglePlay() {
        guard let e = engine else { return }
        if userPaused {
            userPaused = false
            if let p = pauseStarted { liveDelay += Date().timeIntervalSince(p) }
            pauseStarted = nil
            e.play()
            lastAdvance = Date()
            if phase == .paused { phase = .playing }
        } else {
            userPaused = true
            if isLive { pauseStarted = Date() }
            e.pause()
            if phase == .playing { phase = .paused }
            buffering = false
        }
    }

    /// How far behind live the picture is right now, including a pause in progress.
    var currentLiveDelay: Double {
        liveDelay + (pauseStarted.map { Date().timeIntervalSince($0) } ?? 0)
    }

    /// Skip inside a delayed live stream. Going forward past live just syncs to live.
    func liveJump(_ seconds: Double) {
        guard isLive, let e = engine else { return }
        if seconds > 0 && seconds >= currentLiveDelay - 1 { goLive(); return }
        if userPaused { togglePlay() }
        e.jump(by: seconds)
        liveDelay = max(0, liveDelay - seconds)
        lastAdvance = Date()
    }

    /// Back to the live edge: seek where the engine can, otherwise reopen the stream.
    func goLive() {
        guard let e = engine else { return }
        userPaused = false
        pauseStarted = nil
        if !e.goLive() { startAttempt() }
        liveDelay = 0
        showToast("Live")
    }

    func selectAudio(_ t: MediaTrack) {
        engine?.selectAudio(t.id)
        lastTrackRefresh = .distantPast
        showToast("Audio: \(t.name)")
    }

    func selectSubtitle(_ t: MediaTrack?) {
        engine?.selectSubtitle(t?.id)
        lastTrackRefresh = .distantPast
        showToast(t.map { "Subtitles: \($0.name)" } ?? "Subtitles off")
    }

    /// Skip buttons and double taps: repeated presses within ~110 ms are merged into one seek.
    func seek(by delta: Double) {
        if isLive { liveJump(delta); return }
        guard engine != nil else { return }
        let target = min(max(time + delta, 0), duration > 0 ? duration - 1 : time + delta)
        commitSeek(target, coalesce: true)
    }

    func seek(to t: Double) {
        guard !isLive else { return }
        commitSeek(t, coalesce: false)
    }

    /// The bar moves to the target first, then the engine seeks; the engine's clock is ignored
    /// until it reaches the target, so the bar never jumps back.
    private func commitSeek(_ target: Double, coalesce: Bool) {
        time = target
        seekTarget = target
        seekDeadline = Date().addingTimeInterval(4)
        lastAdvance = Date()
        seekDebounce?.cancel()
        if coalesce {
            seekDebounce = Task {
                try? await Task.sleep(nanoseconds: 110_000_000)
                if Task.isCancelled { return }
                self.seekDeadline = Date().addingTimeInterval(4)
                self.engine?.seek(to: target)
            }
        } else {
            engine?.seek(to: target)
        }
    }

    func startOverNow() {
        seek(to: 0)
        resumedFrom = nil
    }

    func setRate(_ r: Float) {
        rate = r
        engine?.setRate(r)
        showToast(String(format: "Speed %.2gx", r))
    }

    func toggleFill() {
        fill.toggle()
        engine?.setFill(fill)
        showToast(fill ? "Zoom to fill" : "Fit to screen")
    }

    func next() { if canNext { open(index + 1) } }
    func prev() { if canPrev { open(index - 1) } }

    func showToast(_ s: String) {
        toast = s
        let current = s
        Task {
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self.toast == current { self.toast = nil }
        }
    }

    // MARK: Progress

    private func saveProgress(force: Bool, finished: Bool = false) {
        guard let progress, let session, let pid = session.profile?.id else { return }
        guard index < items.count else { return }
        let it = item
        guard it.type != .live, duration > 0, time > 5 || finished else { return }
        if !force && Date().timeIntervalSince(lastSaved) < 5 { return }
        lastSaved = Date()
        progress.update(ContinueEntry(key: it.progressKey, profileId: pid, title: it.title, subtitle: it.subtitle,
                                      artwork: it.series?.poster ?? it.artwork,
                                      position: finished ? duration : time, duration: duration, updated: Date(),
                                      vod: it.vod, episode: it.episode, series: it.series))
    }
}

// MARK: - System volume / brightness helpers

final class SystemVolume {
    static let shared = SystemVolume()
    let volumeView: MPVolumeView = {
        let v = MPVolumeView(frame: CGRect(x: -2000, y: -2000, width: 10, height: 10))
        v.alpha = 0.01
        return v
    }()
    private var slider: UISlider? { volumeView.subviews.compactMap { $0 as? UISlider }.first }

    var value: Float {
        get { AVAudioSession.sharedInstance().outputVolume }
        set { slider?.setValue(min(max(newValue, 0), 1), animated: false) }
    }
}

enum Orientation {
    static func apply(_ mask: UIInterfaceOrientationMask, rotateTo target: UIInterfaceOrientationMask? = nil) {
        AppDelegate.orientationLock = mask
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        for window in scene.windows {
            var vc = window.rootViewController
            while let c = vc {
                c.setNeedsUpdateOfSupportedInterfaceOrientations()
                vc = c.presentedViewController
            }
        }
        if let target { scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { _ in } }
    }

    static var isLandscape: Bool {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.interfaceOrientation.isLandscape ?? false
    }

    static var currentMask: UIInterfaceOrientationMask {
        let o = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.interfaceOrientation ?? .portrait
        switch o {
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        case .portraitUpsideDown: return .portraitUpsideDown
        default: return .portrait
        }
    }
}

/// Hosts whose live .m3u8 links failed; their channels start on .ts directly (like Android 1.7.27/1.7.28).
enum HlsMemory {
    private static let key = "hls.refusedHosts"
    static func refused(_ url: URL) -> Bool {
        guard let h = url.host?.lowercased() else { return false }
        return (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(h)
    }
    static func markRefused(_ url: URL) {
        guard let h = url.host?.lowercased() else { return }
        var list = UserDefaults.standard.stringArray(forKey: key) ?? []
        if !list.contains(h) { list.append(h); UserDefaults.standard.set(Array(list.suffix(20)), forKey: key) }
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}
