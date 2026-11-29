import CryptoKit
import Foundation
import Testing
@testable import LockWidgetsCore

// MARK: - Framing

@Test func linkFrameRoundTripsAndSplitsAcrossReads() throws {
    let a = LinkFrame(type: .offer, payload: Data("{\"name\":\"a\",\"size\":3}".utf8))
    let b = LinkFrame(type: .poke)
    let c = LinkFrame(type: .chunk, payload: Data(repeating: 7, count: 1000))
    let wire = a.encoded() + b.encoded() + c.encoded()
    #expect(a.encoded().prefix(5) == Data([0x20, 0, 0, 0, UInt8(a.payload.count)]))
    var parser = LinkFrameParser()
    var got: [LinkFrame] = []
    // Byte by byte: frames come out only when complete.
    for byte in wire { got += try parser.append(Data([byte])) }
    #expect(got == [a, b, c])
    #expect(parser.pendingBytes == 0)
}

@Test func linkFrameLengthIsBigEndian() {
    let frame = LinkFrame(type: .chunk, payload: Data(count: 0x01_02_03))
    #expect(Array(frame.encoded().prefix(5)) == [0x23, 0x00, 0x01, 0x02, 0x03])
}

@Test func linkParserRejectsUnknownTypes() {
    var parser = LinkFrameParser()
    #expect(throws: LinkFrameError.unknownType(0x99)) { _ = try parser.append(Data([0x99, 0, 0, 0, 0])) }
    // Stays failed afterwards.
    #expect(parser.failed)
    #expect(throws: (any Error).self) { _ = try parser.append(LinkFrame(type: .poke).encoded()) }
}

@Test func linkParserRejectsOversizedFramesBeforeBuffering() {
    var parser = LinkFrameParser()
    // Header claims 64 KB + 1: refused from the header alone.
    let n = NotchLink.maxPayload + 1
    let header = Data([0x23, UInt8(n >> 24 & 0xFF), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
    #expect(throws: LinkFrameError.tooLarge(n)) { try parser.append(header) }
    var big = LinkFrameParser()
    #expect(throws: (any Error).self) { try big.append(Data([0x20, 0xFF, 0xFF, 0xFF, 0xFF])) }
    // Exactly the limit is fine.
    var ok = LinkFrameParser()
    #expect((try? ok.append(LinkFrame(type: .chunk, payload: Data(count: NotchLink.maxPayload)).encoded()))?.count == 1)
}

@Test func linkParserChecksFixedLengths() {
    var a = LinkFrameParser()
    #expect(throws: LinkFrameError.badLength(.poke)) { try a.append(Data([0x10, 0, 0, 0, 1, 0])) }
    var b = LinkFrameParser()
    #expect(throws: LinkFrameError.badLength(.proof)) { try b.append(Data([0x03, 0, 0, 0, 31])) }
    var c = LinkFrameParser()
    #expect(throws: LinkFrameError.badLength(.chunk)) { try c.append(Data([0x23, 0, 0, 0, 0])) }
}

// MARK: - Validation

@Test func linkValidatesDeviceIDs() {
    #expect(LinkValidation.isValidDeviceID(LinkCrypto.newDeviceID()))
    #expect(LinkCrypto.newDeviceID() != LinkCrypto.newDeviceID())
    #expect(!LinkValidation.isValidDeviceID("ABCDEF0123456789abcdef0123456789")) // uppercase
    #expect(!LinkValidation.isValidDeviceID("abc"))
    #expect(!LinkValidation.isValidDeviceID(String(repeating: "g", count: 32)))
}

@Test func linkCleansNames() {
    #expect(LinkValidation.cleanName("  Kitchen iMac \n") == "Kitchen iMac")
    #expect(LinkValidation.cleanName("Evil\u{202E}gpj.exe") == "Evilgpj.exe")
    #expect(LinkValidation.cleanName("\u{0007}\u{0000}") == nil)
    #expect(LinkValidation.cleanName(String(repeating: "é", count: 100))?.utf8.count ?? 99 <= NotchLink.maxNameBytes)
}

@Test func linkValidatesMessages() throws {
    let id = LinkCrypto.newDeviceID()
    let hello = try JSONEncoder().encode(LinkHello(id: id, name: "Mac"))
    #expect(LinkValidation.hello(hello)?.id == id)
    #expect(LinkValidation.hello(Data("{\"v\":2,\"id\":\"\(id)\",\"name\":\"Mac\"}".utf8)) == nil)
    #expect(LinkValidation.hello(Data("not json".utf8)) == nil)
    #expect(LinkValidation.offer(try JSONEncoder().encode(LinkOffer(name: "a.txt", size: 10)))?.size == 10)
    #expect(LinkValidation.offer(try JSONEncoder().encode(LinkOffer(name: "a.txt", size: -1))) == nil)
    #expect(LinkValidation.offer(try JSONEncoder().encode(LinkOffer(name: "a.txt", size: NotchLink.maxFileSize + 1))) == nil)
    #expect(LinkValidation.offer(try JSONEncoder().encode(LinkOffer(name: "", size: 1))) == nil)
    let pair = LinkPairMessage(id: id, name: "Mac", eph: Data(count: 32), mac: Data(count: 32))
    #expect(LinkValidation.pairMessage(try JSONEncoder().encode(pair)) != nil)
    let shortKey = LinkPairMessage(id: id, name: "Mac", eph: Data(count: 31), mac: Data(count: 32))
    #expect(LinkValidation.pairMessage(try JSONEncoder().encode(shortKey)) == nil)
}

@Test func linkAcceptsOnlyLocalAddresses() {
    for local in ["192.168.1.20", "10.0.0.4", "172.16.0.1", "172.31.255.255", "169.254.3.3", "127.0.0.1",
                  "::1", "fe80::1%en0", "fd12:3456::1", "::ffff:192.168.0.2"] {
        #expect(LinkValidation.isLocalAddress(local), "\(local)")
    }
    for remote in ["8.8.8.8", "172.32.0.1", "100.64.0.1", "2001:4860::8888", "example.com", "", "::ffff:8.8.8.8"] {
        #expect(!LinkValidation.isLocalAddress(remote), "\(remote)")
    }
}

// MARK: - Keys

@Test func linkPairingKeyDependsOnCodeAndBothIDs() {
    let a = LinkCrypto.newDeviceID(), b = LinkCrypto.newDeviceID()
    let k = LinkCrypto.pairingKey(code: "123456", client: a, server: b)
    #expect(k == LinkCrypto.pairingKey(code: "123456", client: a, server: b))
    #expect(k != LinkCrypto.pairingKey(code: "123457", client: a, server: b))
    #expect(k != LinkCrypto.pairingKey(code: "123456", client: b, server: a))
    #expect(k != LinkCrypto.pairingKey(code: "123456", client: a, server: LinkCrypto.newDeviceID()))
    #expect(k.bitCount == 256)
}

@Test func linkPairingKeyIsStable() {
    // HKDF-SHA256(ikm "000000", salt "NotchLink pairing v1", info len-prefixed ids): pinned so a
    // change in derivation (which would break pairing between versions) is caught.
    let k = LinkCrypto.pairingKey(code: "000000", client: String(repeating: "a", count: 32), server: String(repeating: "b", count: 32))
    let expected = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data("000000".utf8)),
                                          salt: Data("NotchLink pairing v1".utf8),
                                          info: Data([0, 0, 0, 32]) + Data(String(repeating: "a", count: 32).utf8)
                                              + Data([0, 0, 0, 32]) + Data(String(repeating: "b", count: 32).utf8),
                                          outputByteCount: 32)
    #expect(k == expected)
}

