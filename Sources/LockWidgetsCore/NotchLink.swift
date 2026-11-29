import CryptoKit
import Foundation

// Notch Link: pure, testable pieces of the local-network protocol (framing, validation, key
// derivation, pairing limits, file names). The networking itself lives in the app target.

public enum NotchLink {
    /// Bonjour service type (also listed under NSBonjourServices in Info.plist).
    public static let serviceType = "_notchlink._tcp"
    public static let protocolVersion = 3
    /// Largest payload of any single frame (control messages and file chunks alike).
    public static let maxPayload = 64 * 1024
    /// Files above this are declined.
    public static let maxFileSize: Int64 = 2 * 1024 * 1024 * 1024
    /// A pairing code stays valid this long.
    public static let codeLifetime: TimeInterval = 120
    /// Failed pairing attempts allowed from one address before it's locked out.
    public static let maxPairingFailures = 5
    /// Failed pairing attempts allowed in total before the code is burned and pairing locks.
    public static let maxPairingFailuresTotal = 10
    /// How long both users have to compare the check number.
    public static let sasTimeout: TimeInterval = 60
    public static let pairingLockout: TimeInterval = 60
    /// An offer nobody answers is declined after this long.
    public static let offerTimeout: TimeInterval = 60
    /// At most one poke per peer this often.
    public static let pokeInterval: TimeInterval = 3
    /// Longest display name accepted (UTF-8 bytes); keeps the TXT record small.
    public static let maxNameBytes = 63
}

// MARK: - Framing

/// Message types. Anything else closes the connection.
public enum LinkMessageType: UInt8, CaseIterable, Sendable {
    case hello = 0x01        // client → server: {v, id, name}
    case challenge = 0x02    // server → client: 32-byte nonce
    case proof = 0x03        // client → server: 32-byte MAC
    case welcome = 0x04      // server → client: 32-byte MAC (server proof)
    case poke = 0x10         // client → server: empty
    case offer = 0x20        // client → server: {name, size}
    case accept = 0x21       // server → client: empty
    case decline = 0x22      // server → client: empty
    case chunk = 0x23        // client → server: file bytes (1…maxPayload)
    case end = 0x24          // client → server: empty, after exactly `size` bytes
    case received = 0x25     // server → client: empty, file is saved
    case pairHello = 0x30    // client → server: {v, id, name, eph, mac}
    case pairReply = 0x31    // server → client: {v, id, name, eph, commit, mac}
    case pairConfirm = 0x32  // both ways, after the local user confirmed the check number: 32-byte MAC
    case pairNonce = 0x34    // client → server: 32-byte nonce n_C
    case pairReveal = 0x35   // server → client: 32-byte nonce n_S (opens the commitment)

    /// Messages whose payload must be empty.
    var mustBeEmpty: Bool {
        switch self {
        case .poke, .accept, .decline, .end, .received: return true
        default: return false
        }
    }

    /// Messages whose payload is exactly 32 raw bytes.
    var isFixed32: Bool {
        switch self {
        case .challenge, .proof, .welcome, .pairConfirm, .pairNonce, .pairReveal: return true
        default: return false
        }
    }
}

public struct LinkFrame: Equatable, Sendable {
    public let type: LinkMessageType
    public let payload: Data
    public init(type: LinkMessageType, payload: Data = Data()) {
        self.type = type
        self.payload = payload
    }

    /// type (1 byte) + length (4 bytes, big-endian) + payload.
    public func encoded() -> Data {
        var out = Data(capacity: 5 + payload.count)
        out.append(type.rawValue)
        let n = UInt32(payload.count)
        out.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
        out.append(payload)
        return out
    }
}

public enum LinkFrameError: Error, Equatable {
    case unknownType(UInt8)
    case tooLarge(Int)
    case badLength(LinkMessageType)
}

/// Incremental parser: feed it bytes as they arrive, take whole frames out. Any malformed header
/// is an error and the caller closes the connection; nothing is buffered beyond one frame.
public struct LinkFrameParser {
    private var buffer = Data()
    public private(set) var failed = false

    public init() {}

    /// Adds bytes and returns every complete frame. Throws (and stays failed) on bad input.
    public mutating func append(_ data: Data) throws -> [LinkFrame] {
        guard !failed else { throw LinkFrameError.tooLarge(0) }
        buffer.append(data)
        var frames: [LinkFrame] = []
        while buffer.count >= 5 {
            let start = buffer.startIndex
            let rawType = buffer[start]
            guard let type = LinkMessageType(rawValue: rawType) else { failed = true; throw LinkFrameError.unknownType(rawType) }
            let length = Int(buffer[start + 1]) << 24 | Int(buffer[start + 2]) << 16 | Int(buffer[start + 3]) << 8 | Int(buffer[start + 4])
            guard length <= NotchLink.maxPayload else { failed = true; throw LinkFrameError.tooLarge(length) }
            if type.mustBeEmpty && length != 0 { failed = true; throw LinkFrameError.badLength(type) }
            if type.isFixed32 && length != 32 { failed = true; throw LinkFrameError.badLength(type) }
            if type == .chunk && length == 0 { failed = true; throw LinkFrameError.badLength(type) }
            guard buffer.count >= 5 + length else { break }
            let payload = Data(buffer[(start + 5)..<(start + 5 + length)])
            buffer = Data(buffer[(start + 5 + length)...])
            frames.append(LinkFrame(type: type, payload: payload))
        }
        return frames
    }

