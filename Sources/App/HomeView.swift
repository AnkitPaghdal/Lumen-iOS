import SwiftUI

struct MainTabView: View {
    @EnvironmentObject var session: Session

    var body: some View {
        // Tabs follow the profile type: Stalker portals have Live TV and one VOD section.
        let stalker = session.profile?.kind == .stalker
        TabView {
            HomeView().tabItem { Label("Home", systemImage: "house.fill") }
            LiveView().tabItem { Label("Live TV", systemImage: "tv") }
            if stalker {
                VODView().tabItem { Label("VOD", systemImage: "play.rectangle.on.rectangle") }
            } else {
                MoviesView().tabItem { Label("Movies", systemImage: "film") }
                SeriesView().tabItem { Label("Series", systemImage: "rectangle.stack") }
            }
            SearchTab().tabItem { Label("Search", systemImage: "magnifyingglass") }
            if stalker {
                SettingsView(inTab: true).tabItem { Label("More", systemImage: "ellipsis.circle") }
            }
        }
        // A new profile starts from fresh tabs, never on top of the old screens.
        .id(session.profile?.id)
        .task { session.checkResumeOffer() }
        .alert("Continue watching?", isPresented: Binding(
            get: { session.resumeOffer != nil },
            set: { if !$0 { session.resumeOffer = nil } }),
               presenting: session.resumeOffer) { lp in
            Button("Play") { session.resume(lp) }
            Button("Not now", role: .cancel) { session.resumeOffer = nil }
        } message: { lp in
            Text(lp.subtitle.map { "\(lp.title) · \($0)" } ?? lp.title)
        }
    }
}

struct HomeData: Codable {
    var hero: VodItem?
    var newMovies: [VodItem] = []
    var topMovies: [VodItem] = []
    var newSeries: [SeriesItem] = []

    static func build(movies m: [VodItem], shows s: [SeriesItem]) -> HomeData {
        var d = HomeData()
        let m = m.filter { $0.isSeries != true }   // Stalker show folders are listed under series
        d.newMovies = Array(m.sorted { ($0.added ?? .distantPast) > ($1.added ?? .distantPast) }.prefix(20))
        d.topMovies = Array(m.filter { ($0.rating ?? 0) > 0 }.sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }.prefix(20))
        d.newSeries = Array(s.sorted { ($0.added ?? .distantPast) > ($1.added ?? .distantPast) }.prefix(20))
        d.hero = (d.newMovies.prefix(8).filter { $0.poster != nil }).randomElement() ?? d.newMovies.first
        return d
    }
}

struct HomeView: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @EnvironmentObject var favorites: FavoritesStore
    @StateObject var loader = Loader<HomeData>()
    @State var showSearch = false
    @State var showSettings = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 22) {
                    if let data = loader.value {
                        if let hero = data.hero { HeroView(item: hero) }
                        continueRow
                        favoritesRow
                        movieRow("Newly added", data.newMovies)
                        movieRow("Top rated", data.topMovies)
                        seriesRow("New series", data.newSeries)
                        if data.hero == nil && data.newMovies.isEmpty && data.newSeries.isEmpty {
                            EmptyStateView(icon: "tv", text: "This provider has no movies or series. Open Live TV to watch channels.")
                                .frame(height: 260)
                        }
                    } else if let err = loader.error {
                        ErrorStateView(message: err) { reload(force: true) }.frame(height: 400)
                    } else {
                        LoadingView().frame(height: 400)
                    }
                }
                .padding(.bottom, 30)
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(session.profile?.name ?? "Home")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Text("Lumen").font(.title2.weight(.black)).foregroundStyle(Theme.gradient)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape.fill") }
                }
            }
            .refreshable { await load(force: true) }
            .task { await load(force: false) }
            .sheet(isPresented: $showSearch) { SearchView() }
            .sheet(isPresented: $showSettings) { SettingsView() }
            .navigationDestination(for: VodItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: SeriesItem.self) { SeriesDetailView(series: $0) }
        }
    }

    private func reload(force: Bool) { Task { await load(force: force) } }

    private func load(force: Bool) async {
        guard let prov = session.provider else { return }
        await loader.load(cache: session.cacheKey("home"), force: force) {
            async let movies = (try? await prov.vodItems(category: nil)) ?? []
            async let shows = (try? await prov.series(category: nil)) ?? []
            let m = await movies, s = await shows
            return HomeData.build(movies: m, shows: s)
        }
    }

    @ViewBuilder private var continueRow: some View {
        let list = session.profile.map { progress.continueWatching(profile: $0.id) } ?? []
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Continue watching")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(list) { e in
                            Button { resume(e) } label: {
                                PosterCard(title: e.subtitle.map { "\(e.title) · \($0)" } ?? e.title, url: e.artwork, progress: e.fraction, width: 118)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) { progress.remove(e.key) } label: { Label("Remove from row", systemImage: "xmark") }
                            }
                        }
                    }.padding(.horizontal)
                }
            }
        }
    }

    private func resume(_ e: ContinueEntry) {
        if let v = e.vod { session.play([session.item(vod: v)], at: 0) }
        else if let ep = e.episode, let s = e.series { session.play([session.item(episode: ep, series: s)], at: 0) }
    }

    @ViewBuilder private var favoritesRow: some View {
        let favs = session.profile.flatMap { favorites.channels[$0.id] } ?? []
        if !favs.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: "Favourite channels")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(Array(favs.enumerated()), id: \.element.id) { i, c in
                            Button { session.play(favs.map { session.item(live: $0) }, at: i) } label: {
                                VStack(spacing: 6) {
                                    ChannelLogo(url: c.logo, name: c.name, size: 56)
                                    Text(c.name).font(.caption2).lineLimit(1).frame(width: 84)
                                }
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
            }
        }
    }

    @ViewBuilder private func movieRow(_ title: String, _ items: [VodItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: title)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { v in
                            NavigationLink(value: v) { PosterCard(title: v.name, url: v.poster, rating: v.rating, width: 118) }
                                .buttonStyle(.plain)
                                .contextMenu {
                                    Button { session.play([session.item(vod: v)], at: 0) } label: { Label("Play", systemImage: "play.fill") }
                                }
                        }
                    }.padding(.horizontal)
                }
            }
        }
    }

    @ViewBuilder private func seriesRow(_ title: String, _ items: [SeriesItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                SectionHeader(title: title)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(items) { s in
                            NavigationLink(value: s) { PosterCard(title: s.name, url: s.poster, rating: s.rating, width: 118) }
                                .buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
            }
        }
    }
}

struct HeroView: View {
    let item: VodItem
    @EnvironmentObject var session: Session

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Backdrop(url: item.poster, height: 460)
                .overlay(LinearGradient(colors: [.clear, .clear, Theme.bg.opacity(0.85), Theme.bg],
                                        startPoint: .top, endPoint: .bottom))
            VStack(alignment: .leading, spacing: 12) {
                Text(item.name).font(.largeTitle.weight(.heavy)).lineLimit(2).shadow(radius: 6)
                HStack(spacing: 10) {
                    if let y = item.year { Text(y) }
                    if let r = item.rating, r > 0 { Text(String(format: "★ %.1f", r)) }
                }.font(.subheadline).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button { session.play([session.item(vod: item)], at: 0) } label: {
                        Label("Play", systemImage: "play.fill").font(.headline).frame(width: 120, height: 42)
                    }
                    .buttonStyle(.borderedProminent)
                    NavigationLink(value: item) {
                        Label("Details", systemImage: "info.circle").font(.headline).frame(width: 120, height: 42)
                    }.buttonStyle(.bordered)
                }
            }
            .padding()
        }
    }
}
