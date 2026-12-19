import SwiftUI

struct ProfilesView: View {
    @EnvironmentObject var store: ProfileStore
    @EnvironmentObject var session: Session
    @State var editing: Profile?
    @State var adding = false
    @State var connectingId: UUID?
    @State var autoTried = false

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if store.profiles.isEmpty {
                    VStack(spacing: 18) {
                        Text("Lumen").font(.system(size: 48, weight: .black))
                            .foregroundStyle(Theme.gradient)
                        Text("Add your IPTV provider to get started.\nXtream Codes, Stalker portals and M3U playlists are supported.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button { adding = true } label: {
                            Label("Add a provider", systemImage: "plus").frame(maxWidth: 260).padding(.vertical, 6)
                        }.buttonStyle(.borderedProminent)
                    }.padding()
                } else {
                    List {
                        if let err = session.lastError {
                            Section {
                                Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                            }
                        }
                        Section("Profiles") {
                            ForEach(store.profiles) { p in
                                Button { connect(p) } label: { row(p) }
                                    .contextMenu {
                                        Button { editing = p } label: { Label("Edit", systemImage: "pencil") }
                                        Button { store.duplicate(p) } label: { Label("Duplicate (new identity)", systemImage: "plus.square.on.square") }
                                        Button(role: .destructive) { store.delete(p) } label: { Label("Delete", systemImage: "trash") }
                                    }
                                    .swipeActions {
                                        Button(role: .destructive) { store.delete(p) } label: { Label("Delete", systemImage: "trash") }
                                        Button { editing = p } label: { Label("Edit", systemImage: "pencil") }.tint(.blue)
                                    }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .navigationTitle(store.profiles.isEmpty ? "" : "Who's watching?")
            .toolbar {
                if !store.profiles.isEmpty {
                    Button { adding = true } label: { Image(systemName: "plus") }
                }
            }
            .sheet(isPresented: $adding) { ProfileEditor(profile: nil) }
            .sheet(item: $editing) { p in ProfileEditor(profile: p) }
            .onAppear {
                // Reconnect to the last-used profile once per launch.
                guard !autoTried else { return }
                autoTried = true
                if let p = store.profiles.first(where: { $0.id.uuidString == store.lastProfileId }) { connect(p) }
            }
        }
    }

    private func row(_ p: Profile) -> some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Theme.gradient).frame(width: 46, height: 46)
                Text(String(p.name.prefix(1)).uppercased()).font(.title3.bold()).foregroundStyle(.white)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).font(.headline).foregroundStyle(.primary)
                Text(p.kind.title + " · " + (URL(string: p.url.normalizedServer)?.host ?? p.url))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if connectingId == p.id { ProgressView() } else { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
        }
        .padding(.vertical, 4)
    }

    private func connect(_ p: Profile) {
        guard connectingId == nil else { return }
        connectingId = p.id
        Task {
            if await session.connect(p, secret: store.secret(for: p)) {
                store.lastProfileId = p.id.uuidString
            }
            connectingId = nil
        }
    }
}

struct ProfileEditor: View {
    let profile: Profile?
    @EnvironmentObject var store: ProfileStore
    @Environment(\.dismiss) var dismiss