@Test func linkBothSidesDeriveTheSameLongTermKey() throws {
    let client = LinkCrypto.newDeviceID(), server = LinkCrypto.newDeviceID()
    let psk = LinkCrypto.pairingKey(code: "424242", client: client, server: server)
    let c = Curve25519.KeyAgreement.PrivateKey(), s = Curve25519.KeyAgreement.PrivateKey()
    let kc = LinkCrypto.longTermKey(shared: try c.sharedSecretFromKeyAgreement(with: s.publicKey), pairingKey: psk, client: client, server: server)
    let ks = LinkCrypto.longTermKey(shared: try s.sharedSecretFromKeyAgreement(with: c.publicKey), pairingKey: psk, client: client, server: server)
    #expect(kc == ks)
    #expect(kc != psk)
    // A man in the middle with a different exchange ends up with a different key.
    let m = Curve25519.KeyAgreement.PrivateKey()
    let km = LinkCrypto.longTermKey(shared: try c.sharedSecretFromKeyAgreement(with: m.publicKey), pairingKey: psk, client: client, server: server)
    #expect(km != kc)
}

@Test func linkMacsAreBoundToLabelAndFields() {
    let key = SymmetricKey(size: .bits256)
    let nonce = LinkCrypto.nonce()
    let tag = LinkCrypto.mac(key, "auth-client", [nonce, Data("a".utf8)])
    #expect(LinkCrypto.verify(tag, key, "auth-client", [nonce, Data("a".utf8)]))
    #expect(!LinkCrypto.verify(tag, key, "auth-server", [nonce, Data("a".utf8)]))
    #expect(!LinkCrypto.verify(tag, key, "auth-client", [nonce, Data("b".utf8)]))
    #expect(!LinkCrypto.verify(tag, SymmetricKey(size: .bits256), "auth-client", [nonce, Data("a".utf8)]))
    // Length prefixes: ("ab","c") and ("a","bc") differ.
    #expect(LinkCrypto.mac(key, "x", [Data("ab".utf8), Data("c".utf8)]) != LinkCrypto.mac(key, "x", [Data("a".utf8), Data("bc".utf8)]))
    #expect(!LinkCrypto.verify(Data(tag.prefix(16)), key, "auth-client", [nonce, Data("a".utf8)]))
}

