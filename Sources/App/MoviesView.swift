import SwiftUI

private let allCategory = MediaCategory(id: "__all", name: "All")
private let gridColumns = [GridItem(.adaptive(minimum: 108, maximum: 160), spacing: 12)]

// MARK: - Movies

struct MoviesView: View {
    @EnvironmentObject var session: Session
    @StateObject var cats = Loader<[MediaCategory]>()

    var body: some View {
        NavigationStack {
            CategoryList(loader: cats, icon: "film", movies: true) { await reload($0) }
                .navigationTitle("Movies")
                .navigationDestination(for: MediaCategory.self) { MovieGrid(category: $0) }
                .navigationDestination(for: VodItem.self) { MovieDetailView(item: $0) }
        }
    }

    private func reload(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await cats.load(cache: session.cacheKey("vod-cats"), force: force) { [allCategory] + (try await prov.vodCategories()) }
    }
}

/// Stalker: one VOD list. Show folders (is_series) open the series screen, everything else the movie card.
struct VODView: View {
    @EnvironmentObject var session: Session
    @StateObject var cats = Loader<[MediaCategory]>()

    var body: some View {
        NavigationStack {
            CategoryList(loader: cats, icon: "film", movies: true, both: true) { await reload($0) }
                .navigationTitle("VOD")
                .navigationDestination(for: MediaCategory.self) { MovieGrid(category: $0, mixed: true) }
                .navigationDestination(for: VodItem.self) { MovieDetailView(item: $0) }
                .navigationDestination(for: SeriesItem.self) { SeriesDetailView(series: $0) }
        }
    }

    private func reload(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await cats.load(cache: session.cacheKey("vod-cats"), force: force) { [allCategory] + (try await prov.vodCategories()) }
    }
}

/// Grid or list for movie and series categories, remembered between launches.
struct LayoutToggle: View {
    @AppStorage("gridLayout") var grid = true
    var body: some View {
        Button { grid.toggle() } label: { Image(systemName: grid ? "list.bullet" : "square.grid.2x2") }
            .accessibilityLabel(grid ? "Show as list" : "Show as grid")
    }
}

struct TitleRow: View {
    let title: String
    let url: URL?
    var year: String? = nil
    var rating: Double? = nil
    var progress: Double? = nil
    var isSeries = false

