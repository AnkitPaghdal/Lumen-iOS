import SwiftUI
import Combine

// MARK: - Category list (grouped)

struct CategoryGroup: Identifiable {
    var id: String { name }
    var name: String
    var categories: [MediaCategory]
}

/// "ENGLISH | USA" and "ENGLISH | UK" go under one "ENGLISH" group.
func groupCategories(_ cats: [MediaCategory]) -> [CategoryGroup] {
    var order: [String] = []
    var map: [String: [MediaCategory]] = [:]
    for c in cats {
        let parts = c.name.split(separator: "|", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        let key = parts.count == 2 && !parts[0].isEmpty ? parts[0] : c.name
        if map[key] == nil { order.append(key) }
        map[key, default: []].append(c)
    }
    return order.map { CategoryGroup(name: $0, categories: map[$0]!) }
}

struct LiveRoute: Hashable {
    var id: String       // "__all", "__fav" or category id
    var title: String
}

struct LiveView: View {
    @EnvironmentObject var session: Session
    @StateObject var cats = Loader<[MediaCategory]>()
    @StateObject var chans = Loader<[LiveChannel]>()
    @State var expanded: Set<String> = []
    @State var query = ""

    var body: some View {
        NavigationStack {
            Group {
                if let list = cats.value {
                    content(list)
                } else if let err = cats.error {
                    ErrorStateView(message: err) { Task { await load(true) } }
                } else {
                    LoadingView(text: "Loading categories…")
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Live TV")
            .searchable(text: $query, prompt: "Search categories or channels")
            .navigationDestination(for: LiveRoute.self) { ChannelListView(route: $0) }
            .onChange(of: query) { q in if q.count >= 2 { Task { await loadAllChannelsForSearch() } } }
            .task { await load(false) }
            .refreshable { await load(true) }
        }
    }

    private func count(_ catId: String) -> Int {
        (chans.value ?? []).reduce(0) { $0 + ($1.categoryId == catId ? 1 : 0) }
    }

    @ViewBuilder private func content(_ list: [MediaCategory]) -> some View {
        let groups = groupCategories(list)
        List {
            if query.isEmpty {
                Section {
                    NavigationLink(value: LiveRoute(id: "__all", title: "All channels")) {
                        rowLabel("All channels", icon: "square.grid.2x2", count: chans.value?.count)
                    }
                    NavigationLink(value: LiveRoute(id: "__fav", title: "Favourites")) {
                        rowLabel("Favourites", icon: "heart.fill", count: nil)
                    }
                }
                Section("\(list.count) categories") {
                    ForEach(groups) { g in
                        if g.categories.count == 1 {
                            let c = g.categories[0]
                            NavigationLink(value: LiveRoute(id: c.id, title: c.name)) {
                                rowLabel(c.name, icon: "tv", count: count(c.id))
                            }
                        } else {
                            DisclosureGroup(isExpanded: Binding(
                                get: { expanded.contains(g.name) },
                                set: { if $0 { expanded.insert(g.name) } else { expanded.remove(g.name) } })) {
                                ForEach(g.categories) { c in
                                    NavigationLink(value: LiveRoute(id: c.id, title: c.name)) {
                                        rowLabel(c.name, icon: nil, count: count(c.id))
                                    }
                                }
                            } label: {
                                rowLabel(g.name, icon: "folder", count: g.categories.count)
                            }
                        }
                    }
                }
            } else {
                let cs = list.filter { $0.name.localizedCaseInsensitiveContains(query) }
                if !cs.isEmpty {
                    Section("Categories") {
                        ForEach(cs) { c in
                            NavigationLink(value: LiveRoute(id: c.id, title: c.name)) { rowLabel(c.name, icon: "tv", count: count(c.id)) }
                        }
                    }
                }
                let hits = Array((chans.value ?? []).filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(60))
                if !hits.isEmpty {
                    Section("Channels") {
                        NavigationLink(value: LiveRoute(id: "__search:" + query, title: "“\(query)”")) {
                            rowLabel("Show \(hits.count)\(hits.count == 60 ? "+" : "") matching channels", icon: "magnifyingglass", count: nil)
                        }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
    }

    private func rowLabel(_ title: String, icon: String?, count: Int?) -> some View {
        HStack(spacing: 12) {
            if let icon { Image(systemName: icon).foregroundStyle(Theme.accent).frame(width: 24) }
            Text(title).font(.body.weight(.semibold)).lineLimit(1)
            Spacer()
            if let count, count > 0 {
                Text("\(count)").font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Theme.accent, in: Capsule()).foregroundStyle(Theme.ink)
            }
        }
    }

    private func load(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await cats.load(cache: session.cacheKey("live-cats"), force: force) { try await prov.liveCategories() }
        // All channels are only needed for counts and channel search; use the saved copy if there is one
        // instead of downloading every channel up front (slow on big Stalker portals).
        if chans.value == nil, let key = session.cacheKey("live-chans") {
            chans.value = Disk.load("cache-\(key).json", as: [LiveChannel].self)
        }
    }

    private func loadAllChannelsForSearch() async {
        guard chans.value == nil, let prov = session.provider else { return }
        await chans.load(cache: session.cacheKey("live-chans")) { try await prov.liveChannels(category: nil) }
    }
}

// MARK: - Channel list with preview player

@MainActor
final class LivePlayerHolder: ObservableObject {
    @Published var model: PlayerModel?
    @Published var playingIndex: Int?
    private var bag: AnyCancellable?

    func play(_ items: [PlayItem], at i: Int, session: Session, progress: ProgressStore) {
        if let m = model, m.items.count == items.count, zip(m.items, items).allSatisfy({ $0.id == $1.id }) {
            m.open(i)
            return
        }
        model?.shutdown()
        let m = PlayerModel(request: PlayerRequest(items: items, index: i))
        bag = m.$index.sink { [weak self] in self?.playingIndex = $0 }
        model = m
        m.start(session: session, progress: progress)
    }

    func stop() {
        model?.shutdown()
        model = nil
        playingIndex = nil
        bag = nil
    }
}

struct ChannelListView: View {
    let route: LiveRoute
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @EnvironmentObject var favorites: FavoritesStore
    @StateObject var loader = Loader<[LiveChannel]>()
    @StateObject var holder = LivePlayerHolder()
    @State var items: [PlayItem] = []
    @State var fullscreen = false
    @State var query = ""
    @State var catchupFor: LiveChannel?

    private var channels: [LiveChannel] { loader.value ?? [] }

    var body: some View {
        AdultGate(name: route.title) { channelScreen }
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.inline)
    }

    private var channelScreen: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            Group {
                if landscape {
                    HStack(spacing: 0) {
                        list.frame(width: geo.size.width * 0.5)
                        VStack(spacing: 0) {
                            preview
                            Spacer(minLength: 0)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        preview
                        list
                    }
                }
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .searchable(text: $query, prompt: "Search \(route.title)")
        .task { await load(false) }
        .onDisappear { if !fullscreen { holder.stop() } }
        // One video view for both sizes: it sits over the preview slot and grows to full screen,
        // so the picture never has to move between screens (no black preview, no slide-up).
        .overlayPreferenceValue(PreviewSlotKey.self) { anchor in
            if let m = holder.model {
                LiveVideoLayer(model: m, slot: anchor, fullscreen: fullscreen,
                               open: { setFullscreen(true) }, close: { setFullscreen(false) })
            }
        }
        .toolbar(fullscreen ? .hidden : .visible, for: .navigationBar)
        .toolbar(fullscreen ? .hidden : .visible, for: .tabBar)
        .statusBarHidden(fullscreen)
        .sheet(item: $catchupFor) { c in CatchupSheet(channel: c, beforePlay: { holder.stop() }) }
    }

    private func setFullscreen(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.3)) { fullscreen = on }
    }

    @ViewBuilder private var preview: some View {
        if let m = holder.model {
            PreviewPanel(model: m)
        }
    }

    private var filtered: [IndexedChannel] {
        let all = channels.enumerated().map { IndexedChannel(index: $0.offset, channel: $0.element) }
        guard !query.isEmpty else { return all }
        return all.filter { $0.channel.name.localizedCaseInsensitiveContains(query) }
    }

    @ViewBuilder private var list: some View {
        if loader.value == nil, let err = loader.error {
            ErrorStateView(message: err) { Task { await load(true) } }
        } else if loader.value == nil {
            LoadingView(text: "Loading channels…")
        } else if channels.isEmpty {
            EmptyStateView(icon: route.id == "__fav" ? "heart" : "tv",
                           text: route.id == "__fav" ? "Long-press a channel or tap ♡ to add favourites." : "No channels here.")
        } else {
            ScrollViewReader { proxy in
                List {
                    ForEach(filtered) { row in
                        let i = row.index, c = row.channel
                        LiveChannelRow(channel: c,
                                       playing: holder.playingIndex == i,
                                       favorite: favorites.isFavorite(c, profile: session.profile?.id ?? UUID()),
                                       toggleFavorite: { if let pid = session.profile?.id { favorites.toggle(c, profile: pid) } },
                                       catchup: session.provider is XtreamProvider ? { catchupFor = c } : nil)
                            .id(c.id)
                            .contentShape(Rectangle())
                            .onTapGesture { tap(i) }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    }
                }
                .listStyle(.plain)
                .onChange(of: holder.playingIndex) { idx in
                    if let idx, idx < channels.count { withAnimation { proxy.scrollTo(channels[idx].id) } }
                }
            }
        }
    }

    private func tap(_ i: Int) {
        if items.count != channels.count { items = channels.map { session.item(live: $0) } }
        guard i < items.count else { return }
        if holder.playingIndex == i, holder.model != nil {
            setFullscreen(true)
        } else {
            holder.play(items, at: i, session: session, progress: progress)
        }
    }

    private func load(_ force: Bool) async {
        guard let prov = session.provider, let pid = session.profile?.id else { return }
        let id = route.id
        func pick(_ all: [LiveChannel]) -> [LiveChannel] {
            if id == "__all" { return all }
            if id.hasPrefix("__search:") {
                let q = String(id.dropFirst(9))
                return all.filter { $0.name.localizedCaseInsensitiveContains(q) }
            }
            return all.filter { $0.categoryId == id }
        }
        if id == "__fav" {
            loader.value = favorites.channels[pid] ?? []
        } else if id == "__all" || id.hasPrefix("__search:") {
            let file = session.cacheKey("live-chans").map { "cache-\($0).json" }
            if loader.value == nil, let file, let cached = Disk.load(file, as: [LiveChannel].self) {
                loader.value = pick(cached)
                items = channels.map { session.item(live: $0) }
            }
            do {
                let fresh = try await prov.liveChannels(category: nil)
                if let file { Disk.save(fresh, file) }
                loader.value = pick(fresh)
            } catch {
                if loader.value == nil { loader.error = error.localizedDescription }
            }
        } else {
            // Just this category: quick even on big portals, and saved for next time.
            await loader.load(cache: session.cacheKey("live-cat-\(id)"), force: force) {
                try await prov.liveChannels(category: id)
            }
        }
        items = channels.map { session.item(live: $0) }
    }
}

struct IndexedChannel: Identifiable {
    let index: Int
    let channel: LiveChannel
    var id: String { channel.id }
}

/// Compact row used by search.
struct ChannelRow: View {
    let channel: LiveChannel
    let isFavorite: Bool
    var body: some View {
        HStack(spacing: 12) {
            ChannelLogo(url: channel.logo, name: channel.name)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.name).font(.body.weight(.medium)).lineLimit(1)
                if let n = channel.number { Text("\(n)").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if isFavorite { Image(systemName: "heart.fill").foregroundStyle(Theme.accent).font(.caption) }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

struct LiveChannelRow: View {
    let channel: LiveChannel
    let playing: Bool
    let favorite: Bool
    let toggleFavorite: () -> Void
    /// Xtream catch-up (past programmes), shown when the channel has an archive.
    var catchup: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 12) {
            Text(channel.number.map { "\($0)" } ?? "–")
                .font(.subheadline.bold().monospacedDigit())
                .foregroundStyle(.black)
                .frame(width: 52, height: 30)
                .background(.white, in: RoundedRectangle(cornerRadius: 6))
            ChannelLogo(url: channel.logo, name: channel.name, size: 36)
            Text(channel.name).font(.body.weight(.semibold)).lineLimit(1)
                .foregroundStyle(playing ? Theme.ink : .white)
            Spacer(minLength: 4)
            if let catchup, channel.hasArchive {
                Button(action: catchup) {
                    Image(systemName: "clock.arrow.circlepath").font(.body)
                        .foregroundStyle(playing ? Theme.ink : Theme.accent)
                }.buttonStyle(.plain)
            }
            if playing { Image(systemName: "play.fill").foregroundStyle(Theme.ink) }
            Button(action: toggleFavorite) {
                Image(systemName: favorite ? "heart.fill" : "heart")
                    .foregroundStyle(playing ? Theme.ink : (favorite ? Theme.accent : .white.opacity(0.8)))
                    .font(.title3)
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(playing ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contextMenu {
            Button(action: toggleFavorite) {
                favorite ? Label("Remove from favourites", systemImage: "heart.slash") : Label("Add to favourites", systemImage: "heart")
            }
            if let catchup, channel.hasArchive {
                Button(action: catchup) { Label("Watch catch-up", systemImage: "clock.arrow.circlepath") }
            }
        }
    }
}

struct PreviewSlotKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = nextValue() ?? value }
}

/// The space above the list where the preview video sits, plus the channel's guide line.
struct PreviewPanel: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear
                .aspectRatio(16/9, contentMode: .fit)
                .anchorPreference(key: PreviewSlotKey.self, value: .bounds) { $0 }

            VStack(alignment: .leading, spacing: 3) {
                Text(model.item.title).font(.headline).lineLimit(1)
                if let now = model.epg.first(where: { $0.isNow }) ?? model.epg.first {
                    Text("\(now.start.formatted(date: .omitted, time: .shortened))  \(now.title)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    if let i = model.epg.firstIndex(of: now), i + 1 < model.epg.count {
                        let nx = model.epg[i + 1]
                        Text("Next \(nx.start.formatted(date: .omitted, time: .shortened))  \(nx.title)")
                            .font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                    }
                } else {
                    Text("No guide for this channel").font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

/// Draws the live video once, either over the preview slot or full screen, with the right controls on top.
struct LiveVideoLayer: View {
    @ObservedObject var model: PlayerModel
    let slot: Anchor<CGRect>?
    let fullscreen: Bool
    let open: () -> Void
    let close: () -> Void

    var body: some View {
        GeometryReader { geo in
            let r = fullscreen ? CGRect(origin: .zero, size: geo.size) : (slot.map { geo[$0] } ?? .zero)
            ZStack(alignment: .topLeading) {
                if fullscreen { Color.black }
                EngineSurface(engineView: model.engine?.view, version: model.engineVersion)
                    .frame(width: r.width, height: r.height)
                    .clipShape(RoundedRectangle(cornerRadius: fullscreen ? 0 : 12, style: .continuous))
                    .offset(x: r.minX, y: r.minY)
                    .allowsHitTesting(false)
                if fullscreen {
                    PlayerScreen(model: model, onClose: close)
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if r.width > 0 {
                    previewChrome
                        .frame(width: r.width, height: r.height)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: open)
                        .offset(x: r.minX, y: r.minY)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .ignoresSafeArea(edges: fullscreen ? .all : [])
    }

    private var previewChrome: some View {
        ZStack {
            if case .failed(let msg) = model.phase {
                Color.black.opacity(0.6)
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.accent)
                    Text(msg).font(.caption).multilineTextAlignment(.center).foregroundStyle(.white).padding(.horizontal)
                    Button("Try again") { model.retry() }.buttonStyle(.onyx).controlSize(.small)
                }
            }
            VStack {
                HStack {
                    Spacer()
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.footnote.bold()).padding(8)
                        .background(.black.opacity(0.55), in: Circle())
                }
                Spacer()
                HStack {
                    if model.currentLiveDelay >= 1 {
                        Button { model.goLive() } label: {
                            Text("GO LIVE").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.white.opacity(0.25), in: RoundedRectangle(cornerRadius: 3))
                        }.buttonStyle(.plain)
                    } else {
                        Text("LIVE").font(.caption2.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.red, in: RoundedRectangle(cornerRadius: 3))
                    }
                    Text(model.engineKind.rawValue).font(.caption2.bold()).foregroundStyle(.white.opacity(0.7))
                    Spacer()
                    Button { model.togglePlay() } label: {
                        Image(systemName: model.userPaused ? "play.fill" : "pause.fill")
                            .font(.footnote.bold()).padding(8)
                            .background(.black.opacity(0.55), in: Circle())
                    }.buttonStyle(.plain)
                }
            }
            .foregroundStyle(.white)
            .padding(8)
        }
    }
}