@Test func linkCodesAreSixDigits() {
    for _ in 0..<200 {
        let code = LinkCrypto.newPairingCode()
        #expect(LinkCrypto.isValidCode(code), "\(code)")
    }
    #expect(!LinkCrypto.isValidCode("12345"))
    #expect(!LinkCrypto.isValidCode("12345a"))
    #expect(!LinkCrypto.isValidCode("١٢٣٤٥٦")) // non-ASCII digits
}

// MARK: - Pairing limits

@Test func pairingCodeExpiresAfterTwoMinutes() {
    var w = PairingWindow()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    let opened = w.open(at: t0, code: "111111")
    #expect(opened == "111111")
    #expect(w.activeCode(at: t0.addingTimeInterval(119)) == "111111")
    #expect(w.activeCode(at: t0.addingTimeInterval(120)) == nil)
}

@Test func pairingCodeIsSingleUse() {
    var w = PairingWindow()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    w.open(at: t0, code: "222222")
    w.consume()
    #expect(w.activeCode(at: t0) == nil)
}

@Test func pairingLocksAfterFiveFailuresForAMinute() {
    var w = PairingWindow()
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    w.open(at: t0, code: "333333")
    for i in 0..<4 { w.recordFailure(at: t0.addingTimeInterval(Double(i))) }
    #expect(w.activeCode(at: t0.addingTimeInterval(5)) == "333333")
    w.recordFailure(at: t0.addingTimeInterval(5))
    // Code discarded and pairing locked.
    #expect(w.activeCode(at: t0.addingTimeInterval(6)) == nil)
    #expect(w.isLocked(at: t0.addingTimeInterval(64)))
    let early = w.open(at: t0.addingTimeInterval(30), code: "444444")
    #expect(early == nil)
    #expect(!w.isLocked(at: t0.addingTimeInterval(65)))
    let later = w.open(at: t0.addingTimeInterval(66), code: "555555")
    #expect(later == "555555")
}

@Test func attemptLimiterResetsAfterLockout() {
    var l = AttemptLimiter(maxFailures: 2, lockout: 10)
    let t0 = Date(timeIntervalSince1970: 0)
    let first = l.recordFailure(at: t0)
    let second = l.recordFailure(at: t0)
    #expect(!first)
    #expect(second)
    #expect(l.isLocked(at: t0.addingTimeInterval(9)))
    #expect(!l.isLocked(at: t0.addingTimeInterval(10)))
    let fresh = l.recordFailure(at: t0.addingTimeInterval(11))
    #expect(!fresh) // counting starts over
}

@Test func pokesAreRateLimitedPerPeer() {
    var r = RateLimiter(interval: 3)
    let t0 = Date(timeIntervalSince1970: 0)
    let results = [r.allow("a", at: t0), r.allow("a", at: t0.addingTimeInterval(2.9)),
                   r.allow("b", at: t0.addingTimeInterval(1)), r.allow("a", at: t0.addingTimeInterval(3))]
    #expect(results == [true, false, true, true])
}

// MARK: - File names

@Test func fileNamesAreSanitised() {
    #expect(LinkFileName.sanitize("report.pdf") == "report.pdf")
    #expect(LinkFileName.sanitize("../../etc/passwd") == "passwd")
    #expect(LinkFileName.sanitize("/Users/x/Desktop/a.txt") == "a.txt")
    #expect(LinkFileName.sanitize("..\\..\\win.ini") == "win.ini")
    #expect(LinkFileName.sanitize("dir:file.txt") == "file.txt")
    #expect(LinkFileName.sanitize(".bash_profile") == "bash_profile")
    #expect(LinkFileName.sanitize("...hidden") == "hidden")
    #expect(LinkFileName.sanitize("a\u{0000}b\u{001B}c.txt") == "abc.txt")
    #expect(LinkFileName.sanitize("photo\u{202E}gpj.app") == "photogpj.app")
    #expect(LinkFileName.sanitize("trailing. . ") == "trailing")
    #expect(LinkFileName.sanitize("..") == "File")
    #expect(LinkFileName.sanitize("") == "File")
    #expect(LinkFileName.sanitize("/") == "File")
    #expect(LinkFileName.sanitize("   ") == "File")
    let long = LinkFileName.sanitize(String(repeating: "x", count: 500) + ".jpeg")
    #expect(long.utf8.count <= 200)
    #expect(long.hasSuffix(".jpeg"))
}

@Test func fileNamesAreDeduplicated() {
    let taken: Set<String> = ["a.txt", "a 2.txt", "README"]
    #expect(LinkFileName.unique("b.txt") { taken.contains($0) } == "b.txt")
    #expect(LinkFileName.unique("a.txt") { taken.contains($0) } == "a 3.txt")
    #expect(LinkFileName.unique("README") { taken.contains($0) } == "README 2")
    #expect(LinkFileName.unique("archive.tar.gz") { $0 == "archive.tar.gz" } == "archive.tar 2.gz")
    #expect(LinkFileName.unique("x") { _ in true } == nil)
}
