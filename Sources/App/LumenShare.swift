import Foundation
import CryptoKit
import CommonCrypto
import Compression

/// The same export format as Lumen for Android, so profiles move both ways:
///   "LMN" | version(1) | flags(1) | [iterations(4, big-endian) salt(16) iv(12)] | payload
/// payload = gzip(JSON), or AES-256-GCM(gzip(JSON)) with the header as AAD when flags & 1.
/// Key = PBKDF2-HMAC-SHA256(passphrase, salt, iterations). Text is URL-safe Base64 without padding.
enum LumenShare {
    static let version: UInt8 = 1
    static let iterations: UInt32 = 210_000

    // MARK: JSON model (field names match the Android app)

    struct Identity: Codable {
        var mac: String
        var serial: String?
        var deviceId: String?
        var deviceId2: String?
        var signature: String?
        var hwVersion: String?
    }

    struct SharedProfile: Codable {
        var name: String
        var type: String              // "XTREAM" or "STALKER"
        var serverUrl: String
        var liveFormat: String?
        var endpointHint: String?
        var model: String?
        var timezone: String?
        var userAgent: String?
        var username: String?
        var password: String?
        var identity: Identity?
    }

    struct Bundle: Codable {
        var schema: Int?
        var createdAt: Int64?
        var expiresAt: Int64?
        var profiles: [SharedProfile]
        var favorites: [String: [String]]?
        var settings: [String: String]?
    }

    enum ShareError: LocalizedError {
        case notLumen, version(Int), passwordRequired, wrongPassword, corrupt, expired, unsupported(String)
        var errorDescription: String? {
            switch self {
            case .notLumen: return "This is not a Lumen export."
            case .version(let v): return "This export was made by a different version of Lumen (format \(v))."
            case .passwordRequired: return "This export is password protected."
            case .wrongPassword: return "Wrong password, or the export has been altered."
            case .corrupt: return "The export is damaged."
            case .expired: return "This export has expired. Ask for a new one."
            case .unsupported(let m): return m
            }
        }
    }

    // MARK: Profile <-> shared profile

    static func shared(_ p: Profile, password: String?, includeSecrets: Bool) -> SharedProfile? {
        switch p.kind {
        case .m3u: return nil   // Lumen for Android has no M3U profiles
        case .xtream:
            return SharedProfile(name: p.name, type: "XTREAM", serverUrl: p.url, liveFormat: "ts", endpointHint: "",
                                 model: "", timezone: "", userAgent: "",
                                 username: includeSecrets ? p.username : nil,
                                 password: includeSecrets ? password : nil, identity: nil)
        case .stalker:
            let id: Identity? = includeSecrets && !p.mac.isEmpty
                ? Identity(mac: p.mac, serial: p.serial, deviceId: p.deviceId, deviceId2: p.deviceId2,
                           signature: p.signature ?? "", hwVersion: p.hwVersion ?? "")
                : nil
            return SharedProfile(name: p.name, type: "STALKER", serverUrl: p.url, liveFormat: "ts",
                                 endpointHint: p.portalPath ?? "", model: p.stbModel ?? "", timezone: p.timezone ?? "",
                                 userAgent: p.userAgent ?? "", username: nil, password: nil, identity: id)
        }
    }

    /// Builds a profile from an import. Without the source identity a Stalker profile gets a new MAC.
    static func profile(from s: SharedProfile, useIdentity: Bool) -> (Profile, String?) {
        let kind: ProviderKind = s.type.uppercased() == "STALKER" ? .stalker : .xtream
        var p = Profile(name: String(s.name.prefix(120)), kind: kind, url: s.serverUrl)
        if kind == .xtream {
            p.username = s.username ?? ""
            return (p, s.password)
        }
        func nz(_ v: String?) -> String? { (v?.isEmpty ?? true) ? nil : v }
        p.stbModel = nz(s.model); p.timezone = nz(s.timezone); p.userAgent = nz(s.userAgent); p.portalPath = nz(s.endpointHint)
        if useIdentity, let id = s.identity {
            p.mac = id.mac; p.serial = id.serial ?? ""; p.deviceId = id.deviceId ?? ""; p.deviceId2 = id.deviceId2 ?? ""
            p.signature = nz(id.signature); p.hwVersion = nz(id.hwVersion)
        } else {
            p.mac = Profile.randomMAC()
        }
        return (p, nil)
    }

    // MARK: Encode / decode

    static func looksLikeExport(_ text: String) -> Bool {
        guard let raw = b64decode(text), raw.count >= 5 else { return false }
        return raw.prefix(3) == Data("LMN".utf8)
    }

    static func isEncrypted(_ text: String) -> Bool {
        guard let raw = b64decode(text), raw.count >= 5, raw.prefix(3) == Data("LMN".utf8) else { return false }
        return raw[raw.startIndex + 4] & 1 == 1
    }

    static func encode(_ bundle: Bundle, passphrase: String?) throws -> String {
        let enc = JSONEncoder()
        let json = try enc.encode(bundle)
        let gz = try gzip(json)
        var out = Data("LMN".utf8)
        out.append(version)
        if let pw = passphrase, !pw.isEmpty {
            out.append(1)
            var it = iterations.bigEndian
            out.append(Data(bytes: &it, count: 4))
            let salt = randomBytes(16), iv = randomBytes(12)
            out.append(salt); out.append(iv)
            let header = out
            let key = pbkdf2(pw, salt: salt, iterations: iterations)
            let box = try AES.GCM.seal(gz, using: key, nonce: AES.GCM.Nonce(data: iv), authenticating: header)
            out.append(box.ciphertext); out.append(box.tag)
        } else {
            out.append(0)
            out.append(gz)
        }
        return b64encode(out)
    }

