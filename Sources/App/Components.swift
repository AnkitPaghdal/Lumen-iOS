import SwiftUI
import UIKit

// MARK: - Image loading with memory cache

final class ImageCache {
    static let shared = ImageCache()
    let cache = NSCache<NSURL, UIImage>()
    init() { cache.countLimit = 600 }
}

@MainActor
final class ImageLoader: ObservableObject {
    @Published var image: UIImage?
    private var task: Task<Void, Never>?
    private var current: URL?

    func load(_ url: URL?) {
        guard url != current else { return }
        current = url
        task?.cancel()
        guard let url else { image = nil; return }
        if let img = ImageCache.shared.cache.object(forKey: url as NSURL) { image = img; return }
        image = nil
        task = Task {
            var req = URLRequest(url: url)
            req.cachePolicy = .returnCacheDataElseLoad
            // Portal posters (Stalker) need the session cookie, user agent and token.
            for (k, v) in ImageHeaders.headers(for: url) { req.setValue(v, forHTTPHeaderField: k) }
            guard let (data, _) = try? await ImageHeaders.session.data(for: req), !Task.isCancelled else { return }
            let img = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let i = UIImage(data: data) else { return nil }
                // Downscale big posters so long lists stay smooth.
                let maxSide: CGFloat = 600
                let s = max(i.size.width, i.size.height)
                guard s > maxSide else { return i }
                let scale = maxSide / s
                let size = CGSize(width: i.size.width * scale, height: i.size.height * scale)
                return UIGraphicsImageRenderer(size: size).image { _ in i.draw(in: CGRect(origin: .zero, size: size)) }
            }.value
            guard let img, !Task.isCancelled else { return }
            ImageCache.shared.cache.setObject(img, forKey: url as NSURL)
            self.image = img
        }
    }
}

struct RemoteImage<Placeholder: View>: View {
    let url: URL?
    var contentMode: ContentMode = .fill
    @ViewBuilder var placeholder: () -> Placeholder
    @StateObject var loader = ImageLoader()

    var body: some View {
        ZStack {
            if let img = loader.image {
                Image(uiImage: img).resizable().aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .onAppear { loader.load(url) }
        .onChange(of: url) { loader.load($0) }
    }
}

// MARK: - Cards

/// A full-width picture of fixed height. The image is laid over a fixed frame so a wide
/// poster can never push the page wider than the screen.
struct Backdrop: View {
    let url: URL?
    let height: CGFloat
    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .overlay(RemoteImage(url: url) { Theme.card })
            .clipped()
    }
}

struct PosterCard: View {
    let title: String
    let url: URL?
    var progress: Double? = nil
    var rating: Double? = nil
    var width: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                Rectangle().fill(Theme.card)
                    .overlay(
                        RemoteImage(url: url) {
                            Text(title).font(.caption.bold()).multilineTextAlignment(.center)
                                .foregroundStyle(.secondary).padding(8)
                        }
                    )
                    .clipped()
                if let progress, progress > 0 {
                    GeometryReader { g in
                        VStack { Spacer()
                            ZStack(alignment: .leading) {
                                Rectangle().fill(.black.opacity(0.6)).frame(height: 4)
                                Rectangle().fill(Theme.accent).frame(width: g.size.width * progress, height: 4)
                            }
                        }
                    }
                }
                if let rating, rating > 0 {
                    VStack { HStack { Spacer()
                        Text(String(format: "★ %.1f", rating)).font(.caption2.bold())
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            .background(.black.opacity(0.65), in: Capsule())
                            .padding(5)
                    }; Spacer() }
                }
            }
            .aspectRatio(2/3, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            Text(title).font(.caption).lineLimit(2).foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: width)
        .contentShape(Rectangle())
    }
}

struct ChannelLogo: View {
    let url: URL?
    let name: String
    var size: CGFloat = 44
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.card)
            .overlay(
                RemoteImage(url: url, contentMode: .fit) {
                    Text(String(name.prefix(2)).uppercased()).font(.caption.bold()).foregroundStyle(.secondary)
                }.padding(4)
            )
            .frame(width: size * 1.4, height: size)
    }
}

struct ErrorStateView: View {
    let message: String
    var retry: (() -> Void)?
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(Theme.accent)
            Text(message).multilineTextAlignment(.center).foregroundStyle(.secondary)
            if let retry { Button("Try again", action: retry).buttonStyle(.borderedProminent) }
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct EmptyStateView: View {
    let icon: String
    let text: String
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.secondary)
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LoadingView: View {
    var text = "Loading…"
    var body: some View {
        VStack(spacing: 12) { ProgressView(); Text(text).font(.footnote).foregroundStyle(.secondary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct SectionHeader: View {
    let title: String
    var body: some View {
        Text(title).font(.title3.bold()).padding(.horizontal).frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension Double {
    var clock: String {
        guard isFinite, self >= 0 else { return "--:--" }
        let s = Int(self)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}
