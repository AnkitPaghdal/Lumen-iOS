import SwiftUI
import AVFoundation

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// The player changes this to lock or free rotation.
    static var orientationLock: UIInterfaceOrientationMask = .allButUpsideDown

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        URLCache.shared = URLCache(memoryCapacity: 64 << 20, diskCapacity: 300 << 20)
        return true
    }
}

@main
struct LumenApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject var profiles = ProfileStore()
    @StateObject var session = Session()
    @StateObject var progress = ProgressStore()
    @StateObject var favorites = FavoritesStore()
    @StateObject var license = LicenseManager()
    @StateObject var adult = AdultLock.shared

    var body: some Scene {
        WindowGroup {
            // Trial, activation and consent come first; managed from the Lumen portal by the owner and resellers.
            LicenseGate { RootView() }
                .environmentObject(license)
                .environmentObject(adult)
                .environmentObject(profiles)
                .environmentObject(session)
                .environmentObject(progress)
                .environmentObject(favorites)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var store: ProfileStore
    @State var launchDone = false
    @State var showLicense = false

    var body: some View {
        Group {
            if session.provider != nil {
                if session.libraryReady { MainTabView() } else { LibraryCheckView() }
            } else if !launchDone {
                LaunchView(name: store.profiles.first { $0.id.uuidString == store.lastProfileId }?.name)
            } else {
                ProfilesView()
                    .safeAreaInset(edge: .bottom) {
                        Button { showLicense = true } label: {
                            Label("Licence, privacy and terms", systemImage: "checkmark.shield").font(.footnote)
                        }
                        .padding(.bottom, 6)
                    }
                    .sheet(isPresented: $showLicense) { LicenseInfoSheet() }
            }
        }
        .task {
            // Reopen the profile used last time, so the profile list only shows when asked for.
            guard !launchDone else { return }
            if let p = store.profiles.first(where: { $0.id.uuidString == store.lastProfileId }) {
                _ = await session.connect(p, secret: store.secret(for: p))
            }
            launchDone = true
        }
        .fullScreenCover(item: $session.player) { req in
            PlayerScreen(request: req)
        }
    }
}

struct LaunchView: View {
    let name: String?
    var body: some View {
        VStack(spacing: 14) {
            OnyxWordmark(size: 52)
            if let name { Text("Opening \(name)…").foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
    }
}

/// Shown after connecting: asks the server for every section at once and shows what came back.
struct LibraryCheckView: View {
    @EnvironmentObject var session: Session
    @State var showSkip = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer()
            Text(session.profile?.name ?? "Loading").font(.largeTitle.bold())
            Text("Checking what your provider offers…").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(session.steps) { step in
                    HStack(spacing: 12) {
                        icon(step.state).frame(width: 24)
                        Text(step.title)
                        Spacer()
                        Text(detail(step.state)).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .padding()
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            Spacer()
            if showSkip {
                Button("Continue without waiting") { session.libraryReady = true }
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(24)
        .background(Theme.bg.ignoresSafeArea())
        .task {
            Task { try? await Task.sleep(nanoseconds: 5_000_000_000); showSkip = true }
            await session.prepareLibrary()
        }
    }

    @ViewBuilder private func icon(_ s: LibraryStep.State) -> some View {
        switch s {
        case .loading: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .empty: Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func detail(_ s: LibraryStep.State) -> String {
        switch s {
        case .loading: return ""
        case .ok(let n): return "\(n)"
        case .empty: return "none on this server"
        case .failed(let m): return m
        }
    }
}

/// Onyx TV look (matches the LG and Android Onyx apps): pure black, graphite surfaces, Onyx Gold.
enum Theme {
    static let accent = Color(red: 0xE6 / 255, green: 0xA8 / 255, blue: 0x17 / 255)      // Onyx Gold #E6A817
    static let accent2 = Color(red: 0xF6 / 255, green: 0xC3 / 255, blue: 0x43 / 255)     // strong gold #F6C343
    static let ink = Color(red: 0x0A / 255, green: 0x0A / 255, blue: 0x0D / 255)         // text on gold
    static let bg = Color.black
    static let surface = Color(red: 0x14 / 255, green: 0x16 / 255, blue: 0x1D / 255)
    static let card = Color(red: 0x1C / 255, green: 0x1F / 255, blue: 0x29 / 255)
    static let muted = Color(red: 0x98 / 255, green: 0x98 / 255, blue: 0xA6 / 255)
    /// Solid gold (no colour gradients in the Onyx look); kept as a style for older call sites.
    static let gradient = LinearGradient(colors: [accent, accent], startPoint: .top, endPoint: .bottom)
}

/// "ONYX" white + "TV" gold.
struct OnyxWordmark: View {
    var size: CGFloat = 44
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: size * 0.18) {
            Text("ONYX").foregroundStyle(.white)
            Text("TV").foregroundStyle(Theme.accent)
        }
        .font(.system(size: size, weight: .black))
        .accessibilityLabel("Onyx TV")
    }
}

/// Gold button with dark ink text, like the Android/LG Onyx apps.
struct OnyxButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> OnyxButtonLabel {
        OnyxButtonLabel(label: configuration.label, pressed: configuration.isPressed)
    }
}

struct OnyxButtonLabel: View {
    let label: ButtonStyleConfiguration.Label
    let pressed: Bool
    @Environment(\.isEnabled) var enabled
    var body: some View {
        let fill: Color = enabled ? (pressed ? Theme.accent2 : Theme.accent) : Theme.accent.opacity(0.35)
        return label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension ButtonStyle where Self == OnyxButtonStyle {
    static var onyx: OnyxButtonStyle { OnyxButtonStyle() }
}
