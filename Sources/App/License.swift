import Foundation
import SwiftUI
import CryptoKit
import UIKit

/// Licence server address and token public key, from Info.plist (LumenLicenseURL / LumenLicensePublicKey).
enum LicenseConfig {
    static var serverURL: String {
        ((Bundle.main.object(forInfoDictionaryKey: "LumenLicenseURL") as? String) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }
    static var publicKey: String {
        ((Bundle.main.object(forInfoDictionaryKey: "LumenLicensePublicKey") as? String) ?? "").trimmingCharacters(in: .whitespaces)
    }
    static var enabled: Bool { serverURL.hasPrefix("https://") }
    static var privacyURL: URL? { URL(string: serverURL + "/privacy") }
    static var termsURL: URL? { URL(string: serverURL + "/terms") }
    static var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0" }
}

struct LicenseText: Equatable {
    var supportText = ""
    var buyText = ""
    var buyUrl = ""
    var trialDays = 7
    var business = ""
    var email = ""
}

enum LicState: Equatable {
    case checking
    /// New device: accept the policy, then start the trial.
    case needTrial
    case active(plan: String, daysLeft: Int, expiresAt: Double, offline: Bool)
    case expired(String)
    case blocked(String)
    /// No valid saved licence and the server can't be reached.
    case needsOnline(String)
}

struct LicenseError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Verifies a server token: ECDSA P-256 / SHA-256, DER signature, SubjectPublicKeyInfo public key (same as Android).
enum TokenVerifier {
    static func b64u(_ s: Substring) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    static func payload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let body = b64u(parts[0]) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// With no public key in the build the payload is read without a signature check (the reply came over HTTPS).
    static func verify(_ token: String, publicKey: String) -> [String: Any]? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if publicKey.isEmpty { return payload(token) }
        guard let keyData = Data(base64Encoded: publicKey),
              let pub = try? P256.Signing.PublicKey(derRepresentation: keyData),
              let sigData = b64u(parts[1]),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: sigData),
              pub.isValidSignature(sig, for: Data(parts[0].utf8)) else { return nil }
        return payload(token)
    }
}

/**
 Trial and licence for this iPhone, run by the Lumen licence server and portal (owner and resellers).
 The server is the source of truth; the device id is kept in the Keychain so deleting and reinstalling
 the app does not start a new trial. The last signed reply is kept for offline use (up to the token's expiry),
 with a guard against setting the clock back.
 */
@MainActor
final class LicenseManager: ObservableObject {
    @Published private(set) var state: LicState = LicenseConfig.enabled ? .checking : .active(plan: "dev", daysLeft: 0, expiresAt: 0, offline: false)
    /// Consent is stored per install, so a reinstall asks again.
    @Published private(set) var consented: Bool
    @Published var provider: String
    @Published private(set) var config: LicenseText

    weak var profiles: ProfileStore?
    private let defaults = UserDefaults.standard
    private var pendingProvRev = -1
    private var refreshing = false

    init() {
        consented = UserDefaults.standard.bool(forKey: "lic.consent.v1")
        provider = UserDefaults.standard.string(forKey: "lic.provider") ?? ""
        config = LicenseText(email: UserDefaults.standard.string(forKey: "lic.email") ?? "")
    }

    // MARK: Device

    /// Anonymous: a random id kept in the Keychain (survives reinstall), hashed before it leaves the phone.
    let deviceId: String = {
        var raw = Keychain.get("lumen.device.v1") ?? ""
        if raw.isEmpty {
            raw = UUID().uuidString
            Keychain.set(raw, for: "lumen.device.v1")
        }
        return SHA256.hash(data: Data("lumen-ios:\(raw)".utf8)).map { String(format: "%02x", $0) }.joined()
    }()

    /// The 8-character code a customer reads to their seller, who then manages this device in the portal.
    var customerCode: String { String(deviceId.prefix(8)).uppercased() }

    static let model: String = {
        var u = utsname()
        uname(&u)
        let machine = withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return "Apple \(machine)"
    }()

    var statusText: String {
        switch state {
        case .active(let plan, let days, _, _):
            switch plan {
            case "trial": return "Free trial: \(days) day\(days == 1 ? "" : "s") left"
            case "lifetime": return "Lifetime licence"
            case "dev": return "Development build"
            default: return "Licence: \(days) day\(days == 1 ? "" : "s") left"
            }
        default: return "Not activated"
        }
    }

