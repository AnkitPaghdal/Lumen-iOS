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

    var body: some Scene {
        WindowGroup {
            RootView()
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

    var body: some View {
        Group {
            if session.provider != nil {
                MainTabView()
            } else {
                ProfilesView()
            }
        }
        .fullScreenCover(item: $session.player) { req in
            PlayerScreen(request: req)
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.98, green: 0.36, blue: 0.29)
    static let accent2 = Color(red: 0.55, green: 0.36, blue: 0.98)
    static let bg = Color(red: 0.05, green: 0.05, blue: 0.08)
    static let card = Color(white: 0.12)
    static let gradient = LinearGradient(colors: [accent, accent2], startPoint: .topLeading, endPoint: .bottomTrailing)
}