    @State var name = ""
    @State var kind: ProviderKind = .xtream
    @State var url = ""
    @State var username = ""
    @State var password = ""
    @State var mac = ""
    @State var serial = ""
    @State var deviceId = ""
    @State var deviceId2 = ""
    @State var showAdvanced = false
    @State var testing = false
    @State var testResult: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. Living room)", text: $name)
                    Picker("Type", selection: $kind) {
                        ForEach(ProviderKind.allCases) { Text($0.title).tag($0) }
                    }
                }
                switch kind {
                case .xtream:
                    Section("Xtream Codes") {
                        field("Server (http://host:port)", $url, .URL)
                        field("Username", $username)
                        SecureField("Password", text: $password)
                    }
                case .stalker:
                    Section {
                        field("Portal URL (http://host:port/c/)", $url, .URL)
                        HStack {
                            field("MAC address", $mac)
                            Button("Generate") { mac = Profile.randomMAC() }.font(.footnote)
                        }
                    } header: { Text("Stalker portal") } footer: {
                        Text("Use the MAC your provider registered for you. A generated MAC only works if your provider activates it.")
                    }
                    Section {
                        DisclosureGroup("Advanced identity", isExpanded: $showAdvanced) {
                            field("Serial number (optional)", $serial)
                            field("Device ID (optional)", $deviceId)
                            field("Device ID 2 (optional)", $deviceId2)
                        }
                    }
                case .m3u:
                    Section {
                        field("Playlist URL", $url, .URL)
                    } header: { Text("M3U playlist") } footer: {
                        Text("If this is an Xtream get.php link, Lumen switches it to the faster Xtream mode automatically.")
                    }
                }
                Section {
                    Button { test() } label: {
                        HStack { Text("Test connection"); Spacer(); if testing { ProgressView() } }
                    }.disabled(!canSave || testing)
                    if let testResult { Text(testResult).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(profile == nil ? "Add provider" : "Edit provider")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save(); dismiss() }.disabled(!canSave) }
            }
            .onAppear(perform: fill)
        }
    }

    private func field(_ title: String, _ binding: Binding<String>, _ type: UIKeyboardType = .default) -> some View {
        TextField(title, text: binding)
            .keyboardType(type)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
    }

    private var canSave: Bool {
        let u = url.trimmingCharacters(in: .whitespaces)
        switch kind {
        case .xtream: return !u.isEmpty && !username.isEmpty && !password.isEmpty
        case .stalker: return !u.isEmpty && mac.count >= 12
        case .m3u: return !u.isEmpty
        }
    }

    private func fill() {
        guard let p = profile else { return }
        name = p.name; kind = p.kind; url = p.url; username = p.username
        password = store.secret(for: p); mac = p.mac; serial = p.serial
        deviceId = p.deviceId; deviceId2 = p.deviceId2
    }

    private func build() -> (Profile, String) {
        var p = profile ?? Profile(name: "", kind: kind, url: "")
        var k = kind, u = url.trimmingCharacters(in: .whitespacesAndNewlines), user = username, pw = password
        // Xtream get.php link entered as M3U → use the Xtream API instead.
        if k == .m3u, let comps = URLComponents(string: u), comps.path.hasSuffix("get.php"),
           let qu = comps.queryItems?.first(where: { $0.name == "username" })?.value,
           let qp = comps.queryItems?.first(where: { $0.name == "password" })?.value {
            k = .xtream
            var base = comps; base.path = ""; base.query = nil
            u = base.string ?? u
            user = qu; pw = qp
        }
        p.kind = k; p.url = u; p.username = user
        p.mac = mac.uppercased().trimmingCharacters(in: .whitespaces)
        p.serial = serial.trimmingCharacters(in: .whitespaces)
        p.deviceId = deviceId.trimmingCharacters(in: .whitespaces)
        p.deviceId2 = deviceId2.trimmingCharacters(in: .whitespaces)
        p.name = name.trimmingCharacters(in: .whitespaces).isEmpty ? (URL(string: u.normalizedServer)?.host ?? k.title) : name
        return (p, pw)
    }

    private func save() {
        let (p, pw) = build()
        store.save(p, secret: p.kind == .xtream ? pw : nil)
    }

    private func test() {
        testing = true
        testResult = nil
        let (p, pw) = build()
        Task {
            let prov = ProviderFactory.make(p, secret: pw)
            do {
                let info = try await prov.login()
                var parts = ["✓ Connected"]
                if let s = info.status { parts.append(s) }
                if let e = info.expires { parts.append("expires " + e.formatted(date: .abbreviated, time: .omitted)) }
                if let m = info.maxConnections { parts.append("\(m) connection(s)") }
                if let n = info.note { parts.append(n) }
                testResult = parts.joined(separator: " · ")
            } catch {
                testResult = "✗ " + error.localizedDescription
            }
            testing = false
        }
    }
}