    var body: some View {
        HStack(spacing: 12) {
            PosterCard(title: "", url: url, progress: progress, width: 56)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(2).foregroundStyle(.primary)
                HStack(spacing: 8) {
                    if isSeries { Label("Series", systemImage: "rectangle.stack").labelStyle(.titleAndIcon) }
                    if let year { Text(year) }
                    if let rating, rating > 0 { Text(String(format: "★ %.1f", rating)) }
                }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

struct CategoryList: View {
    @ObservedObject var loader: Loader<[MediaCategory]>
    let icon: String
    let movies: Bool
    var both = false
    let load: (Bool) async -> Void
    @EnvironmentObject var session: Session
    @StateObject var search = TitleSearch()
    @State var query = ""

    var body: some View {
        Group {
            if query.trimmingCharacters(in: .whitespaces).count >= 2 {
                TitleSearchResults(search: search, showMovies: movies || both, showSeries: !movies || both)
            } else if let cats = loader.value {
                List(cats) { c in
                    NavigationLink(value: c) {
                        Label(c.name, systemImage: c.id == "__all" ? "square.grid.2x2" : icon)
                    }
                    .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
            } else if let err = loader.error {
                ErrorStateView(message: err) { Task { await load(true) } }
            } else {
                LoadingView()
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: both ? "Search movies and series" : movies ? "Search all movies" : "Search all series")
        .onChange(of: query) { search.run($0, provider: session.provider, movies: movies || both, series: !movies || both) }
        .task { await load(false) }
        .refreshable { await load(true) }
    }
}

enum SortMode: String, CaseIterable, Identifiable {
    case defaultOrder = "Default", newest = "Newest", rating = "Top rated", name = "A–Z"
    var id: String { rawValue }
}

struct MovieGrid: View {
    let category: MediaCategory
    /// Stalker VOD: movies and show folders together.
    var mixed = false
    @AppStorage("gridLayout") var grid = true
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @StateObject var loader = Loader<[VodItem]>()
    @State var query = ""
    @State var sort: SortMode = .defaultOrder

    private var items: [VodItem] {
        var list = loader.value ?? []
        if !query.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(query) } }
        switch sort {
        case .defaultOrder: break
        case .newest: list.sort { ($0.added ?? .distantPast) > ($1.added ?? .distantPast) }
        case .rating: list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name: list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return list
    }

    var body: some View { AdultGate(name: category.name) { gated } }

    @ViewBuilder private var gated: some View {
        Group {
            if loader.value != nil {
                if items.isEmpty {
                    EmptyStateView(icon: "film", text: query.isEmpty ? (mixed ? "Nothing in this category." : "No movies in this category.") : "No matches.")
                } else {
                    ScrollView {
                        if grid {
                            LazyVGrid(columns: gridColumns, spacing: 16) {
                                ForEach(items) { v in
                                    link(v) {
                                        PosterCard(title: v.name, url: v.poster,
                                                   progress: progress.position(session.progressKey("vod-\(v.id)"))?.fraction,
                                                   rating: v.rating)
                                    }
                                }
                            }
                            .padding()
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(items) { v in
                                    link(v) {
                                        TitleRow(title: v.name, url: v.poster, year: v.year, rating: v.rating,
                                                 progress: progress.position(session.progressKey("vod-\(v.id)"))?.fraction,
                                                 isSeries: v.isSeries == true)
                                    }
                                }
                            }
                            .padding()
                        }
                    }
                }
            } else if let err = loader.error {
                ErrorStateView(message: err) { Task { await load(true) } }
            } else {
                LoadingView(text: mixed ? "Loading…" : "Loading movies…")
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(category.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(category.name)")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                LayoutToggle()
                Menu {
                    Picker("Sort", selection: $sort) { ForEach(SortMode.allCases) { Text($0.rawValue).tag($0) } }
                } label: { Image(systemName: "arrow.up.arrow.down") }
            }
        }
        .task { await load(false) }
        .refreshable { await load(true) }
    }

    /// Show folders open the series screen and never play; movies open their card.
    @ViewBuilder private func link<L: View>(_ v: VodItem, @ViewBuilder label: () -> L) -> some View {
        if v.isSeries == true {
            NavigationLink(value: v.asSeries, label: label).buttonStyle(.plain)
        } else {
            NavigationLink(value: v, label: label)
                .buttonStyle(.plain)
                .contextMenu {
                    Button { session.play([session.item(vod: v)], at: 0) } label: { Label("Play", systemImage: "play.fill") }
                    Button { session.play([session.item(vod: v)], at: 0, startOver: true) } label: { Label("Play from start", systemImage: "backward.end.fill") }
                }
        }
    }

    /// Page 1 shows at once; the rest keeps loading in the background.
    private func load(_ force: Bool) async {
        guard let prov = session.provider else { return }
        let cid = category.id == "__all" ? nil : category.id
        let loader = self.loader
        await loader.load(cache: session.cacheKey("vod-\(cid ?? "all")"), force: force) {
            try await prov.vodItems(category: cid) { first in
                await MainActor.run { if loader.value == nil && !first.isEmpty { loader.value = first } }
            }
        }
    }
}

struct MovieDetailView: View {
    let item: VodItem
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @StateObject var loader = Loader<VodDetail>()

    var body: some View { AdultGate(name: item.name) { gated } }

    @ViewBuilder private var gated: some View {
        let d = loader.value
        let v = d?.item ?? item
        let saved = progress.position(session.progressKey("vod-\(item.id)"))
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ZStack(alignment: .bottomLeading) {
                    Backdrop(url: d?.backdrop ?? v.poster, height: 300)
                        .overlay(LinearGradient(colors: [.clear, Theme.bg], startPoint: .center, endPoint: .bottom))
                    HStack(alignment: .bottom, spacing: 14) {
                        PosterCard(title: "", url: v.poster, width: 100)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(v.name).font(.title2.bold()).lineLimit(3)
                            HStack(spacing: 10) {
                                if let y = v.year { Text(y) }
                                if let r = v.rating, r > 0 { Text(String(format: "★ %.1f", r)) }
                                if let t = d?.durationText { Text(t) }
                            }.font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.padding(.horizontal)
                }

                VStack(spacing: 10) {
                    if let saved, saved.position > 20, saved.fraction < 0.95 {
                        Button { session.play([session.item(vod: v)], at: 0) } label: {
                            Label("Resume from \(saved.position.clock)", systemImage: "play.fill").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.onyx)
                        ProgressView(value: saved.fraction).tint(Theme.accent)
                        Button { session.play([session.item(vod: v)], at: 0, startOver: true) } label: {
                            Label("Start over", systemImage: "backward.end.fill").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.bordered)
                    } else {
                        Button { session.play([session.item(vod: v)], at: 0) } label: {
                            Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity).padding(.vertical, 6)
                        }.buttonStyle(.onyx)
                    }
                }.padding(.horizontal)

                if let plot = d?.plot ?? v.plot, !plot.isEmpty {
                    Text(plot).font(.body).foregroundStyle(.secondary).padding(.horizontal)
                }
                VStack(alignment: .leading, spacing: 6) {
                    meta("Genre", d?.genre)
                    meta("Director", d?.director)
                    meta("Cast", d?.cast)
                }.padding(.horizontal)
                if loader.loading { ProgressView().frame(maxWidth: .infinity) }
            }
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard let prov = session.provider else { return }
            await loader.load { try await prov.vodDetail(item) }
        }
    }

    @ViewBuilder private func meta(_ label: String, _ value: String?) -> some View {
        if let value, !value.isEmpty {
            (Text(label + ": ").bold() + Text(value).foregroundColor(.secondary)).font(.footnote)
        }
    }
}

// MARK: - Series

struct SeriesView: View {
    @EnvironmentObject var session: Session
    @StateObject var cats = Loader<[MediaCategory]>()

    var body: some View {
        NavigationStack {
            CategoryList(loader: cats, icon: "rectangle.stack", movies: false) { await reload($0) }
                .navigationTitle("Series")
                .navigationDestination(for: MediaCategory.self) { SeriesGrid(category: $0) }
                .navigationDestination(for: SeriesItem.self) { SeriesDetailView(series: $0) }
        }
    }

    private func reload(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await cats.load(cache: session.cacheKey("series-cats"), force: force) { [allCategory] + (try await prov.seriesCategories()) }
    }
}

struct SeriesGrid: View {
    let category: MediaCategory
    @AppStorage("gridLayout") var grid = true
    @EnvironmentObject var session: Session
    @StateObject var loader = Loader<[SeriesItem]>()
    @State var query = ""
    @State var sort: SortMode = .defaultOrder

    private var items: [SeriesItem] {
        var list = loader.value ?? []
        if !query.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(query) } }
        switch sort {
        case .defaultOrder: break
        case .newest: list.sort { ($0.added ?? .distantPast) > ($1.added ?? .distantPast) }
        case .rating: list.sort { ($0.rating ?? 0) > ($1.rating ?? 0) }
        case .name: list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return list
    }

    var body: some View { AdultGate(name: category.name) { gated } }

    @ViewBuilder private var gated: some View {
        Group {
            if loader.value != nil {
                if items.isEmpty {
                    EmptyStateView(icon: "rectangle.stack", text: query.isEmpty ? "No series in this category." : "No matches.")
                } else {
                    ScrollView {
                        if grid {
                            LazyVGrid(columns: gridColumns, spacing: 16) {
                                ForEach(items) { s in
                                    NavigationLink(value: s) { PosterCard(title: s.name, url: s.poster, rating: s.rating) }
                                        .buttonStyle(.plain)
                                }
                            }.padding()
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(items) { s in
                                    NavigationLink(value: s) { TitleRow(title: s.name, url: s.poster, year: s.year, rating: s.rating) }
                                        .buttonStyle(.plain)
                                }
                            }.padding()
                        }
                    }
                }
            } else if let err = loader.error {
                ErrorStateView(message: err) { Task { await load(true) } }
            } else {
                LoadingView(text: "Loading series…")
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationTitle(category.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search \(category.name)")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                LayoutToggle()
                Menu {
                    Picker("Sort", selection: $sort) { ForEach(SortMode.allCases) { Text($0.rawValue).tag($0) } }
                } label: { Image(systemName: "arrow.up.arrow.down") }
            }
        }
        .task { await load(false) }
        .refreshable { await load(true) }
    }

    private func load(_ force: Bool) async {
        guard let prov = session.provider else { return }
        let cid = category.id == "__all" ? nil : category.id
        await loader.load(cache: session.cacheKey("series-\(cid ?? "all")"), force: force) { try await prov.series(category: cid) }
    }
}

struct SeriesDetailView: View {
    let series: SeriesItem
    @EnvironmentObject var session: Session
    @EnvironmentObject var progress: ProgressStore
    @StateObject var loader = Loader<SeriesDetail>()
    @State var season: Int?