    func acceptTerms() {
        defaults.set(true, forKey: "lic.consent.v1")
        consented = true
    }

    /// Never moves backwards, except when the server confirms the real time.
    private func effectiveNow() -> Double {
        let now = max(Date().timeIntervalSince1970 * 1000, defaults.double(forKey: "lic.maxSeen"))
        defaults.set(now, forKey: "lic.maxSeen")
        return now
    }

    // MARK: Saved reply

    private func cachedState() -> LicState? {
        guard let token = Keychain.get("lumen.token.v1"), !token.isEmpty,
              let p = TokenVerifier.verify(token, publicKey: LicenseConfig.publicKey),
              p["d"] as? String == deviceId else { return nil }
        let now = effectiveNow()
        let exp = (p["exp"] as? NSNumber)?.doubleValue ?? 0
        guard exp > now else { return nil }
        let end = defaults.double(forKey: "lic.end")
        let days = end > 0 ? Int((end - now) / 86_400_000) + 1 : 0
        return .active(plan: p["plan"] as? String ?? "", daysLeft: days, expiresAt: end, offline: true)
    }

    private func readConfig(_ j: [String: Any]?) {
        guard let j else { return }
        config = LicenseText(supportText: j["supportText"] as? String ?? "", buyText: j["buyText"] as? String ?? "",
                             buyUrl: j["buyUrl"] as? String ?? "", trialDays: (j["trialDays"] as? NSNumber)?.intValue ?? 7,
                             business: j["businessName"] as? String ?? "", email: j["contactEmail"] as? String ?? "")
        defaults.set(config.email, forKey: "lic.email")
    }

    // MARK: Server