    /// Bytes waiting for the rest of their frame.
    public var pendingBytes: Int { buffer.count }
}

// MARK: - Control messages

public struct LinkHello: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let name: String
    public init(id: String, name: String) { v = NotchLink.protocolVersion; self.id = id; self.name = name }
}

public struct LinkOffer: Codable, Equatable, Sendable {
    public let name: String
    public let size: Int64
    public init(name: String, size: Int64) { self.name = name; self.size = size }
}

public struct LinkPairMessage: Codable, Equatable, Sendable {
    public let v: Int
    public let id: String
    public let name: String
    /// Ephemeral Curve25519 public key (32 bytes).
    public let eph: Data
    /// Server only: SHA-256 commitment to its nonce n_S (32 bytes).
    public let commit: Data?
    /// HMAC-SHA256 under the code-derived key (32 bytes).
    public let mac: Data
    public init(id: String, name: String, eph: Data, commit: Data? = nil, mac: Data) {
        v = NotchLink.protocolVersion; self.id = id; self.name = name; self.eph = eph; self.commit = commit; self.mac = mac
    }
}

public enum LinkValidation {
    /// Device ids are 32 lowercase hex characters (16 random bytes).
    public static func isValidDeviceID(_ id: String) -> Bool {
        id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    /// A display name from the network or the user: control/format characters removed,
    /// whitespace trimmed, at most `maxNameBytes` UTF-8 bytes. nil when nothing is left.
    public static func cleanName(_ raw: String) -> String? {
        let filtered = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !isUnsafeScalar($0) }))
        var name = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.utf8.count > NotchLink.maxNameBytes { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Control characters, bidi overrides and other invisible format characters.
    static func isUnsafeScalar(_ s: Unicode.Scalar) -> Bool {
        switch s.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .unassigned, .privateUse: return true
        default: return false
        }
    }

    /// Decodes a JSON control payload (already length-checked by the parser).
    public static func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? {
        try? JSONDecoder().decode(type, from: data)
    }

    public static func hello(_ data: Data) -> LinkHello? {
        guard let h = decode(LinkHello.self, data), h.v == NotchLink.protocolVersion,
              isValidDeviceID(h.id), cleanName(h.name) != nil else { return nil }
        return h
    }

    public static func offer(_ data: Data) -> LinkOffer? {
        guard let o = decode(LinkOffer.self, data), o.size >= 0, o.size <= NotchLink.maxFileSize,
              !o.name.isEmpty, o.name.utf8.count <= 1024 else { return nil }
        return o
    }

    /// A pairHello (`reply` false: no commitment allowed) or pairReply (`reply` true: 32-byte commitment required).
    public static func pairMessage(_ data: Data, reply: Bool) -> LinkPairMessage? {
        guard let m = decode(LinkPairMessage.self, data), m.v == NotchLink.protocolVersion,
              isValidDeviceID(m.id), cleanName(m.name) != nil, m.eph.count == 32, m.mac.count == 32 else { return nil }
        if reply { guard m.commit?.count == 32 else { return nil } } else { guard m.commit == nil else { return nil } }
        return m
    }

    /// True for loopback, link-local and private (RFC 1918 / ULA) addresses: Notch Link accepts
    /// connections only from the local network.
    public static func isLocalAddress(_ host: String) -> Bool {
        var h = host.lowercased()
        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) } // fe80::1%en0
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }     // IPv4-mapped
        let v4 = h.split(separator: ".", omittingEmptySubsequences: false)
        if v4.count == 4 {
            let o = v4.compactMap { UInt8($0) }
            guard o.count == 4 else { return false }
            return o[0] == 10 || o[0] == 127 || (o[0] == 172 && (16...31).contains(o[1]))
                || (o[0] == 192 && o[1] == 168) || (o[0] == 169 && o[1] == 254)
        }
        guard h.contains(":") else { return false }
        if h == "::1" { return true }
        let first = h.split(separator: ":", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard let word = UInt16(first.isEmpty ? "0" : first, radix: 16) else { return false }
        return (word & 0xFFC0) == 0xFE80 || (word & 0xFE00) == 0xFC00
    }
}

