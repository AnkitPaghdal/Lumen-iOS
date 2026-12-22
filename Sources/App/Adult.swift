import SwiftUI

/// Adult content is locked, not hidden: adult categories and titles stay in the lists and opening one asks
/// for the PIN (default 7700). A correct PIN keeps adult content open for 15 minutes. The provider can set the
/// lock and PIN per login in the portal; that default is applied only when the provider's setting changes.
@MainActor
final class AdultLock: ObservableObject {
    static let shared = AdultLock()

    @Published private(set) var lockOn: Bool
    @Published private(set) var unlockedUntil: Date = .distantPast
    private let d = UserDefaults.standard

    private init() {
        lockOn = UserDefaults.standard.object(forKey: "adult.lockOn") as? Bool ?? true
    }

    private var pin: String { Keychain.get("adult.pin") ?? "7700" }

    static let pattern = try? NSRegularExpression(
        pattern: "(^|[^a-z0-9])(xxx|porn|porno|adult|adults|18\\+|\\+18|sex|sexy|erotic|erotica|hentai|playboy|hustler|brazzers|onlyfans|nsfw)([^a-z0-9]|$)",
        options: [.caseInsensitive])

    static func isAdult(_ name: String) -> Bool {
        let n = name.lowercased()
        if n.contains("adult swim") { return false }
        return pattern?.firstMatch(in: n, range: NSRange(location: 0, length: (n as NSString).length)) != nil
    }

    var isUnlocked: Bool { !lockOn || Date() < unlockedUntil }

    func needsPin(_ name: String) -> Bool { !isUnlocked && Self.isAdult(name) }

    func unlock(_ entered: String) -> Bool {
        guard entered == pin else { return false }
        unlockedUntil = Date().addingTimeInterval(15 * 60)
        return true
    }

    func changePin(old: String, new: String) -> String? {
        guard old == pin else { return "The current PIN is wrong." }
        guard (4...8).contains(new.count), new.allSatisfy(\.isNumber) else { return "The new PIN must be 4 to 8 digits." }
        Keychain.set(new, for: "adult.pin")
        return nil
    }

    /// From the provider's login in the portal (`hideAdult`, `adultPin`). Applied only when it changes,
    /// so a PIN the customer changed is kept until the provider changes theirs.
    func applyProvider(lock: Bool?, pin newPin: String?) {
        guard lock != nil || newPin != nil else { return }
        let sig = "\(lock.map { $0 ? "1" : "0" } ?? "-")|\(newPin ?? "")"
        guard d.string(forKey: "adult.providerSig") != sig else { return }
        d.set(sig, forKey: "adult.providerSig")
        if let lock { lockOn = lock; d.set(lock, forKey: "adult.lockOn") }
        if let p = newPin, (4...8).contains(p.count), p.allSatisfy(\.isNumber) { Keychain.set(p, for: "adult.pin") }
    }
}

/// Shows the content, or a PIN screen first when `name` looks adult and the lock is closed.
struct AdultGate<Content: View>: View {
    let name: String
    @ViewBuilder var content: () -> Content
    @ObservedObject var adult = AdultLock.shared
    @State var pin = ""
    @State var wrong = false
    @State var opened = false

    var body: some View {
        if opened || !adult.needsPin(name) {
            content()
        } else {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(Theme.accent)
                Text("Adult content").font(.title2.bold())
                Text("Enter the PIN to open \u{201C}\(name)\u{201D}.").foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                SecureField("PIN", text: $pin)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.center)
                    .font(.title2.monospacedDigit())
                    .padding(12)
                    .frame(maxWidth: 200)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                    .onSubmit(tryUnlock)
                if wrong { Text("Wrong PIN").foregroundStyle(.red) }
                Button("Unlock", action: tryUnlock).buttonStyle(.onyx).disabled(pin.count < 4)
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bg.ignoresSafeArea())
        }
    }

    private func tryUnlock() {
        if adult.unlock(pin) { opened = true; wrong = false } else { wrong = true; pin = "" }
    }
}

/// Settings > Content: change the adult PIN.
struct AdultSettingsSection: View {
    @ObservedObject var adult = AdultLock.shared
    @State var showChange = false
    @State var old = ""
    @State var new = ""
    @State var message: String?

    var body: some View {
        Section {
            LabeledContent("Adult content", value: adult.lockOn ? "Locked with PIN" : "No lock")
            Button("Change PIN") { old = ""; new = ""; showChange = true }
        } header: { Text("Content") } footer: {
            Text("Adult categories and titles ask for the PIN (default 7700). After the right PIN they stay open for 15 minutes.")
        }
        .alert("Change PIN", isPresented: $showChange) {
            SecureField("Current PIN", text: $old).keyboardType(.numberPad)
            SecureField("New PIN (4-8 digits)", text: $new).keyboardType(.numberPad)
            Button("Save") { message = adult.changePin(old: old, new: new) ?? "PIN changed." }
            Button("Cancel", role: .cancel) {}
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

/// Logins a provider assigned from the portal: the app shows only "Connected to <name>" and blocks editing,
/// unless the owner chose "Show details to user".
enum Managed {
    static func isManaged(_ p: Profile) -> Bool {
        let id = UserDefaults.standard.string(forKey: "lic.managedId") ?? ""
        return !id.isEmpty && p.id.uuidString == id
    }
    static var reveal: Bool { UserDefaults.standard.bool(forKey: "lic.reveal") }
    static func hidden(_ p: Profile) -> Bool { isManaged(p) && !reveal }
}