    private func call(_ path: String, _ body: [String: Any] = [:]) async throws -> [String: Any] {
        guard let url = URL(string: LicenseConfig.serverURL + path) else { throw LicenseError(message: "Licence server address is not set.") }
        var b = body
        b["device"] = deviceId
        b["appVersion"] = "ios-" + LicenseConfig.appVersion
        b["model"] = Self.model
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: b)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let m = (j?["message"] as? String) ?? ""
            throw LicenseError(message: m.isEmpty ? "Server error (\(code))." : m)
        }
        guard let j else { throw LicenseError(message: "Unexpected reply from the licence server.") }
        return j
    }

    private func apply(_ j: [String: Any]) -> LicState {
        readConfig(j["config"] as? [String: Any])
        if let server = (j["serverTime"] as? NSNumber)?.doubleValue, server > 0 { defaults.set(server, forKey: "lic.maxSeen") }
        let st: LicState
        switch j["state"] as? String ?? "" {
        case "licensed", "trial":
            let tok = j["token"] as? String ?? ""
            if let p = TokenVerifier.verify(tok, publicKey: LicenseConfig.publicKey), p["d"] as? String == deviceId {
                Keychain.set(tok, for: "lumen.token.v1")
                let end = (j["expiresAt"] as? NSNumber)?.doubleValue ?? 0
                defaults.set(end, forKey: "lic.end")
                defaults.set(Date().timeIntervalSince1970, forKey: "lic.lastOk")
                pendingProvRev = (j["provRev"] as? NSNumber)?.intValue ?? 0
                st = .active(plan: j["plan"] as? String ?? "", daysLeft: (j["daysLeft"] as? NSNumber)?.intValue ?? 0, expiresAt: end, offline: false)
            } else {
                st = .needsOnline("The licence reply could not be verified. Update the app or contact support.")
            }
        case "no_trial": st = .needTrial
        case "blocked": st = .blocked((j["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "This device has been blocked.")
        default: st = .expired((j["reason"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Your trial has ended.")
        }
        if case .active = st {} else {
            Keychain.delete("lumen.token.v1")
            defaults.removeObject(forKey: "lic.end")
        }
        return st
    }

    /// At launch, when the app comes back to the screen and every minute while open: blocks, cancellations
    /// and renewals made in the portal apply within about a minute.
    func refresh(force: Bool = false) async {
        guard LicenseConfig.enabled, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let cached = cachedState()
        let fresh = Date().timeIntervalSince1970 - defaults.double(forKey: "lic.lastOk") < 20
        if !force, let cached, fresh { state = cached; return }
        do {
            state = apply(try await call("/v1/check"))
            await syncProvision()
        } catch let e as LicenseError {
            state = cached ?? .needsOnline(e.message)
        } catch {
            state = cached ?? .needsOnline("Connect to the internet once to check your licence.")
        }
    }

    func startTrial() async throws {
        state = apply(try await call("/v1/trial", ["consent": true]))
        acceptTerms()
        await syncProvision()
    }

    func activate(_ key: String) async throws {
        state = apply(try await call("/v1/activate", ["key": key.trimmingCharacters(in: .whitespaces)]))
        acceptTerms()
        await syncProvision()
    }

    /// Links this device to a provider (reseller) by their 6-character code. Returns the provider's name.
    func linkProvider(_ code: String) async throws -> String {
        let j = try await call("/v1/link", ["code": code.trimmingCharacters(in: .whitespaces)])
        let name = (j["provider"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "your provider"
        defaults.set(name, forKey: "lic.provider")
        provider = name
        return name
    }

    // MARK: IPTV login assigned in the portal

    static func managedUUID(_ id: String) -> UUID {
        let d = Array(SHA256.hash(data: Data("lumen-managed:\(id)".utf8)))
        return UUID(uuid: (d[0], d[1], d[2], d[3], d[4], d[5], (d[6] & 0x0F) | 0x50, d[7],
                           (d[8] & 0x3F) | 0x80, d[9], d[10], d[11], d[12], d[13], d[14], d[15]))
    }

    /// The seller can give this device an IPTV login from the portal. It is fetched only when its revision changes,
    /// saved as a normal profile, updated in place and removed again if the seller removes it.
    private func syncProvision() async {
        guard let store = profiles else { return }
        let rev = pendingProvRev
        guard rev >= 0 else { return }
        let have = defaults.integer(forKey: "lic.managedRev")
        let managedId = defaults.string(forKey: "lic.managedId") ?? ""
        let existing = store.profiles.first { $0.id.uuidString == managedId }
        if rev == 0 {
            if let existing { store.delete(existing) }
            defaults.removeObject(forKey: "lic.reveal")
            defaults.removeObject(forKey: "lic.managedId")
            defaults.removeObject(forKey: "lic.managedRev")
            return
        }
        if rev == have, existing != nil { return }
        guard let j = try? await call("/v1/provision"), let p = j["profile"] as? [String: Any],
              let sid = p["id"] as? String, !sid.isEmpty else { return }
        let uuid = Self.managedUUID(sid)
        if let existing, existing.id != uuid { store.delete(existing) }
        let stalker = (p["type"] as? String) == "stalker"
        var prof = store.profiles.first { $0.id == uuid }
            ?? Profile(id: uuid, name: "IPTV", kind: stalker ? .stalker : .xtream, url: "")
        prof.name = (p["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "IPTV"
        prof.kind = stalker ? .stalker : .xtream
        prof.url = (p["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        prof.username = p["username"] as? String ?? ""
        prof.mac = p["mac"] as? String ?? ""
        prof.serial = p["serial"] as? String ?? ""
        prof.deviceId = p["deviceId"] as? String ?? ""
        store.save(prof, secret: p["password"] as? String ?? "")
        // Owner-only "Show details to user"; otherwise the app shows only "Connected to <name>".
        defaults.set((p["reveal"] as? Bool) ?? ((p["reveal"] as? NSNumber)?.boolValue ?? false), forKey: "lic.reveal")
        // The provider's adult setting for this login (lock on/off and PIN), applied when it changes.
        let hide: Bool? = (p["hideAdult"] as? Bool) ?? (p["hideAdult"] as? NSNumber)?.boolValue
        let adultPin: String? = (p["adultPin"] as? String) ?? (p["adultPin"] as? NSNumber)?.stringValue
        AdultLock.shared.applyProvider(lock: hide, pin: adultPin)
        if store.lastProfileId.isEmpty { store.lastProfileId = uuid.uuidString }
        defaults.set(uuid.uuidString, forKey: "lic.managedId")
        defaults.set((p["rev"] as? NSNumber)?.intValue ?? rev, forKey: "lic.managedRev")
    }
}

// MARK: - Screens

/// Wraps the app: shows consent, trial and activation screens until this iPhone has a valid trial or licence.
struct LicenseGate<Content: View>: View {
    @EnvironmentObject var lic: LicenseManager
    @EnvironmentObject var profiles: ProfileStore
    @Environment(\.scenePhase) var phase
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group {
            switch lic.state {
            case .active:
                if LicenseConfig.enabled && !lic.consented { ConsentView() } else { content() }
            case .checking:
                ZStack { Theme.bg.ignoresSafeArea(); ProgressView() }
            case .needTrial:
                PaywallView(headline: "Welcome to Onyx TV",
                            message: "Start your free \(lic.config.trialDays)-day trial. No payment details needed.", canTrial: true)
            case .expired(let reason):
                PaywallView(headline: "Activate Onyx TV", message: reason, canTrial: false)
            case .blocked(let reason):
                LicenseMessage(title: "Access blocked", text: reason + "\n\nCustomer code: \(lic.customerCode)", button: "Check again")
            case .needsOnline(let m):
                LicenseMessage(title: "Connect to continue", text: m, button: "Try again")
            }
        }
        .task {
            lic.profiles = profiles
            await lic.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                await lic.refresh()
            }
        }
        .onChange(of: phase) { if $0 == .active { Task { await lic.refresh() } } }
    }
}

struct LegalLinks: View {
    var body: some View {
        HStack(spacing: 18) {
            if let u = LicenseConfig.privacyURL { Link("Privacy Policy", destination: u) }
            if let u = LicenseConfig.termsURL { Link("Terms of Use", destination: u) }
        }
        .font(.subheadline.weight(.semibold))
    }
}

private struct AgreeToggle: View {
    @Binding var agreed: Bool
    var body: some View {
        VStack(spacing: 8) {
            Toggle(isOn: $agreed) {
                Text("I agree to the Privacy Policy and Terms of Use.").font(.subheadline)
            }
            .toggleStyle(.switch)
            LegalLinks()
        }
    }
}

struct ConsentView: View {
    @EnvironmentObject var lic: LicenseManager
    @State var agreed = false

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Spacer(minLength: 40)
                Text("Before you continue").font(.title.bold())
                Text("Onyx TV is a player only and includes no content. It stores an anonymous device code and your licence details to run your licence.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                AgreeToggle(agreed: $agreed)
                Button { lic.acceptTerms() } label: { Text("Continue").frame(maxWidth: .infinity).padding(.vertical, 6) }
                    .buttonStyle(.onyx).disabled(!agreed)
                CustomerCodeLabel()
                if !lic.config.email.isEmpty { Text("Contact: \(lic.config.email)").font(.caption).foregroundStyle(.secondary) }
            }
            .padding(28)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.bg.ignoresSafeArea())
    }
}

struct CustomerCodeLabel: View {
    @EnvironmentObject var lic: LicenseManager
    var body: some View {
        VStack(spacing: 4) {
            Text("Your customer code").font(.caption).foregroundStyle(.secondary)
            Text(lic.customerCode).font(.title3.monospaced().bold()).foregroundStyle(.orange)
                .textSelection(.enabled)
        }
    }
}

struct PaywallView: View {
    @EnvironmentObject var lic: LicenseManager
    let headline: String
    let message: String
    let canTrial: Bool
    @State var agreed = false
    @State var key = ""
    @State var busy = false
    @State var error = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Spacer(minLength: 30)
                OnyxWordmark(size: 44)
                Text(headline).font(.title2.bold()).multilineTextAlignment(.center)
                Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center)
                AgreeToggle(agreed: $agreed)
                Text("Onyx TV is a player only and includes no content. It stores an anonymous device code to run the trial and licence.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                if canTrial {
                    Button { run { try await lic.startTrial() } } label: {
                        Text("Start free trial").frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.onyx).disabled(!agreed || busy)
                }
                TextField("XXXXX-XXXXX-XXXXX-XXXXX", text: $key)
                    .textInputAutocapitalization(.characters).autocorrectionDisabled()
                    .font(.body.monospaced())
                    .padding(12).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                    .onChange(of: key) { key = String($0.uppercased().prefix(30)) }
                Button { run { try await lic.activate(key) } } label: {
                    Text("Activate").frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.bordered).disabled(!agreed || key.count < 10 || busy)
                if !error.isEmpty { Text(error).foregroundStyle(.red).multilineTextAlignment(.center) }
                if busy { ProgressView() }
                ProviderCodeBox(enabled: agreed)
                CustomerCodeLabel()
                if !lic.config.supportText.isEmpty {
                    Text(lic.config.supportText).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                if lic.config.buyUrl.hasPrefix("https://"), let u = URL(string: lic.config.buyUrl) {
                    Link(lic.config.buyText.isEmpty ? "Get a key" : lic.config.buyText, destination: u)
                }
                if !lic.config.email.isEmpty, let u = URL(string: "mailto:" + lic.config.email) {
                    Link("Contact support: \(lic.config.email)", destination: u).font(.footnote)
                }
            }
            .padding(28)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg.ignoresSafeArea())
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        error = ""
        Task {
            do { try await work() }
            catch let e as LicenseError { error = e.message }
            catch { self.error = "Couldn't reach the licence server. Check your connection." }
            busy = false
        }
    }
}

/// Optional "Have a provider code?" field: links this device to a reseller, who then sees it in the portal.
struct ProviderCodeBox: View {
    @EnvironmentObject var lic: LicenseManager
    var enabled = true
    @State var code = ""
    @State var busy = false
    @State var msg = ""
    @State var bad = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !lic.provider.isEmpty {
                Label("Linked to provider: \(lic.provider)", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.subheadline.bold())
            } else {
                Text("Have a provider code?").font(.subheadline.bold())
                HStack {
                    TextField("6 characters", text: $code)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled()
                        .font(.body.monospaced())
                        .padding(10).background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
                        .onChange(of: code) { code = String($0.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(6)) }
                    Button("Link") {
                        busy = true; msg = ""
                        Task {
                            do { let n = try await lic.linkProvider(code); msg = "Linked to \(n)."; bad = false }
                            catch let e as LicenseError { msg = e.message; bad = true }
                            catch { msg = "Couldn't reach the server. Check your connection."; bad = true }
                            busy = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!enabled || code.count != 6 || busy)
                }
                if !msg.isEmpty { Text(msg).font(.footnote).foregroundStyle(bad ? .red : .green) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct LicenseMessage: View {
    @EnvironmentObject var lic: LicenseManager
    let title: String
    let text: String
    let button: String
    @State var busy = false

    var body: some View {
        VStack(spacing: 16) {
            Text(title).font(.title.bold())
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if !lic.config.email.isEmpty { Text("Support: \(lic.config.email)").font(.footnote).foregroundStyle(.secondary) }
            Button(button) {
                busy = true
                Task { await lic.refresh(force: true); busy = false }
            }
            .buttonStyle(.onyx).disabled(busy)
            LegalLinks()
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
    }
}

/// Licence status, customer code, provider code and legal links: top of Settings / More.
struct LicenseSection: View {
    @EnvironmentObject var lic: LicenseManager

    var body: some View {
        if LicenseConfig.enabled {
            Section {
                LabeledContent("Status", value: lic.statusText)
                LabeledContent("Customer code") { Text(lic.customerCode).font(.body.monospaced()).textSelection(.enabled) }
                ProviderCodeBox(enabled: lic.consented)
                if !lic.config.email.isEmpty, let u = URL(string: "mailto:" + lic.config.email) {
                    Link("Contact: \(lic.config.email)", destination: u)
                }
                if let u = LicenseConfig.privacyURL { Link("Privacy Policy", destination: u) }
                if let u = LicenseConfig.termsURL { Link("Terms of Use", destination: u) }
                Button("Check licence now") { Task { await lic.refresh(force: true) } }
            } header: { Text("Licence") } footer: {
                Text("Give the customer code to your provider so they can manage this iPhone, add your IPTV login or activate a key from their portal. Onyx TV by Zenux Solutions.")
            }
        }
    }
}

/// Same rows as a sheet, reachable before any provider is added.
struct LicenseInfoSheet: View {
    @Environment(\.dismiss) var dismiss
    var body: some View {
        NavigationStack {
            Form { LicenseSection() }
                .navigationTitle("Licence & legal")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { dismiss() } }
        }
    }
}