    static func decode(_ text: String, passphrase: String?) throws -> Bundle {
        guard let raw = b64decode(text), raw.count >= 5, raw.prefix(3) == Data("LMN".utf8) else { throw ShareError.notLumen }
        let bytes = [UInt8](raw)
        guard bytes[3] == version else { throw ShareError.version(Int(bytes[3])) }
        let gz: Data
        if bytes[4] & 1 == 1 {
            guard let pw = passphrase, !pw.isEmpty else { throw ShareError.passwordRequired }
            guard bytes.count >= 5 + 4 + 16 + 12 + 16 else { throw ShareError.corrupt }
            var iter = UInt32(bytes[5]) << 24 | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 8 | UInt32(bytes[8])
            if iter < 10_000 || iter > 2_000_000 {   // tolerate little-endian writers
                iter = UInt32(bytes[8]) << 24 | UInt32(bytes[7]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[5])
            }
            guard iter >= 10_000, iter <= 2_000_000 else { throw ShareError.corrupt }
            let salt = Data(bytes[9..<25]), iv = Data(bytes[25..<37]), header = Data(bytes[0..<37])
            let body = Data(bytes[37...])
            let key = pbkdf2(pw, salt: salt, iterations: iter)
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: body.dropLast(16), tag: body.suffix(16))
                gz = try AES.GCM.open(box, using: key, authenticating: header)
            } catch { throw ShareError.wrongPassword }
        } else {
            gz = Data(bytes[5...])
        }
        guard let json = gunzip(gz) else { throw ShareError.corrupt }
        guard let bundle = try? JSONDecoder().decode(Bundle.self, from: json) else { throw ShareError.corrupt }
        if let exp = bundle.expiresAt, exp > 0, exp < Int64(Date().timeIntervalSince1970 * 1000) { throw ShareError.expired }
        return bundle
    }

    static func makeBundle(_ profiles: [SharedProfile]) -> Bundle {
        Bundle(schema: 1, createdAt: Int64(Date().timeIntervalSince1970 * 1000), expiresAt: 0,
               profiles: profiles, favorites: [:], settings: [:])
    }

    // MARK: Helpers

    static func b64encode(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func b64decode(_ text: String) -> Data? {
        var s = text.components(separatedBy: .whitespacesAndNewlines).joined()
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        return Data(base64Encoded: s)
    }

    static func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        return d
    }

    static func pbkdf2(_ password: String, salt: Data, iterations: UInt32) -> SymmetricKey {
        var key = [UInt8](repeating: 0, count: 32)
        let pw = Array(password.utf8)
        _ = salt.withUnsafeBytes { s in
            pw.withUnsafeBufferPointer { p in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     UnsafeRawPointer(p.baseAddress!).assumingMemoryBound(to: Int8.self), pw.count,
                                     s.bindMemory(to: UInt8.self).baseAddress!, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations, &key, 32)
            }
        }
        return SymmetricKey(data: key)
    }

    // gzip = 10-byte header + raw DEFLATE + CRC32 + size (what Java's GZIPOutputStream writes)
    static func gzip(_ data: Data) throws -> Data {
        let cap = data.count + 1024
        var dst = [UInt8](repeating: 0, count: cap)
        let n = data.withUnsafeBytes { src in
            compression_encode_buffer(&dst, cap, src.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
        }
        guard n > 0 else { throw ShareError.corrupt }
        var out = Data([0x1f, 0x8b, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xff])
        out.append(contentsOf: dst[0..<n])
        var crc = CRC32.checksum(data).littleEndian
        var size = UInt32(truncatingIfNeeded: data.count).littleEndian
        out.append(Data(bytes: &crc, count: 4))
        out.append(Data(bytes: &size, count: 4))
        return out
    }

    static func gunzip(_ gz: Data) -> Data? {
        let b = [UInt8](gz)
        guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
        let flags = b[3]
        var pos = 10
        if flags & 4 != 0 { guard pos + 2 <= b.count else { return nil }; pos += 2 + (Int(b[pos]) | (Int(b[pos + 1]) << 8)) }
        if flags & 8 != 0 { while pos < b.count && b[pos] != 0 { pos += 1 }; pos += 1 }
        if flags & 16 != 0 { while pos < b.count && b[pos] != 0 { pos += 1 }; pos += 1 }
        if flags & 2 != 0 { pos += 2 }
        guard pos < b.count - 8 else { return nil }
        let isize = Int(b[b.count - 4]) | Int(b[b.count - 3]) << 8 | Int(b[b.count - 2]) << 16 | Int(b[b.count - 1]) << 24
        let cap = min(max(isize, 1024) + 64, 8 * 1024 * 1024)
        var dst = [UInt8](repeating: 0, count: cap)
        let deflated = Array(b[pos..<(b.count - 8)])
        let n = compression_decode_buffer(&dst, cap, deflated, deflated.count, nil, COMPRESSION_ZLIB)
        guard n > 0 else { return nil }
        return Data(dst[0..<n])
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1 }
        return c
    }
    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFFFFFF
        for byte in data { c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFFFFFF
    }
}