// MARK: - Keys

public enum LinkCrypto {
    /// A new random device id (16 bytes as hex).
    public static func newDeviceID() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.map { String(format: "%02x", $0) }.joined()
    }

    /// A uniformly random 6-digit code.
    public static func newPairingCode() -> String {
        var rng = SystemRandomNumberGenerator()
        return String(format: "%06u", UInt32.random(in: 0..<1_000_000, using: &rng))
    }

    public static func isValidCode(_ code: String) -> Bool {
        code.utf8.count == 6 && code.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// The pairing pre-shared key: HKDF-SHA256 over the code, bound to both device ids.
    /// `client` types the code, `server` shows it.
    public static func pairingKey(code: String, client: String, server: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(code.utf8)),
                               salt: Data("NotchLink pairing v1".utf8),
                               info: lengthPrefixed([Data(client.utf8), Data(server.utf8)]),
                               outputByteCount: 32)
    }

    /// The server's commitment to its nonce, sent before it sees the client's nonce:
    /// SHA256(lp("NL-commit-v1", id_C, id_S, eph_C, eph_S, n_S, name_C, name_S)). Names are the exact
    /// strings sent in pairHello / pairReply.
    public static func commitment(client: String, server: String, ephC: Data, ephS: Data, nonceS: Data,
                                  nameC: String, nameS: String) -> Data {
        Data(SHA256.hash(data: lengthPrefixed([Data("NL-commit-v1".utf8), Data(client.utf8), Data(server.utf8), ephC, ephS, nonceS,
                                               Data(nameC.utf8), Data(nameS.utf8)])))
    }

    /// The pairing transcript hash
    /// T = SHA256(lp("NL-sas-v1", id_C, id_S, eph_C, eph_S, n_C, n_S, name_C, name_S)), so the names
    /// both users see are covered by the check number too.
    public static func transcript(client: String, server: String, ephC: Data, ephS: Data, nonceC: Data, nonceS: Data,
                                  nameC: String, nameS: String) -> Data {
        Data(SHA256.hash(data: lengthPrefixed([Data("NL-sas-v1".utf8), Data(client.utf8), Data(server.utf8), ephC, ephS, nonceC, nonceS,
                                               Data(nameC.utf8), Data(nameS.utf8)])))
    }

    /// The 6-digit check number both users compare: first 8 bytes of T (big-endian) mod 1 000 000.
    /// A man in the middle can't pick the server's nonce after seeing the client's (commitment) or the
    /// client's after seeing the server's (it's sent before the reveal), so he gets one 1-in-a-million guess.
    public static func sas(transcript t: Data) -> String {
        let value = t.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return String(format: "%06llu", value % 1_000_000)
    }

    /// The long-term key stored for a peer: HKDF over a fresh Curve25519 shared secret, salted with
    /// the transcript T, so learning the code later reveals nothing about it.
    public static func longTermKey(shared: SharedSecret, transcript t: Data, client: String, server: String) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: t,
                                       sharedInfo: lengthPrefixed([Data("NotchLink key v1".utf8), Data(client.utf8), Data(server.utf8)]),
                                       outputByteCount: 32)
    }

    /// HMAC-SHA256 over a label and fields, each length-prefixed so fields can't run together.
    public static func mac(_ key: SymmetricKey, _ label: String, _ fields: [Data]) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: lengthPrefixed([Data(label.utf8)] + fields), using: key))
    }

    /// Constant-time check of a MAC made by `mac`.
    public static func verify(_ tag: Data, _ key: SymmetricKey, _ label: String, _ fields: [Data]) -> Bool {
        tag.count == 32 && HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: lengthPrefixed([Data(label.utf8)] + fields), using: key)
    }

    /// Fresh 32-byte nonce.
    public static func nonce() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }

    static func lengthPrefixed(_ fields: [Data]) -> Data {
        var out = Data()
        for f in fields {
            let n = UInt32(f.count)
            out.append(contentsOf: [UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
            out.append(f)
        }
        return out
    }
}

// MARK: - Pairing limits

/// Counts failures; after `maxFailures` it locks for `lockout` seconds.
public struct AttemptLimiter: Equatable, Sendable {
    public let maxFailures: Int
    public let lockout: TimeInterval
    public private(set) var failures = 0
    public private(set) var lockedUntil: Date?

    public init(maxFailures: Int = NotchLink.maxPairingFailures, lockout: TimeInterval = NotchLink.pairingLockout) {
        self.maxFailures = maxFailures
        self.lockout = lockout
    }

    public func isLocked(at now: Date) -> Bool { lockedUntil.map { now < $0 } ?? false }

    /// Records a failure; returns true when this one started a lockout.
    @discardableResult
    public mutating func recordFailure(at now: Date) -> Bool {
        if let until = lockedUntil, now >= until { lockedUntil = nil; failures = 0 }
        failures += 1
        guard failures >= maxFailures else { return false }
        lockedUntil = now.addingTimeInterval(lockout)
        failures = 0
        return true
    }

    public mutating func reset() { failures = 0; lockedUntil = nil }
}

/// The code a Mac shows while it can be paired: valid for `codeLifetime`, single use, and thrown
/// away after too many failed attempts in total (per-address limits are kept by the caller).
public struct PairingWindow: Equatable, Sendable {
    public private(set) var code: String?
    public private(set) var expiresAt: Date?
    public private(set) var limiter = AttemptLimiter(maxFailures: NotchLink.maxPairingFailuresTotal)

    public init() {}

    /// Opens pairing with a new code. Returns nil while locked out.
    @discardableResult
    public mutating func open(at now: Date, code newCode: String = LinkCrypto.newPairingCode()) -> String? {
        guard !limiter.isLocked(at: now) else { close(); return nil }
        code = newCode
        expiresAt = now.addingTimeInterval(NotchLink.codeLifetime)
        return newCode
    }

    /// The code if pairing is open, unexpired and not locked out.
    public func activeCode(at now: Date) -> String? {
        guard let code, let expiresAt, now < expiresAt, !limiter.isLocked(at: now) else { return nil }
        return code
    }

    /// A wrong attempt. After the limit the code is discarded and pairing locks.
    public mutating func recordFailure(at now: Date) {
        if limiter.recordFailure(at: now) { close() }
    }

    /// Successful pairing: the code can't be used again and the failure count starts over.
    /// (Failures — mismatch, cancel, timeout — use `close()`, which keeps the count.)
    public mutating func consume() { close(); limiter.reset() }

    public mutating func close() { code = nil; expiresAt = nil }

    public func isLocked(at now: Date) -> Bool { limiter.isLocked(at: now) }
    public var lockedUntil: Date? { limiter.lockedUntil }
}

/// At most one event per key every `interval` seconds.
public struct RateLimiter: Sendable {
    public let interval: TimeInterval
    private var last: [String: Date] = [:]

    public init(interval: TimeInterval) { self.interval = interval }

    public mutating func allow(_ key: String, at now: Date) -> Bool {
        if let previous = last[key], now.timeIntervalSince(previous) < interval { return false }
        last[key] = now
        if last.count > 256 { last = last.filter { now.timeIntervalSince($0.value) < interval } }
        return true
    }
}

// MARK: - File names

public enum LinkFileName {
    /// Makes a received name safe to create in the download folder: last path component only, no
    /// control/format characters, no leading dots, no trailing dots or spaces, at most 200 bytes.
    public static func sanitize(_ raw: String) -> String {
        var name = raw.replacingOccurrences(of: "\\", with: "/").replacingOccurrences(of: ":", with: "/")
        name = name.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? ""
        name = String(String.UnicodeScalarView(name.unicodeScalars.filter { !LinkValidation.isUnsafeScalar($0) }))
        // Trim on scalars after NFC, so a dot followed by a combining mark can't hide a leading dot.
        var scalars = Array(name.precomposedStringWithCanonicalMapping.unicodeScalars)
        func trimmable(_ s: Unicode.Scalar) -> Bool { s == "." || s.properties.isWhitespace || s.properties.generalCategory == .nonspacingMark }
        while let first = scalars.first, trimmable(first) { scalars.removeFirst() }
        while let last = scalars.last, last == "." || last.properties.isWhitespace { scalars.removeLast() }
        name = String(String.UnicodeScalarView(scalars))
        if name.isEmpty { name = "File" }
        if name.utf8.count > 200 {
            let (base, ext) = split(name)
            let keepExt = ext.utf8.count <= 20 ? ext : ""
            var b = base
            while b.utf8.count + (keepExt.isEmpty ? 0 : keepExt.utf8.count + 1) > 200, !b.isEmpty { b.removeLast() }
            b = b.trimmingCharacters(in: .whitespaces)
            if b.isEmpty { b = "File" }
            name = keepExt.isEmpty ? b : b + "." + keepExt
        }
        return name
    }

    /// "name.ext", then "name 2.ext", "name 3.ext"… the first one `exists` says is free.
    public static func unique(_ name: String, exists: (String) -> Bool) -> String? {
        if !exists(name) { return name }
        let (base, ext) = split(name)
        for n in 2...9999 {
            let candidate = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            if !exists(candidate) { return candidate }
        }
        return nil
    }

    /// Splits off the extension ("archive.tar.gz" → ("archive.tar", "gz"); "README" → ("README", "")).
    static func split(_ name: String) -> (String, String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let ext = String(name[name.index(after: dot)...])
        return ext.isEmpty ? (name, "") : (String(name[..<dot]), ext)
    }
}
