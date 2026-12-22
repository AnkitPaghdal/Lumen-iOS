import SwiftUI

/// One past programme that the provider keeps in its archive.
struct CatchupProgramme: Identifiable, Hashable {
    var id: String { "\(start.timeIntervalSince1970)-\(title)" }
    let title: String
    let start: Date
    let end: Date
    let url: URL
}

/// Xtream catch-up: past programmes from `get_simple_data_table`, played from
/// `/timeshift/<user>/<pass>/<minutes>/<yyyy-MM-dd:HH-mm>/<streamId>.ts` (seekable, like a movie).
extension XtreamProvider {
    /// The live link already holds the stream base, user and pass; catch-up reuses them.
    private func parts(_ c: LiveChannel) -> (base: String, user: String, pass: String)? {
        guard let live = liveURL(c.source, ext: "ts") else { return nil }
        let comps = live.pathComponents
        guard let i = comps.lastIndex(of: "live"), i + 2 < comps.count else { return nil }
        var base = live.absoluteString
        if let r = base.range(of: "/live/", options: .backwards) { base = String(base[..<r.lowerBound]) }
        return (base, comps[i + 1], comps[i + 2])
    }

    static let listingFormat: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()

    func catchup(_ c: LiveChannel) async throws -> [CatchupProgramme] {
        guard let x = parts(c) else { throw ProviderError.badURL }
        let server = profile.url.normalizedServer
        guard let api = URL(string: "\(server)/player_api.php?username=\(x.user.urlEncoded)&password=\(x.pass.urlEncoded)&action=get_simple_data_table&stream_id=\(c.source.urlEncoded)")
        else { throw ProviderError.badURL }
        let any = try await HTTP.json(api)
        let list = (any as? [String: Any])?.arr("epg_listings") ?? []
        let now = Date()
        return list.compactMap { d -> CatchupProgramme? in
            guard let s = d.dbl("start_timestamp"), let e = d.dbl("stop_timestamp") else { return nil }
            let start = Date(timeIntervalSince1970: s), end = Date(timeIntervalSince1970: e)
            let archived = d["has_archive"] == nil ? end < now : d.bool("has_archive")
            guard archived, end <= now, end > start else { return nil }
            // The timeshift path uses the server's own clock text ("start"), not the phone's time zone.
            let label: String
            if let raw = d.str("start"), raw.count >= 16 {
                let t = raw.replacingOccurrences(of: " ", with: ":")
                label = String(t.prefix(13)) + "-" + String(t.dropFirst(14).prefix(2))   // yyyy-MM-dd:HH-mm
            } else {
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd:HH-mm"
                label = f.string(from: start)
            }
            let minutes = max(1, Int((e - s) / 60))
            guard let url = URL(string: "\(x.base)/timeshift/\(x.user.urlEncoded)/\(x.pass.urlEncoded)/\(minutes)/\(label)/\(c.source).ts")
            else { return nil }
            return CatchupProgramme(title: XtreamProvider.b64(d.str("title")) ?? "Programme", start: start, end: end, url: url)
        }
        .sorted { $0.start > $1.start }
    }
}

struct CatchupSheet: View {
    let channel: LiveChannel
    /// Stops the live preview first: many providers allow one stream at a time.
    var beforePlay: () -> Void = {}
    @EnvironmentObject var session: Session
    @Environment(\.dismiss) var dismiss
    @State var items: [CatchupProgramme]?
    @State var error: String?

    struct Day: Identifiable {
        let id: String
        var list: [CatchupProgramme]
    }

    private var byDay: [Day] {
        let f = DateFormatter(); f.dateStyle = .full; f.timeStyle = .none; f.doesRelativeDateFormatting = true
        var out: [Day] = []
        for p in items ?? [] {
            let k = f.string(from: p.start)
            if out.last?.id == k { out[out.count - 1].list.append(p) } else { out.append(Day(id: k, list: [p])) }
        }
        return out
    }

    var body: some View {
        NavigationStack {
            Group {
                if let error {
                    ErrorStateView(message: error) { Task { await load() } }
                } else if items == nil {
                    LoadingView(text: "Loading past programmes…")
                } else if items?.isEmpty == true {
                    EmptyStateView(icon: "clock.arrow.circlepath", text: "No past programmes are archived for this channel.")
                } else {
                    List {
                        ForEach(byDay) { day in
                            Section(day.id) {
                                ForEach(day.list) { p in
                                    Button { play(p) } label: {
                                        HStack {
                                            Text(p.start.formatted(date: .omitted, time: .shortened))
                                                .font(.subheadline.monospacedDigit()).foregroundStyle(Theme.accent)
                                                .frame(width: 70, alignment: .leading)
                                            Text(p.title).lineLimit(2).foregroundStyle(.primary)
                                            Spacer()
                                            Image(systemName: "play.circle").foregroundStyle(Theme.muted)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Catch-up · \(channel.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .task { await load() }
        }
    }

    private func load() async {
        error = nil
        guard let x = session.provider as? XtreamProvider else { error = "Catch-up needs an Xtream login."; return }
        do { items = try await x.catchup(channel) } catch { self.error = error.localizedDescription }
    }

    private func play(_ p: CatchupProgramme) {
        let url = p.url
        let key = "catchup-\(channel.id)-\(Int(p.start.timeIntervalSince1970))"
        let sub = "\(channel.name) · \(p.start.formatted(date: .abbreviated, time: .shortened))"
        let item = PlayItem(id: key, title: p.title, subtitle: sub, artwork: channel.logo, type: .movie, progressKey: key) {
            let r: (URL, URL?) = (url, nil)
            return r
        }
        beforePlay()
        dismiss()
        Task {
            try? await Task.sleep(nanoseconds: 400_000_000)
            session.play([item], at: 0)
        }
    }
}
