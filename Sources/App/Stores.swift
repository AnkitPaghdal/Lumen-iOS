import Foundation
import Security
import SwiftUI

// MARK: - Keychain

enum Keychain {
    private static let service = "com.lumentv.ios.secrets"

    static func set(_ value: String, for key: String) {
        let data = Data(value.utf8)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
        var add = q
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key,
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
    }
}

// MARK: - JSON file helper

enum Disk {
    static var dir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Lumen", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static func load<T: Decodable>(_ name: String, as: T.Type) -> T? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    static func exists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
    }
    static func save<T: Encodable>(_ value: T, _ name: String) {
        guard let d = try? JSONEncoder().encode(value) else { return }
        try? d.write(to: dir.appendingPathComponent(name), options: .atomic)
    }
}

// MARK: - Profiles

@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [Profile] = []
    @AppStorage("lastProfileId") private var savedLastProfileId: String = ""
    private static var autoConnectOffered = false

    /// The profile to reopen automatically. Handed out only once per launch, so going back
    /// to the profile list never jumps straight into a profile again.
    var lastProfileId: String {
        get {
            if Self.autoConnectOffered { return "" }
            Self.autoConnectOffered = true
            return savedLastProfileId
        }
        set { savedLastProfileId = newValue }
    }

    init() { profiles = Disk.load("profiles.json", as: [Profile].self) ?? [] }

    func secret(for p: Profile) -> String { Keychain.get("pw-\(p.id.uuidString)") ?? "" }

    func save(_ p: Profile, secret: String?) {
        if let i = profiles.firstIndex(where: { $0.id == p.id }) { profiles[i] = p } else { profiles.append(p) }
        if let secret { Keychain.set(secret, for: "pw-\(p.id.uuidString)") }
        Disk.save(profiles, "profiles.json")
    }

    func delete(_ p: Profile) {
        profiles.removeAll { $0.id == p.id }
        Keychain.delete("pw-\(p.id.uuidString)")
        Disk.save(profiles, "profiles.json")
    }

    /// Duplicating never copies a Stalker identity: the copy gets a fresh MAC.
    func duplicate(_ p: Profile) {
        var c = p
        c.id = UUID()
        c.name = p.name + " copy"
        c.createdAt = Date()
        if c.kind == .stalker { c.mac = Profile.randomMAC(); c.serial = ""; c.deviceId = ""; c.deviceId2 = "" }
        save(c, secret: secret(for: p))
    }
}

// MARK: - Watch progress / continue watching

struct ContinueEntry: Codable, Identifiable, Hashable {
    var id: String { key }
    var key: String
    var profileId: UUID
    var title: String
    var subtitle: String?
    var artwork: URL?
    var position: Double
    var duration: Double
    var updated: Date
    var vod: VodItem?
    var episode: Episode?
    var series: SeriesItem?
    var fraction: Double { duration > 0 ? min(max(position / duration, 0), 1) : 0 }
}

@MainActor
final class ProgressStore: ObservableObject {
    @Published private(set) var entries: [String: ContinueEntry] = [:]

    init() { entries = Disk.load("progress.json", as: [String: ContinueEntry].self) ?? [:] }

    func position(_ key: String) -> ContinueEntry? { entries[key] }

    func update(_ e: ContinueEntry) {
        var e = e
        // Treat 95%+ as finished: keep the record (for "watched" marks) but at the end.
        if e.duration > 0, e.position / e.duration > 0.95 { e.position = e.duration }
        entries[e.key] = e
        persist()
    }

    func remove(_ key: String) { entries[key] = nil; persist() }

    func continueWatching(profile: UUID) -> [ContinueEntry] {
        entries.values
            .filter { $0.profileId == profile && $0.position > 20 && $0.fraction < 0.95 }
            .sorted { $0.updated > $1.updated }
    }

    private var pending: Task<Void, Never>?
    private func persist() {
        pending?.cancel()
        let snapshot = entries
        pending = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return }
            Disk.save(snapshot, "progress.json")
        }
    }
}

// MARK: - Favourites

@MainActor
final class FavoritesStore: ObservableObject {
    @Published private(set) var channels: [UUID: [LiveChannel]] = [:]

    init() {
        let raw = Disk.load("favorites.json", as: [String: [LiveChannel]].self) ?? [:]
        for (k, v) in raw { if let id = UUID(uuidString: k) { channels[id] = v } }
    }

    func isFavorite(_ c: LiveChannel, profile: UUID) -> Bool { channels[profile]?.contains { $0.id == c.id } ?? false }

    func toggle(_ c: LiveChannel, profile: UUID) {
        var list = channels[profile] ?? []
        if let i = list.firstIndex(where: { $0.id == c.id }) { list.remove(at: i) } else { list.append(c) }
        channels[profile] = list
        Disk.save(Dictionary(uniqueKeysWithValues: channels.map { ($0.key.uuidString, $0.value) }), "favorites.json")
    }
}

// MARK: - Settings

enum PlayerEnginePref: String, CaseIterable, Identifiable {
    case auto, apple, vlc
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "Automatic"
        case .apple: return "Apple player (AVPlayer)"
        case .vlc: return "VLC engine"
        }
    }
}

enum LiveFormatPref: String, CaseIterable, Identifiable {
    case hls, ts
    var id: String { rawValue }
    var title: String { self == .hls ? "HLS (.m3u8)" : "MPEG-TS (.ts)" }
}