    var body: some View { AdultGate(name: series.name) { gated } }

    @ViewBuilder private var gated: some View {
        let d = loader.value
        let s = d?.series ?? series
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ZStack(alignment: .bottomLeading) {
                    Backdrop(url: s.poster, height: 280)
                        .overlay(LinearGradient(colors: [.clear, Theme.bg], startPoint: .center, endPoint: .bottom))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(s.name).font(.title.bold()).lineLimit(3)
                        HStack(spacing: 10) {
                            if let y = s.year { Text(y) }
                            if let r = s.rating, r > 0 { Text(String(format: "★ %.1f", r)) }
                        }.font(.subheadline).foregroundStyle(.secondary)
                    }.padding(.horizontal)
                }
                if let next = nextEpisode(d) {
                    Button { play(next, d!) } label: {
                        Label(next.1 ? "Continue S\(next.0.season) E\(next.0.number)" : "Play S\(next.0.season) E\(next.0.number)",
                              systemImage: "play.fill").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.onyx).padding(.horizontal)
                }
                if let plot = s.plot, !plot.isEmpty {
                    Text(plot).foregroundStyle(.secondary).padding(.horizontal)
                }
                if let d {
                    if d.sortedSeasons.isEmpty {
                        EmptyStateView(icon: "rectangle.stack", text: "No episodes found.").frame(height: 160)
                    } else {
                        Picker("Season", selection: Binding(get: { season ?? d.sortedSeasons.first! }, set: { season = $0 })) {
                            ForEach(d.sortedSeasons, id: \.self) { Text("Season \($0)").tag($0) }
                        }
                        .pickerStyle(.menu)
                        .padding(.horizontal)
                        let current = season ?? d.sortedSeasons.first!
                        LazyVStack(spacing: 10) {
                            ForEach(d.seasons[current] ?? []) { ep in
                                Button { play((ep, false), d) } label: { episodeRow(ep) }.buttonStyle(.plain)
                            }
                        }.padding(.horizontal)
                    }
                } else if let err = loader.error {
                    ErrorStateView(message: err) { Task { await load(true) } }.frame(height: 220)
                } else {
                    LoadingView(text: "Loading episodes…").frame(height: 200)
                }
            }
            .padding(.bottom, 30)
        }
        .background(Theme.bg.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task { await load(false) }
    }

    private func episodeRow(_ ep: Episode) -> some View {
        let p = progress.position(session.progressKey("ep-\(ep.id)"))
        return HStack(spacing: 12) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 8).fill(Theme.card)
                    .overlay(RemoteImage(url: ep.still) { Image(systemName: "play.circle").font(.title2).foregroundStyle(.secondary) })
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if let p, p.fraction > 0 {
                    GeometryReader { g in
                        VStack { Spacer(); Rectangle().fill(Theme.accent).frame(width: g.size.width * p.fraction, height: 3) }
                    }
                }
            }
            .frame(width: 128, height: 72)
            VStack(alignment: .leading, spacing: 4) {
                Text("\(ep.number). \(ep.title)").font(.subheadline.weight(.semibold)).lineLimit(2)
                if let secs = ep.durationSecs, secs > 0 { Text(Double(secs).clock).font(.caption).foregroundStyle(.secondary) }
                if let plot = ep.plot { Text(plot).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 0)
            if let p, p.fraction >= 0.95 { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
        }
        .contentShape(Rectangle())
    }

    /// Next unfinished episode, and whether it was already started.
    private func nextEpisode(_ d: SeriesDetail?) -> (Episode, Bool)? {
        guard let d else { return nil }
        let all = d.sortedSeasons.flatMap { d.seasons[$0] ?? [] }
        guard !all.isEmpty else { return nil }
        var lastWatched: Int?
        for (i, ep) in all.enumerated() {
            if let p = progress.position(session.progressKey("ep-\(ep.id)")) {
                if p.fraction < 0.95 && p.position > 20 { return (ep, true) }
                lastWatched = i
            }
        }
        if let i = lastWatched, i + 1 < all.count { return (all[i + 1], false) }
        return (all[0], false)
    }

    /// Previous / Next in the player stay inside the episode's season.
    private func play(_ target: (Episode, Bool), _ d: SeriesDetail) {
        let list = d.seasons[target.0.season] ?? [target.0]
        let items = list.map { session.item(episode: $0, series: d.series) }
        let idx = list.firstIndex(of: target.0) ?? 0
        session.play(items, at: idx)
    }

    private func load(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await loader.load(force: force) { try await prov.seriesDetail(series) }
    }
}
