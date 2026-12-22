import SwiftUI

/// Searches movies and series on the server (Stalker searches server-side; Xtream/M3U filter the list).
@MainActor
final class TitleSearch: ObservableObject {
    @Published var movies: [VodItem] = []
    @Published var series: [SeriesItem] = []
    @Published var searching = false
    @Published var lastQuery = ""
    private var task: Task<Void, Never>?

    func run(_ q: String, provider: IPTVProvider?, movies wantMovies: Bool = true, series wantSeries: Bool = true) {
        task?.cancel()
        let query = q.trimmingCharacters(in: .whitespaces)
        guard query.count >= 2, let provider else {
            movies = []; series = []; searching = false; lastQuery = ""
            return
        }
        // While the portal answers, keep the previous results narrowed to the new text.
        let lower = query.lowercased()
        movies = movies.filter { StalkerProvider.matches($0.name, lower) }
        series = series.filter { StalkerProvider.matches($0.name, lower) }
        searching = true
        task = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)   // debounce
            if Task.isCancelled { return }
            do {
                let (mm, ss) = try await provider.searchTitles(query, movies: wantMovies, series: wantSeries)
                if Task.isCancelled { return }
                movies = mm
                series = ss
            } catch {
                // A request cancelled by the next letter is never an error.
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            }
            lastQuery = query
            searching = false
        }
    }
}

private let resultColumns = [GridItem(.adaptive(minimum: 104, maximum: 150), spacing: 12)]

/// Results grid used by the Search tab and the search bars on Movies and Series.
struct TitleSearchResults: View {
    @ObservedObject var search: TitleSearch
    var showMovies = true
    var showSeries = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if search.searching && search.movies.isEmpty && search.series.isEmpty {
                    Text("Searching…").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
                } else if !search.lastQuery.isEmpty && search.movies.isEmpty && search.series.isEmpty {
                    Text("Nothing found for “\(search.lastQuery)”.").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 40)
                }
                if showMovies && !search.movies.isEmpty {
                    SectionHeader(title: "Movies · \(search.movies.count)")
                    LazyVGrid(columns: resultColumns, spacing: 16) {
                        ForEach(search.movies) { v in
                            NavigationLink(value: v) { PosterCard(title: v.name, url: v.poster, rating: v.rating) }
                                .buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
                if showSeries && !search.series.isEmpty {
                    SectionHeader(title: "Series · \(search.series.count)")
                    LazyVGrid(columns: resultColumns, spacing: 16) {
                        ForEach(search.series) { s in
                            NavigationLink(value: s) { PosterCard(title: s.name, url: s.poster, rating: s.rating) }
                                .buttonStyle(.plain)
                        }
                    }.padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
    }
}

struct SearchTab: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var favorites: FavoritesStore
    @StateObject var search = TitleSearch()
    @State var query = ""
    @State var allChannels: [LiveChannel]?

    /// Live channels whose names contain every typed word.
    private var channels: [LiveChannel] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 2, let all = allChannels else { return [] }
        return Array(all.lazy.filter { StalkerProvider.matches($0.name, q) }.prefix(30))
    }

    var body: some View {
        NavigationStack {
            Group {
                if query.trimmingCharacters(in: .whitespaces).count < 2 {
                    EmptyStateView(icon: "magnifyingglass", text: "Search channels, movies and series together.\nType at least 2 letters.")
                } else {
                    VStack(spacing: 0) {
                        if !channels.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                SectionHeader(title: "Channels · \(channels.count)")
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 10) {
                                        ForEach(Array(channels.enumerated()), id: \.element.id) { i, c in
                                            Button { session.play(channels.map { session.item(live: $0) }, at: i) } label: {
                                                HStack(spacing: 8) {
                                                    ChannelLogo(url: c.logo, name: c.name, size: 30)
                                                    Text(c.name).font(.subheadline.weight(.semibold)).lineLimit(1).foregroundStyle(.white)
                                                }
                                                .padding(.horizontal, 10).padding(.vertical, 8)
                                                .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal)
                                }
                            }
                            .padding(.top, 8)
                        }
                        TitleSearchResults(search: search)
                    }
                }
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Search")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Channels, movies and series")
            .onChange(of: query) { search.run($0, provider: session.provider) }
            .navigationDestination(for: VodItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: SeriesItem.self) { SeriesDetailView(series: $0) }
            .task(id: session.profile?.id) {
                allChannels = nil
                allChannels = try? await session.provider?.liveChannels(category: nil)
            }
        }
    }
}
