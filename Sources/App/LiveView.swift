import SwiftUI

struct LiveView: View {
    @EnvironmentObject var session: Session
    @EnvironmentObject var favorites: FavoritesStore
    @StateObject var cats = Loader<[MediaCategory]>()
    @StateObject var chans = Loader<[LiveChannel]>()
    @State var selected: String = "__all"
    @State var query = ""

    private var shown: [LiveChannel] {
        guard let pid = session.profile?.id else { return [] }
        var list: [LiveChannel]
        if selected == "__fav" { list = favorites.channels[pid] ?? [] }
        else if selected == "__all" { list = chans.value ?? [] }
        else { list = (chans.value ?? []).filter { $0.categoryId == selected } }
        if !query.isEmpty { list = list.filter { $0.name.localizedCaseInsensitiveContains(query) } }
        return list
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                chips
                Divider().opacity(0.3)
                content
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle("Live TV")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search channels")
            .task { await load(false) }
            .refreshable { await load(true) }
        }
    }

    @ViewBuilder private var content: some View {
        if chans.value == nil, let err = chans.error {
            ErrorStateView(message: err) { Task { await load(true) } }
        } else if chans.value == nil {
            LoadingView(text: "Loading channels…")
        } else if shown.isEmpty {
            EmptyStateView(icon: selected == "__fav" ? "star" : "tv",
                           text: selected == "__fav" ? "Long-press a channel to add it to favourites." : "No channels here.")
        } else {
            let list = shown
            List {
                ForEach(Array(list.enumerated()), id: \.element.id) { i, c in
                    Button { session.play(list.map { session.item(live: $0) }, at: i) } label: {
                        ChannelRow(channel: c, isFavorite: favorites.isFavorite(c, profile: session.profile!.id))
                    }
                    .listRowBackground(Color.clear)
                    .contextMenu {
                        Button { favorites.toggle(c, profile: session.profile!.id) } label: {
                            favorites.isFavorite(c, profile: session.profile!.id)
                                ? Label("Remove from favourites", systemImage: "star.slash")
                                : Label("Add to favourites", systemImage: "star")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button { favorites.toggle(c, profile: session.profile!.id) } label: { Label("Favourite", systemImage: "star") }.tint(.yellow)
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("All", "__all")
                chip("★ Favourites", "__fav")
                ForEach(cats.value ?? []) { c in chip(c.name, c.id) }
            }
            .padding(.horizontal).padding(.vertical, 10)
        }
    }

    private func chip(_ title: String, _ id: String) -> some View {
        Button { selected = id } label: {
            Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(selected == id ? AnyShapeStyle(Theme.gradient) : AnyShapeStyle(Theme.card), in: Capsule())
                .foregroundStyle(selected == id ? Color.white : Color.primary)
        }.buttonStyle(.plain)
    }

    private func load(_ force: Bool) async {
        guard let prov = session.provider else { return }
        await cats.load(force: force) { try await prov.liveCategories() }
        await chans.load(force: force) { try await prov.liveChannels(category: nil) }
    }
}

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
            if channel.hasArchive { Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary).font(.caption) }
            if isFavorite { Image(systemName: "star.fill").foregroundStyle(.yellow).font(.caption) }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}
