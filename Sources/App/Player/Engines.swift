import Foundation
import AVFoundation
import AVKit
import UIKit
#if canImport(MobileVLCKit)
import MobileVLCKit
#endif

enum VLCAvailability {
    #if canImport(MobileVLCKit)
    static let isAvailable = true
    #else
    static let isAvailable = false
    #endif
}

enum EngineKind: String { case apple = "Apple", vlc = "VLC" }

/// A playback backend. State is polled by PlayerModel, so engines need no delegate plumbing.
protocol PlayerEngine: AnyObject {
    var kind: EngineKind { get }
    var view: UIView { get }
    func load(_ url: URL, headers: [String: String])
    func play()
    func pause()
    func stop()
    func seek(to seconds: Double)
    func setRate(_ rate: Float)
    func setFill(_ fill: Bool)
    var currentTime: Double { get }
    /// 0 for live / unknown
    var duration: Double { get }
    var isPlaying: Bool { get }
    var isBuffering: Bool { get }
    var failure: String? { get }
    var ended: Bool { get }
    var hasStarted: Bool { get }
}

// MARK: - Apple

final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

final class AppleEngine: PlayerEngine {
    let kind = EngineKind.apple
    let player = AVPlayer()
    private let layerView = PlayerLayerView()
    var view: UIView { layerView }
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var stallFailure: String?
    private(set) var ended = false
    private(set) var hasStarted = false
    private var rate: Float = 1

    var playerLayer: AVPlayerLayer { layerView.playerLayer }

    init() {
        layerView.backgroundColor = .black
        layerView.playerLayer.player = player
        layerView.playerLayer.videoGravity = .resizeAspect
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func load(_ url: URL, headers: [String: String]) {
        ended = false
        hasStarted = false
        stallFailure = nil
        let options: [String: Any]? = headers.isEmpty ? nil : ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let o = failObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            self?.ended = true
        }
        failObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] n in
            let err = n.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.stallFailure = err?.localizedDescription ?? "Playback stopped."
        }
        player.replaceCurrentItem(with: item)
        player.play()
    }

    func play() { player.playImmediately(atRate: rate) }
    func pause() { player.pause() }
    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let o = failObserver { NotificationCenter.default.removeObserver(o) }
    }
    func seek(to seconds: Double) {
        ended = false
        player.seek(to: CMTime(seconds: max(seconds, 0), preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
    }
    func setRate(_ r: Float) { rate = r; if isPlaying { player.rate = r } }
    func setFill(_ fill: Bool) { layerView.playerLayer.videoGravity = fill ? .resizeAspectFill : .resizeAspect }

    var currentTime: Double { let t = player.currentTime().seconds; return t.isFinite ? t : 0 }
    var duration: Double {
        guard let d = player.currentItem?.duration.seconds, d.isFinite else { return 0 }
        return d
    }
    var isPlaying: Bool {
        let p = player.timeControlStatus == .playing
        if p { hasStarted = true }
        return p
    }
    var isBuffering: Bool { player.timeControlStatus == .waitingToPlayAtSpecifiedRate || player.currentItem?.status == .unknown }
    var failure: String? {
        if let item = player.currentItem, item.status == .failed {
            return item.error?.localizedDescription ?? "This stream can't be played by the Apple player."
        }
        return stallFailure
    }
}

// MARK: - VLC

#if canImport(MobileVLCKit)
final class VLCEngine: PlayerEngine {
    let kind = EngineKind.vlc
    let player = VLCMediaPlayer()
    let view: UIView = UIView()
    private(set) var hasStarted = false

    init() {
        view.backgroundColor = .black
        player.drawable = view
    }

    func load(_ url: URL, headers: [String: String]) {
        hasStarted = false
        let media = VLCMedia(url: url)
        var opts: [String: Any] = ["network-caching": 2000, "http-reconnect": true]
        if let ua = headers["User-Agent"] { opts["http-user-agent"] = ua }
        if let ref = headers["Referer"] { opts["http-referrer"] = ref }
        media.addOptions(opts)
        player.media = media
        player.play()
    }

    func play() { player.play() }
    func pause() { player.pause() }
    func stop() { player.stop() }
    func seek(to seconds: Double) { player.time = VLCTime(int: Int32(max(seconds, 0) * 1000)) }
    func setRate(_ r: Float) { player.rate = r }
    func setFill(_ fill: Bool) {
        if fill {
            let b = view.bounds.size
            if b.width > 0, b.height > 0 {
                player.videoAspectRatio = strdup("\(Int(b.width)):\(Int(b.height))")
            }
        } else {
            player.videoAspectRatio = nil
        }
    }

    var currentTime: Double { Double(player.time.intValue) / 1000 }
    var duration: Double { Double(player.media?.length.intValue ?? 0) / 1000 }
    var isPlaying: Bool {
        let p = player.isPlaying && player.state != .buffering && player.state != .opening
        if p && player.time.intValue > 0 { hasStarted = true }
        return p
    }
    var isBuffering: Bool { player.state == .buffering || player.state == .opening }
    var failure: String? { player.state == .error ? "The VLC engine couldn't open this stream." : nil }
    var ended: Bool { player.state == .ended || (player.state == .stopped && hasStarted) }
}
#endif

enum EngineFactory {
    static func make(_ kind: EngineKind) -> PlayerEngine {
        #if canImport(MobileVLCKit)
        if kind == .vlc { return VLCEngine() }
        #endif
        return AppleEngine()
    }

    static func preferred(for url: URL, pref: PlayerEnginePref) -> EngineKind {
        switch pref {
        case .apple: return .apple
        case .vlc: return VLCAvailability.isAvailable ? .vlc : .apple
        case .auto:
            let s = url.absoluteString.lowercased()
            let ext = url.pathExtension.lowercased()
            if ["m3u8", "mp4", "m4v", "mov", "mp3", "aac", "m4a"].contains(ext) || s.contains(".m3u8") { return .apple }
            return VLCAvailability.isAvailable ? .vlc : .apple
        }
    }
}
