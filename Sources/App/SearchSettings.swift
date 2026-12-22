import SwiftUI

struct SearchView: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var favorites: FavoritesStore
    @Environment(\.dismiss) var dismiss
    @State var query = ""
    @State var channels: [LiveChannel] = []
    @State var movies: [VodItem] = []
    @State var shows: [SeriesItem] = []
    @State var loaded = false

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    HStack { ProgressView(); Text("Preparing search…").foregroundStyle(.secondary) }
                } else if query.count < 2 {
                    Text("Type at least 2 letters to search channels, movies and series.").foregroundStyle(.secondary)
                } else {
                    let ch = Array(channels.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(30))
                    let mv = Array(movies.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(40))
                    let sh = Array(shows.filter { $0.name.localizedCaseInsensitiveContains(query) }.prefix(40))
                    if ch.isEmpty && mv.isEmpty && sh.isEmpty { Text("No results.").foregroundStyle(.secondary) }
                    if !ch.isEmpty {
                        Section("Channels") {
                            ForEach(Array(ch.enumerated()), id: \.element.id) { i, c in
                                Button { session.play(ch.map { session.item(live: $0) }, at: i) } label: {
                                    ChannelRow(channel: c, isFavorite: favorites.isFavorite(c, profile: session.profile?.id ?? UUID()))
                                }
                            }
                        }
                    }
                    if !mv.isEmpty {
                        Section("Movies") {
                            ForEach(mv) { v in
                                NavigationLink(value: v) { resultRow(v.name, v.poster, v.year) }
                            }
                        }
                    }
                    if !sh.isEmpty {
                        Section("Series") {
                            ForEach(sh) { s in
                                NavigationLink(value: s) { resultRow(s.name, s.poster, s.year) }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Channels, movies, series")
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .navigationDestination(for: VodItem.self) { MovieDetailView(item: $0) }
            .navigationDestination(for: SeriesItem.self) { SeriesDetailView(series: $0) }
            .task {
                guard let prov = session.provider, !loaded else { return }
                async let c = (try? await prov.liveChannels(category: nil)) ?? []
                async let m = (try? await prov.vodItems(category: nil)) ?? []
                async let s = (try? await prov.series(category: nil)) ?? []
                channels = await c; movies = await m; shows = await s
                loaded = true
            }
        }
    }

    private func resultRow(_ title: String, _ url: URL?, _ sub: String?) -> some View {
        HStack(spacing: 12) {
            PosterCard(title: "", url: url, width: 44)
            VStack(alignment: .leading) {
                Text(title).lineLimit(2)
                if let sub { Text(sub).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var store: ProfileStore
    @AppStorage("playerEngine") var engine: String = PlayerEnginePref.auto.rawValue
    @AppStorage("liveFormat") var liveFormat: String = LiveFormatPref.hls.rawValue
    @AppStorage("autoplayNext") var autoplayNext = true
    @AppStorage("seekStep") var seekStep = 10
    @AppStorage("showRemaining") var showRemaining = true
    @Environment(\.dismiss) var dismiss
    @State var editing: Profile?
    @State var switchingId: UUID?
    /// Shown as the More tab instead of a sheet.
    var inTab = false

    private func switchTo(_ p: Profile) {
        switchingId = p.id
        Task {
            if await session.connect(p, secret: store.secret(for: p)) { store.lastProfileId = p.id.uuidString }
            switchingId = nil
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                LicenseSection()
                if let p = session.profile, Managed.hidden(p) {
                    // Provider-assigned login: details stay hidden.
                    Section("Profile") {
                        Text("Connected to \(p.name)")
                        Button("All profiles…") { session.disconnect() }
                    }
                } else if let p = session.profile {
                    Section("Profile") {
                        LabeledContent("Name", value: p.name)
                        LabeledContent("Type", value: p.kind.title)
                        if let a = session.account {
                            if let s = a.status { LabeledContent("Status", value: s) }
                            if let e = a.expires { LabeledContent("Expires", value: e.formatted(date: .abbreviated, time: .omitted)) }
                            if let m = a.maxConnections { LabeledContent("Connections", value: "\(a.activeConnections ?? 0) of \(m)") }
                            if let n = a.note { LabeledContent("Info", value: n) }
                        }
                        if p.kind == .stalker {
                            LabeledContent("MAC", value: p.mac)
                        }
                        Button("Edit profile") { editing = p }
                    }
                    Section("Switch profile") {
                        ForEach(store.profiles.filter { $0.id != p.id }) { other in
                            Button { switchTo(other) } label: {
                                HStack {
                                    Text(other.name)
                                    Spacer()
                                    Text(other.kind.title).font(.caption).foregroundStyle(.secondary)
                                    if switchingId == other.id { ProgressView() }
                                }
                            }.disabled(switchingId != nil)
                        }
                        Button("All profiles…") { session.disconnect() }
                    }
                }
                Section {
                    Picker("Player engine", selection: $engine) {
                        ForEach(PlayerEnginePref.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("Live stream format", selection: $liveFormat) {
                        ForEach(LiveFormatPref.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    Picker("Double-tap seek", selection: $seekStep) {
                        ForEach([5, 10, 15, 30], id: \.self) { Text("\($0) seconds").tag($0) }
                    }
                    Toggle("Autoplay next episode", isOn: $autoplayNext)
                    Toggle("Show remaining time in player", isOn: $showRemaining)
                    Button("Try HLS again on all servers") { HlsMemory.clear() }
                } header: { Text("Playback") } footer: {
                    Text("Automatic: Live TV uses Apple's player (picture in picture works) and switches to VLC if a channel won't open. Servers that refuse HLS are remembered and start on MPEG-TS straight away. Movies and series use VLC (plays MKV, AVI and most formats) and switch to Apple's player if needed. HLS links, like Stalker VOD, open in Apple's player first.")
                }
                AdultSettingsSection()
                Section("Storage") {
                    Button("Clear image cache") {
                        ImageCache.shared.cache.removeAllObjects()
                        URLCache.shared.removeAllCachedResponses()
                        ImageHeaders.session.configuration.urlCache?.removeAllCachedResponses()
                    }
                }
                Section("About") {
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0")
                    LabeledContent("VLC engine", value: VLCAvailability.isAvailable ? "Included" : "Not included in this build")
                    Text("Onyx TV doesn't provide any channels or content. Add your own provider.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(inTab ? "More" : "Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if !inTab { Button("Done") { dismiss() } } }
            .sheet(item: $editing) { ProfileEditor(profile: $0) }
        }
    }
}
