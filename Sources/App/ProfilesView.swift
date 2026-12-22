import SwiftUI
import UniformTypeIdentifiers

struct ProfilesView: View {
    @EnvironmentObject var store: ProfileStore
    @EnvironmentObject var session: Session
    @State var editing: Profile?
    @State var adding = false
    @State var scanning = false
    @State var sharing: Profile?
    @State var connectingId: UUID?
    @State var pendingImport: ProfileShare?
    @State var pendingBundle: LumenShare.Bundle?
    @State var lockedExport: String?
    @State var exportPassword = ""
    @State var importingFile = false
    @State var pasteError: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                if store.profiles.isEmpty {
                    VStack(spacing: 18) {
                        OnyxWordmark(size: 48)
                        Text("Add your IPTV provider to get started.\nXtream Codes, Stalker portals and M3U playlists are supported.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button { adding = true } label: {
                            Label("Add a provider", systemImage: "plus").frame(maxWidth: 260).padding(.vertical, 6)
                        }.buttonStyle(.onyx)
                        Button { scanning = true } label: {
                            Label("Scan a QR code from another Onyx TV", systemImage: "qrcode.viewfinder").frame(maxWidth: 260).padding(.vertical, 6)
                        }.buttonStyle(.bordered)
                    }.padding()
                } else {
                    List {
                        if let err = session.lastError ?? pasteError {
                            Section {
                                Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.footnote)
                            }
                        }
                        Section("Profiles") {
                            ForEach(store.profiles) { p in
                                Button { connect(p) } label: { row(p) }
                                    .contextMenu {
                                        // Provider-assigned logins can't be edited or copied (details stay hidden).
                                        if !Managed.hidden(p) { Button { editing = p } label: { Label("Edit", systemImage: "pencil") } }
                                        Button { sharing = p } label: { Label("Share with QR code", systemImage: "qrcode") }
                                        if !Managed.hidden(p) { Button { store.duplicate(p) } label: { Label("Duplicate (new identity)", systemImage: "plus.square.on.square") } }
                                        Button(role: .destructive) { store.delete(p) } label: { Label("Delete", systemImage: "trash") }
                                    }
                                    .swipeActions {
                                        Button(role: .destructive) { store.delete(p) } label: { Label("Delete", systemImage: "trash") }
                                        if !Managed.hidden(p) { Button { editing = p } label: { Label("Edit", systemImage: "pencil") }.tint(.blue) }
                                        Button { sharing = p } label: { Label("Share", systemImage: "qrcode") }.tint(.purple)
                                    }
                            }
                        }
                    }
                    .scrollContentBackground(.hidden)
                }
            }
            .alert("Export password", isPresented: Binding(get: { lockedExport != nil }, set: { if !$0 { lockedExport = nil } })) {
                SecureField("Password", text: $exportPassword)
                Button("Open") { unlock() }
                Button("Cancel", role: .cancel) { lockedExport = nil; exportPassword = "" }
            } message: {
                Text("This export is password protected.")
            }
            .confirmationDialog("Device identity", isPresented: Binding(
                get: { pendingBundle != nil }, set: { if !$0 { pendingBundle = nil } }),
                                titleVisibility: .visible, presenting: pendingBundle) { b in
                Button("Use this profile's identity (same MAC)") { saveBundle(b, useIdentity: true) }
                Button("Make a new identity for this device") { saveBundle(b, useIdentity: false) }
                Button("Cancel", role: .cancel) { pendingBundle = nil }
            } message: { _ in
                Text("The export carries the full device identity. Using it lets this device log in as the same profile; your provider may allow only one device at a time.")
            }
            .navigationTitle(store.profiles.isEmpty ? "" : "Who's watching?")
            .toolbar {
                Menu {
                    Button { adding = true } label: { Label("Add manually", systemImage: "square.and.pencil") }
                    Button { scanning = true } label: { Label("Scan QR code", systemImage: "qrcode.viewfinder") }
                    Button { importingFile = true } label: { Label("Import Onyx TV / Lumen file (Android or iPhone)", systemImage: "folder") }
                    Button { pasteLink() } label: { Label("Paste export or link", systemImage: "doc.on.clipboard") }
                } label: { Image(systemName: "plus") }
            }
            .sheet(isPresented: $adding) { ProfileEditor(profile: nil) }
            .sheet(item: $editing) { p in ProfileEditor(profile: p) }
            .sheet(item: $sharing) { p in ProfileShareView(profile: p, secret: store.secret(for: p)) }
            .fullScreenCover(isPresented: $scanning) { QRScanSheet { code in receive(code) } }
            .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item]) { result in
                guard case .success(let url) = result else { return }
                let ok = url.startAccessingSecurityScopedResource()
                defer { if ok { url.stopAccessingSecurityScopedResource() } }
                if let text = try? String(contentsOf: url, encoding: .utf8) { receive(text) }
                else { pasteError = "Couldn't read that file." }
            }
            .confirmationDialog("Device identity", isPresented: Binding(
                get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
                                titleVisibility: .visible, presenting: pendingImport) { share in
                Button("Use the same identity (MAC \(share.mac ?? ""))") { save(share, keepIdentity: true) }
                Button("Make a new identity for this device") { save(share, keepIdentity: false) }
                Button("Cancel", role: .cancel) { pendingImport = nil }
            } message: { _ in
                Text("The same MAC lets this device use the same subscription, but many providers allow only one device at a time.")
            }
        }
    }

    /// Accepts a Lumen export (Android/iPhone format) or an older lumen:// link.
    private func receive(_ text: String) {
        pasteError = nil
        Task {
            // Let a scanner or file picker finish closing before showing the next prompt.
            try? await Task.sleep(nanoseconds: 600_000_000)
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let share = ProfileShare.parse(t) {
                if share.kind == .stalker, share.mac?.isEmpty == false { pendingImport = share } else { save(share, keepIdentity: true) }
            } else if LumenShare.looksLikeExport(t) {
                if LumenShare.isEncrypted(t) { exportPassword = ""; lockedExport = t } else { openExport(t, password: nil) }
            } else {
                pasteError = LumenShare.ShareError.notLumen.localizedDescription
            }
        }
    }

    private func unlock() {
        guard let t = lockedExport else { return }
        lockedExport = nil
        let pw = exportPassword
        exportPassword = ""
        openExport(t, password: pw)
    }

    private func openExport(_ text: String, password: String?) {
        Task {
            do {
                let bundle = try await Task.detached { try LumenShare.decode(text, passphrase: password) }.value
                if bundle.profiles.contains(where: { $0.identity != nil }) {
                    pendingBundle = bundle
                } else {
                    saveBundle(bundle, useIdentity: false)
                }
            } catch {
                pasteError = error.localizedDescription
            }
        }
    }

    private func saveBundle(_ b: LumenShare.Bundle, useIdentity: Bool) {
        pendingBundle = nil
        var last: Profile?
        for sp in b.profiles {
            let (p, pw) = LumenShare.profile(from: sp, useIdentity: useIdentity)
            store.save(p, secret: pw)
            last = p
        }
        if b.profiles.count == 1 { editing = last }   // let the user check it before connecting
    }

    private func save(_ share: ProfileShare, keepIdentity: Bool) {
        pendingImport = nil
        let p = share.makeProfile(keepIdentity: keepIdentity)
        store.save(p, secret: share.password)
        editing = p   // let the user check it before connecting
    }

    private func pasteLink() {
        pasteError = nil
        if let text = UIPasteboard.general.string, !text.isEmpty {
            receive(text)
        } else {
            pasteError = "The clipboard is empty. Copy the export first."
        }
    }

    private func row(_ p: Profile) -> some View {
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(Theme.accent).frame(width: 46, height: 46)
                Text(String(p.name.prefix(1)).uppercased()).font(.title3.bold()).foregroundStyle(Theme.ink)
            }
            VStack(alignment: .leading, spacing: 3) {
                if Managed.hidden(p) {
                    Text("Connected to \(p.name)").font(.headline).foregroundStyle(.primary)
                    Text("Set up by your provider").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(p.name).font(.headline).foregroundStyle(.primary)
                    Text(p.kind.title + " · " + (URL(string: p.url.normalizedServer)?.host ?? p.url))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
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
    @State var signature = ""
    @State var stbModel = "MAG250"
    @State var userAgent = ""
    @State var timezone = ""
    @State var language = ""
    @State var imageVersion = ""
    @State var hwVersion = ""
    @State var portalPath = ""
    @State var showAdvanced = false
    @State var testing = false
    @State var testResult: String?

    static let models = ["MAG250", "MAG254", "MAG256", "MAG270", "MAG322", "MAG324", "MAG349", "MAG351", "MAG352", "MAG420", "MAG424", "AuraHD"]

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
                            Picker("Box model", selection: $stbModel) {
                                ForEach(Self.models, id: \.self) { Text($0).tag($0) }
                            }
                            field("Serial number", $serial)
                            HStack {
                                field("Device ID", $deviceId)
                                Button("From MAC") { deviceId = Hashing.sha256Hex(mac.uppercased()); deviceId2 = deviceId }.font(.footnote)
                            }
                            field("Device ID 2", $deviceId2)
                            field("Signature", $signature)
                            field("User agent", $userAgent)
                            field("Time zone (e.g. America/Halifax)", $timezone)
                            field("Language (e.g. en)", $language)
                            field("Image version (e.g. 220)", $imageVersion)
                            field("Hardware version (e.g. 1.7-BD-00)", $hwVersion)
                            field("Portal path (e.g. /portal.php)", $portalPath)
                        }
                    } footer: {
                        Text("Leave blank to use the defaults. Copy these from your MAG box or provider if the portal rejects Onyx TV.")
                    }
                case .m3u:
                    Section {
                        field("Playlist URL", $url, .URL)
                    } header: { Text("M3U playlist") } footer: {
                        Text("If this is an Xtream get.php link, Onyx TV switches it to the faster Xtream mode automatically.")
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
        signature = p.signature ?? ""; stbModel = p.stbModel ?? "MAG250"; userAgent = p.userAgent ?? ""
        timezone = p.timezone ?? ""; language = p.language ?? ""; imageVersion = p.imageVersion ?? ""
        hwVersion = p.hwVersion ?? ""; portalPath = p.portalPath ?? ""
        showAdvanced = !(serial + deviceId + signature + userAgent + timezone + portalPath).isEmpty
    }

    private func clean(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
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
        p.signature = clean(signature)
        p.stbModel = stbModel == "MAG250" ? nil : stbModel
        p.userAgent = clean(userAgent); p.timezone = clean(timezone); p.language = clean(language)
        p.imageVersion = clean(imageVersion); p.hwVersion = clean(hwVersion); p.portalPath = clean(portalPath)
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
