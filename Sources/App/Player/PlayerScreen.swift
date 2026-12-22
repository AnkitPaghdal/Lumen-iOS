import SwiftUI
import AVKit
import UIKit

struct EngineSurface: UIViewRepresentable {
    let engineView: UIView?
    let version: Int
    /// An inactive surface never takes the video view (used by the preview while full screen is open).
    var active: Bool = true

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.backgroundColor = .black
        v.addSubview(SystemVolume.shared.volumeView)
        return v
    }

    func updateUIView(_ container: UIView, context: Context) {
        guard active, let ev = engineView else { return }
        if ev.superview !== container {
            container.subviews.filter { $0 !== SystemVolume.shared.volumeView }.forEach { $0.removeFromSuperview() }
            ev.frame = container.bounds
            ev.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.insertSubview(ev, at: 0)
        }
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = UIColor(Theme.accent)
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct PlayerScreen: View {
    /// true when this screen created the model (movies, series); false for the live preview's full screen.
    let owns: Bool
    var onClose: (() -> Void)? = nil
    /// false when the Live TV screen draws the video itself (so it never has to move between views)
    var showsVideo = true
    /// Movies and series turn to landscape; Live TV stays as the phone is held.
    var rotates = true
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @StateObject var model: PlayerModel
    @State var controlsVisible = true
    @State var hideTask: Task<Void, Never>?
    @State var locked = false
    @State var rotationLocked = false
    @State var gestureHUD: String?
    @State var dragMode: DragMode = .none
    @State var dragStartValue: Double = 0
    @State var doubleTapFlash: Int = 0   // -1 left, 1 right
    @AppStorage("seekStep") var seekStep = 10
    @AppStorage("showRemaining") var showRemaining = true

    enum DragMode { case none, seek, brightness, volume }

    init(request: PlayerRequest) {
        owns = true
        _model = StateObject(wrappedValue: PlayerModel(request: request))
    }

    /// Full screen for a player that is already running (Live TV preview).
    init(model: PlayerModel, onClose: @escaping () -> Void) {
        owns = false
        self.onClose = onClose
        showsVideo = false
        rotates = false
        _model = StateObject(wrappedValue: model)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if showsVideo {
                    Color.black.ignoresSafeArea()
                    EngineSurface(engineView: model.engine?.view, version: model.engineVersion)
                        .ignoresSafeArea()
                }

                gestureLayer(geo.size)

                statusLayer

                if let hud = gestureHUD {
                    Text(hud).font(.title2.monospacedDigit().bold())
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
                }

                if doubleTapFlash != 0 {
                    HStack {
                        if doubleTapFlash > 0 { Spacer() }
                        Label(doubleTapFlash < 0 ? "-\(seekStep)s" : "+\(seekStep)s",
                              systemImage: doubleTapFlash < 0 ? "gobackward" : "goforward")
                            .font(.headline).padding(14)
                            .background(.black.opacity(0.5), in: Capsule())
                            .padding(40)
                        if doubleTapFlash < 0 { Spacer() }
                    }.allowsHitTesting(false)
                }

                if locked {
                    VStack { Spacer()
                        Button { locked = false; showControls() } label: {
                            Label("Unlock", systemImage: "lock.open.fill").padding(12)
                                .background(.black.opacity(0.6), in: Capsule())
                        }.padding(.bottom, 30)
                    }.opacity(controlsVisible ? 1 : 0)
                } else if controlsVisible {
                    controls
                        .frame(width: geo.size.width, height: geo.size.height)
                        .transition(.opacity)
                }

                if let t = model.toast {
                    VStack {
                        Text(t).font(.subheadline.bold()).padding(.horizontal, 14).padding(.vertical, 8)
                            .background(.black.opacity(0.7), in: Capsule())
                            .padding(.top, 60)
                        Spacer()
                    }.allowsHitTesting(false)
                }
            }
            // Pin everything to the screen size so showing the controls can never resize (zoom) the video
            // or push buttons off the edge.
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea(.keyboard)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if owns { model.start(session: session, progress: progress) }
            if rotates { Orientation.apply(.allButUpsideDown, rotateTo: .landscape) }
            scheduleHide()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            if owns { model.shutdown() }
            if rotates { Orientation.apply(.allButUpsideDown, rotateTo: .portrait) }
        }
    }

    // MARK: Status

    @ViewBuilder private var statusLayer: some View {
        switch model.phase {
        case .resolving, .loading:
            Text(model.item.title).font(.footnote).foregroundStyle(.white.opacity(0.6))
                .allowsHitTesting(false)
        case .failed(let msg):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(Theme.accent)
                Text(msg).multilineTextAlignment(.center).foregroundStyle(.white).padding(.horizontal, 40)
                HStack {
                    Button("Try again") { model.retry() }.buttonStyle(.onyx)
                    Button("Close") { close() }.buttonStyle(.bordered)
                }
            }
        case .finished:
            VStack(spacing: 14) {
                Text("Finished").font(.title2.bold())
                HStack {
                    Button("Watch again") { model.restart() }.buttonStyle(.bordered)
                    Button("Close") { close() }.buttonStyle(.onyx)
                }
            }
        default:
            EmptyView()
        }
    }

    // MARK: Gestures

    private func gestureLayer(_ size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { loc in
                guard !locked else { return }
                let left = loc.x < size.width / 2
                model.seek(by: left ? -Double(seekStep) : Double(seekStep))
                doubleTapFlash = left ? -1 : 1
                Task { try? await Task.sleep(nanoseconds: 600_000_000); doubleTapFlash = 0 }
            }
            .onTapGesture(count: 1) { _ in
                if controlsVisible { withAnimation { controlsVisible = false } } else { showControls() }
            }
            .gesture(
                DragGesture(minimumDistance: 14)
                    .onChanged { v in
                        guard !locked else { return }
                        if dragMode == .none {
                            let dx = abs(v.translation.width), dy = abs(v.translation.height)
                            if dx > dy {
                                guard !model.isLive, model.duration > 0 else { return }
                                dragMode = .seek
                                dragStartValue = model.time
                                model.scrubbing = true
                            } else {
                                if v.startLocation.x < size.width / 2 {
                                    dragMode = .brightness
                                    dragStartValue = Double(UIScreen.main.brightness)
                                } else {
                                    dragMode = .volume
                                    dragStartValue = Double(SystemVolume.shared.value)
                                }
                            }
                        }
                        switch dragMode {
                        case .seek:
                            // full width ≈ 3 minutes, scaled for long films
                            let span = max(180, min(model.duration / 4, 600))
                            let t = min(max(dragStartValue + Double(v.translation.width / size.width) * span, 0), model.duration)
                            model.scrubTime = t
                            let delta = t - dragStartValue
                            gestureHUD = "\(t.clock)  (\(delta >= 0 ? "+" : "-")\(abs(delta).clock))"
                        case .brightness:
                            let b = min(max(dragStartValue - Double(v.translation.height / (size.height * 0.8)), 0), 1)
                            UIScreen.main.brightness = CGFloat(b)
                            gestureHUD = "☀︎ \(Int(b * 100))%"
                        case .volume:
                            let vol = min(max(dragStartValue - Double(v.translation.height / (size.height * 0.8)), 0), 1)
                            SystemVolume.shared.value = Float(vol)
                            gestureHUD = "🔊 \(Int(vol * 100))%"
                        case .none: break
                        }
                    }
                    .onEnded { _ in
                        if dragMode == .seek { model.seek(to: model.scrubTime); model.scrubbing = false }
                        dragMode = .none
                        Task { try? await Task.sleep(nanoseconds: 400_000_000); gestureHUD = nil }
                    }
            )
    }

    // MARK: Controls

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.75), .clear, .clear, .black.opacity(0.8)], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)

            VStack {
                topBar
                Spacer()
                centerButtons
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    private func iconButton(_ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.title3)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
    }

    private var topBar: some View {
        HStack(spacing: 6) {
            Button { close() } label: {
                Image(systemName: "chevron.down").font(.title2.weight(.semibold))
                    .frame(width: 48, height: 48)
                    .contentShape(Rectangle())
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(model.item.title).font(.headline).lineLimit(1)
                if let s = model.item.subtitle { Text(s).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(-1)
            languageMenu
            if model.engineKind == .apple { AirPlayButton().frame(width: 40, height: 40) }
            if model.engineKind == .apple, AVPictureInPictureController.isPictureInPictureSupported() {
                iconButton("pip.enter") { startPiP() }
            }
            iconButton(model.fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") { model.toggleFill() }
            iconButton(rotationLocked ? "lock.rotation" : "rotate.right") { toggleRotationLock() }
            iconButton("lock") { locked = true; scheduleHide() }
        }
        .foregroundStyle(.white)
    }

    /// Audio language and subtitles, for whichever engine is playing.
    private var languageMenu: some View {
        Menu {
            Section("Audio") {
                if model.audioTracks.isEmpty { Text("Only one audio track") }
                ForEach(model.audioTracks) { t in
                    Button { model.selectAudio(t) } label: {
                        if t.selected { Label(t.name, systemImage: "checkmark") } else { Text(t.name) }
                    }
                }
            }
            Section("Subtitles") {
                Button { model.selectSubtitle(nil) } label: {
                    if !model.subtitleTracks.contains(where: { $0.selected }) { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                }
                ForEach(model.subtitleTracks) { t in
                    Button { model.selectSubtitle(t) } label: {
                        if t.selected { Label(t.name, systemImage: "checkmark") } else { Text(t.name) }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble").font(.title3)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
    }

    private var centerButtons: some View {
        HStack(spacing: 30) {
            if model.items.count > 1 && (model.isLive || model.canPrev) {
                Button { model.prev(); scheduleHide() } label: {
                    Image(systemName: model.isLive ? "chevron.up.circle" : "backward.end.fill").font(.title)
                        .frame(width: 48, height: 48)
                }.disabled(!model.canPrev).opacity(model.canPrev ? 1 : 0.35)
            }
            Button { model.seek(by: -Double(seekStep)); scheduleHide() } label: {
                Image(systemName: "gobackward.\(seekStep)").font(.title).frame(width: 48, height: 48)
            }
            Button { model.togglePlay(); scheduleHide() } label: {
                Image(systemName: model.userPaused ? "play.fill" : "pause.fill").font(.system(size: 46))
                    .frame(width: 70, height: 70)
            }
            Button { model.seek(by: Double(seekStep)); scheduleHide() } label: {
                Image(systemName: "goforward.\(seekStep)").font(.title).frame(width: 48, height: 48)
            }
            .disabled(model.isLive && model.currentLiveDelay < 1)
            .opacity(model.isLive && model.currentLiveDelay < 1 ? 0.35 : 1)
            if model.items.count > 1 && (model.isLive || model.canNext) {
                Button { model.next(); scheduleHide() } label: {
                    Image(systemName: model.isLive ? "chevron.down.circle" : "forward.end.fill").font(.title)
                        .frame(width: 48, height: 48)
                }.disabled(!model.canNext).opacity(model.canNext ? 1 : 0.35)
            }
        }
        .foregroundStyle(.white)
    }

    @ViewBuilder private var liveBadge: some View {
        let delay = model.currentLiveDelay
        if delay >= 1 {
            Button { model.goLive(); scheduleHide() } label: {
                HStack(spacing: 6) {
                    Text("-\(delay.clock)").font(.caption.monospacedDigit().bold())
                    Text("GO LIVE").font(.caption.bold())
                    Image(systemName: "forward.end.fill").font(.caption)
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(Color.white.opacity(0.2), in: Capsule())
            }
        } else {
            Text("LIVE").font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                .background(Color.red, in: RoundedRectangle(cornerRadius: 4))
        }
    }

    @ViewBuilder private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isLive {
                HStack(spacing: 10) {
                    liveBadge
                    if let now = model.epg.first(where: { $0.isNow }) ?? model.epg.first {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(now.title).font(.subheadline.bold()).lineLimit(1)
                            Text("\(now.start.formatted(date: .omitted, time: .shortened)) – \(now.end.formatted(date: .omitted, time: .shortened))")
                                .font(.caption).foregroundStyle(.white.opacity(0.7))
                            if now.isNow {
                                let f = now.end.timeIntervalSince(now.start) > 0 ? Date().timeIntervalSince(now.start) / now.end.timeIntervalSince(now.start) : 0
                                ProgressView(value: min(max(f, 0), 1)).tint(Theme.accent).frame(maxWidth: 260)
                            }
                        }
                        .layoutPriority(-1)
                        if let idx = model.epg.firstIndex(of: now), idx + 1 < model.epg.count {
                            let nx = model.epg[idx + 1]
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("Next").font(.caption2).foregroundStyle(.white.opacity(0.6))
                                Text(nx.title).font(.caption).lineLimit(1)
                            }
                            .layoutPriority(-1)
                        }
                    }
                    Spacer()
                    engineBadge
                }
            } else {
                HStack(spacing: 12) {
                    Text((model.scrubbing ? model.scrubTime : model.time).clock).font(.caption.monospacedDigit())
                    Slider(value: Binding(
                        get: { model.scrubbing ? model.scrubTime : model.time },
                        set: { model.scrubTime = $0 }),
                           in: 0...max(model.duration, 1),
                           onEditingChanged: { editing in
                               if editing { model.scrubTime = model.time; model.scrubbing = true; hideTask?.cancel() }
                               else { model.seek(to: model.scrubTime); model.scrubbing = false; scheduleHide() }
                           })
                    // Tap to switch between time left and total length (Settings: "Show remaining time").
                    Text(showRemaining ? "-" + max(model.duration - model.time, 0).clock : model.duration.clock)
                        .font(.caption.monospacedDigit())
                        .onTapGesture { showRemaining.toggle() }
                }
                HStack(spacing: 16) {
                    Menu {
                        ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { r in
                            Button { model.setRate(Float(r)) } label: {
                                if Float(r) == model.rate { Label(String(format: "%.2gx", r), systemImage: "checkmark") }
                                else { Text(String(format: "%.2gx", r)) }
                            }
                        }
                    } label: { Label(String(format: "%.2gx", model.rate), systemImage: "speedometer").font(.caption) }
                    if model.duration > 0 {
                        Text("Ends at " + Date().addingTimeInterval(max(model.duration - model.time, 0) / Double(max(model.rate, 0.1)))
                            .formatted(date: .omitted, time: .shortened))
                            .font(.caption).foregroundStyle(.white.opacity(0.75))
                    }
                    if let r = model.resumedFrom, r > 0 {
                        Button { model.startOverNow() } label: { Label("Start over", systemImage: "backward.end").font(.caption) }
                    }
                    if model.item.type == .series, model.canNext {
                        Button { model.next() } label: { Label("Next episode", systemImage: "forward.end").font(.caption) }
                    }
                    Spacer()
                    engineBadge
                }
            }
        }
        .foregroundStyle(.white)
    }

    private var engineBadge: some View {
        Text(model.engineKind.rawValue).font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.white.opacity(0.5)))
            .foregroundStyle(.white.opacity(0.7))
    }

    // MARK: Actions

    private func close() {
        if owns { session.player = nil } else { onClose?() }
    }

    private func showControls() {
        withAnimation { controlsVisible = true }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if Task.isCancelled || model.scrubbing { return }
            if model.phase == .playing { withAnimation { controlsVisible = false } }
        }
    }

    private func toggleRotationLock() {
        rotationLocked.toggle()
        if rotationLocked {
            Orientation.apply(Orientation.currentMask)
            model.showToast("Rotation locked")
        } else {
            Orientation.apply(.allButUpsideDown)
            model.showToast("Auto-rotate")
        }
    }

    private func startPiP() {
        guard let apple = model.engine as? AppleEngine else { return }
        if model.pipController == nil {
            model.pipController = AVPictureInPictureController(playerLayer: apple.playerLayer)
            model.pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        }
        // The controller needs a moment to become possible after creation.
        Task {
            for _ in 0..<10 {
                if model.pipController?.isPictureInPicturePossible == true { model.pipController?.startPictureInPicture(); return }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            model.showToast("Picture in picture isn't available for this stream")
        }
    }
}
