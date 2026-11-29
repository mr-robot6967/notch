import CoreServices
import CryptoKit
import Darwin
import Foundation
import Network
import Security
#if canImport(LockWidgetsCore)
import LockWidgetsCore
#endif

// Notch Link networking. Everything in this file runs on one private serial queue; the app only
// sees `LinkEvent`s (delivered on that queue, the app hops to main) and calls the public methods,
// which hop onto the queue themselves. Foundation/Network/Security only, no UI.
//
// Security model:
// • Bonjour advertises only a random device id and a display name, only while the feature is on.
//   Names from Bonjour are only ever used to list nearby Macs, never for paired ones.
// • Every connection is TLS 1.2 ECDHE-PSK (ChaCha20-Poly1305): authenticated by a pre-shared key
//   and forward secret. (Network.framework doesn't do external PSKs with TLS 1.3.) No other suite
//   is allowed.
// • Paired peers: the PSK is the long-term key stored in the Keychain, identity = client id. Inside
//   the tunnel a challenge/response proves which paired peer is talking.
// • Pairing: the server's user picks which nearby Mac it pairs with and shows a code; the code never
//   crosses the network. PSK = HKDF(code, ids). A 6-digit code can be brute-forced from a handshake
//   by an active attacker, so the code only gets the attacker into the tunnel: both sides then run a
//   commit/reveal exchange and BOTH users must confirm a 6-digit check number (SAS) derived from the
//   whole transcript before any key is stored. A man in the middle ends up with different numbers.
// • Strict framing; anything unexpected closes the connection.

struct LinkPeer: Equatable, Sendable, Identifiable {
    let id: String
    /// From Bonjour or the pairing exchange: display only, never trusted for a paired Mac.
    let name: String
}

struct LinkOfferInfo: Equatable, Sendable, Identifiable {
    let id: UUID
    /// The authenticated sender (the app shows its saved name).
    let peerID: String
    let fileName: String
    let size: Int64
}

struct LinkTransferInfo: Equatable, Sendable, Identifiable {
    enum Direction: Sendable { case sending, receiving }
    let id: UUID
    let peerID: String
    let fileName: String
    let direction: Direction
    var fraction: Double
}

/// A check number both users must compare before a pairing is stored.
struct LinkSASPrompt: Equatable, Sendable, Identifiable {
    let id: UUID
    let peerID: String
    /// The name the other Mac gave inside the pairing exchange.
    let peerName: String
    let code: String
    /// This Mac already has a key for that id: confirming replaces it.
    let replacing: Bool
}

enum LinkEvent: Sendable {
    case nearby([LinkPeer])
    case pairing(code: String?, peerID: String?, expires: Date?, lockedUntil: Date?)
    case sas(LinkSASPrompt)
    case sasClosed(UUID)
    case paired(LinkPeer)
    case pairFailed(peerID: String, message: String)
    case poked(peerID: String)
    case pokeSent(peerID: String, ok: Bool)
    case offer(LinkOfferInfo)
    case offerClosed(UUID)
    case transfer(LinkTransferInfo)
    /// A transfer ended. `savedTo` is set for a received file; `message` explains a failure.
    case transferEnded(id: UUID, direction: LinkTransferInfo.Direction, savedTo: URL?, message: String?)
}

/// Where the long-term keys live: Keychain, generic password, service "Notch Link", account = peer id,
/// usable after first unlock, this device only.
enum LinkKeychain {
    static let service = "Notch Link"

    private static func query(_ peerID: String, dataProtection: Bool) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: peerID]
        if dataProtection { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    /// The data-protection keychain needs an entitlement a locally signed app doesn't have; then
    /// the login keychain is used (local only, never synced).
    @discardableResult
    static func save(_ key: SymmetricKey, for peerID: String) -> Bool {
        let data = key.withUnsafeBytes { Data($0) }
        for dp in [true, false] {
            SecItemDelete(query(peerID, dataProtection: dp) as CFDictionary)
            var add = query(peerID, dataProtection: dp)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            add[kSecAttrSynchronizable as String] = false
            add[kSecAttrLabel as String] = "Notch Link"
            let status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecSuccess { return true }
            if status != errSecMissingEntitlement { return false }
        }
        return false
    }

    static func load(_ peerID: String) -> SymmetricKey? {
        for dp in [true, false] {
            var q = query(peerID, dataProtection: dp)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data, data.count == 32 {
                return SymmetricKey(data: data)
            }
        }
        return nil
    }

    static func delete(_ peerID: String) {
        for dp in [true, false] { SecItemDelete(query(peerID, dataProtection: dp) as CFDictionary) }
    }
}

// MARK: - Framed channel

/// Why a channel closed.
enum LinkClose: Equatable {
    case done, tls, network, malformed, timeout, cancelled
}

/// One TLS connection carrying `LinkFrame`s.
final class LinkChannel {
    let connection: NWConnection
    private let queue: DispatchQueue
    private var parser = LinkFrameParser()
    private(set) var closed = false
    private(set) var wasReady = false
    var onReady: (() -> Void)?
    var onFrame: ((LinkFrame) -> Void)?
    var onClose: ((LinkClose) -> Void)?

    init(_ connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, !self.closed else { return }
            switch state {
            case .ready:
                self.wasReady = true
                self.onReady?()
                self.receive()
            case .failed(let error), .waiting(let error):
                // `waiting` would retry forever; a peer that isn't reachable now is an error.
                self.close(Self.reason(error))
            case .cancelled:
                self.close(.cancelled)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private static func reason(_ error: NWError) -> LinkClose {
        if case .tls = error { return .tls }
        return .network
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data, !data.isEmpty {
                do {
                    for frame in try self.parser.append(data) {
                        guard !self.closed else { return }
                        self.onFrame?(frame)
                    }
                } catch {
                    self.close(.malformed)
                    return
                }
            }
            if let error { self.close(Self.reason(error)); return }
            if isComplete { self.close(.done); return }
            if !self.closed { self.receive() }
        }
    }

    func send(_ type: LinkMessageType, _ payload: Data = Data(), then: (() -> Void)? = nil) {
        guard !closed else { return }
        connection.send(content: LinkFrame(type: type, payload: payload).encoded(), completion: .contentProcessed { [weak self] error in
            guard let self, !self.closed else { return }
            if let error { self.close(Self.reason(error)); return }
            then?()
        })
    }

    func send<T: Encodable>(_ type: LinkMessageType, json: T, then: (() -> Void)? = nil) {
        guard let data = try? JSONEncoder().encode(json), data.count <= NotchLink.maxPayload else { close(.malformed); return }
        send(type, data, then: then)
    }

    func close(_ reason: LinkClose) {
        guard !closed else { return }
        closed = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        let handler = onClose
        onReady = nil; onFrame = nil; onClose = nil
        handler?(reason)
    }
}

// MARK: - Engine

final class LinkEngine: @unchecked Sendable {
    let queue = DispatchQueue(label: "com.k2a.notch.link", qos: .userInitiated)
    private let onEvent: @Sendable (LinkEvent) -> Void
    private let downloadDir: URL
    /// Loopback-only parameters for the test harness.
    var loopbackOnly = false

    // Everything below is touched only on `queue`.
    private var running = false
    private var deviceID = ""
    private var name = ""
    private var keys: [String: SymmetricKey] = [:]
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var nearby: [String: (peer: LinkPeer, endpoint: NWEndpoint)] = [:]
    private var pairing = PairingWindow()
    /// The one nearby Mac the shown code is for (it alone gets a pairing PSK).
    private var pairingTarget: String?
    private var pairingTimer: DispatchWorkItem?
    /// Failed pairing attempts per source address (the window also has a global cap).
    private var addressLimiters: [String: AttemptLimiter] = [:]
    private var clientLimiters: [String: AttemptLimiter] = [:]
    private var pokeLimiter = RateLimiter(interval: NotchLink.pokeInterval)
    private var inbound: [ObjectIdentifier: InboundSession] = [:]
    private var outbound: [UUID: OutboundSession] = [:]
    private var restartWork: DispatchWorkItem?
    private var lastListenerStart = Date.distantPast
    private var lastNearby: [LinkPeer] = []
    private var missingSince: [String: Date] = [:]

    static let maxInbound = 8
    static let maxNearby = 64
    static let nearbyGrace: TimeInterval = 8
    /// Listener restarts are coalesced to at most one per this many seconds.
    static let minRestartInterval: TimeInterval = 2
    /// TCP + TLS must be up within this long.
    static let handshakeTimeout: TimeInterval = 5

    init(downloadDir: URL, onEvent: @escaping @Sendable (LinkEvent) -> Void) {
        self.downloadDir = downloadDir
        self.onEvent = onEvent
    }

    /// The only cipher suite allowed: TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256 (0xCCAC).
    /// `tls_ciphersuite_t` has no named case for the PSK suites, so it's built from the SDK's
    /// CipherSuite.h constant. The imported C enum accepts any raw value; the initializer is only
    /// failable in its Swift signature.
    static let cipherSuite: tls_ciphersuite_t = {
        guard let suite = tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)) else {
            preconditionFailure("tls_ciphersuite_t rejected 0xCCAC")
        }
        return suite
    }()

    // MARK: Public (any thread)

    /// Starts advertising, browsing and listening. Keys for `pairedIDs` are read from the Keychain.
    func start(deviceID: String, name: String, pairedIDs: [String]) {
        queue.async {
            self.stopLocked()
            guard LinkValidation.isValidDeviceID(deviceID) else { return }
            self.deviceID = deviceID
            self.name = LinkValidation.cleanName(name) ?? "Mac"
            self.keys = [:]
            for id in pairedIDs where LinkValidation.isValidDeviceID(id) {
                if let key = LinkKeychain.load(id) { self.keys[id] = key }
            }
            self.running = true
            self.sweepPartials()
            self.startListener()
            self.startBrowser()
        }
    }

    func stop() { queue.async { self.stopLocked() } }

    func setName(_ newName: String) {
        queue.async {
            guard let clean = LinkValidation.cleanName(newName), clean != self.name else { return }
            self.name = clean
            if self.running { self.restartListenerSoon() }
        }
    }

    /// Shows a code for one nearby Mac to pair with (2 minutes, single use).
    func openPairing(for peerID: String) {
        queue.async {
            guard self.running, self.nearby[peerID] != nil else { return }
            self.endPairingWindow()
            if self.pairing.open(at: Date()) != nil {
                self.pairingTarget = peerID
                self.schedulePairingExpiry()
                self.restartListenerSoon()
            }
            self.publishPairing()
        }
    }

    func closePairing() {
        queue.async {
            self.endPairingWindow()
            self.publishPairing()
        }
    }

    func pair(with peerID: String, code: String) {
        queue.async { self.startOutbound(.pair(code: code), to: peerID) }
    }

    /// The local user's answer to a check-number prompt.
    func confirmSAS(_ id: UUID, match: Bool) {
        queue.async {
            if let out = self.outbound[id] { out.userConfirmed(match); return }
            self.inbound.values.first { $0.sasID == id }?.userConfirmed(match)
        }
    }

    func poke(_ peerID: String) {
        queue.async { self.startOutbound(.poke, to: peerID) }
    }

    @discardableResult
    func send(file: URL, to peerID: String) -> UUID {
        let id = UUID()
        queue.async { self.startOutbound(.file(file), to: peerID, id: id) }
        return id
    }

    func respond(to offerID: UUID, accept: Bool) {
        queue.async { self.inbound.values.first { $0.offerID == offerID }?.respond(accept: accept) }
    }

    func cancelTransfer(_ id: UUID) {
        queue.async {
            if let out = self.outbound[id] { out.cancel(); return }
            self.inbound.values.first { $0.offerID == id }?.channel.close(.cancelled)
        }
    }

    /// Removes a peer: its key is deleted and every connection to or from it is cut, whatever state
    /// it's in (from its hello onward).
    func forget(_ peerID: String) {
        queue.async {
            LinkKeychain.delete(peerID)
            self.keys[peerID] = nil
            self.clientLimiters[peerID] = nil
            for s in Array(self.inbound.values) where s.claimedPeerID == peerID { s.channel.close(.cancelled) }
            for s in Array(self.outbound.values) where s.peer.id == peerID { s.cancel() }
            if self.pairingTarget == peerID { self.endPairingWindow(); self.publishPairing() }
            if self.running { self.restartListenerSoon() }
        }
    }

    // MARK: Lifecycle (queue)

    private func stopLocked() {
        running = false
        restartWork?.cancel(); restartWork = nil
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        for s in Array(inbound.values) { s.channel.close(.cancelled) }
        for s in Array(outbound.values) { s.cancel() }
        inbound = [:]
        outbound = [:]
        nearby = [:]
        missingSince = [:]
        keys = [:]
        endPairingWindow()
        publishNearby()
        publishPairing()
    }

    fileprivate func emit(_ event: LinkEvent) { onEvent(event) }

    /// TLS 1.2 with only ECDHE-PSK-ChaCha20 and the given PSKs.
    private func parameters(psks: [(SymmetricKey, String)]) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        for (key, identity) in psks {
            let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
            let idData = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
            sec_protocol_options_add_pre_shared_key(sec, keyData as __DispatchData, idData as __DispatchData)
        }
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(sec, Self.cipherSuite)
        // There are no certificates in this protocol: refuse any that's ever presented.
        sec_protocol_options_set_verify_block(sec, { _, _, complete in complete(false) }, queue)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(Self.handshakeTimeout)
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        let params = NWParameters(tls: tls, tcp: tcp)
        params.includePeerToPeer = false
        params.prohibitedInterfaceTypes = [.cellular]
        params.acceptLocalOnly = true
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        return params
    }

    /// Coalesced, and at most one restart every `minRestartInterval` seconds.
    private func restartListenerSoon() {
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.startListener() }
        restartWork = work
        let wait = max(0.25, Self.minRestartInterval - Date().timeIntervalSince(lastListenerStart))
        queue.asyncAfter(deadline: .now() + wait, execute: work)
    }

    /// (Re)creates the listener with one PSK per paired peer, plus one pairing PSK while a code is
    /// shown. Accepted connections are independent of the listener, so a restart doesn't cut transfers.
    private func startListener() {
        listener?.cancel(); listener = nil
        guard running else { return }
        lastListenerStart = Date()
        var psks = keys.map { ($0.value, $0.key) }
        if let code = pairing.activeCode(at: Date()), let target = pairingTarget {
            psks.append((LinkCrypto.pairingKey(code: code, client: target, server: deviceID), "pair:" + target))
        }
        guard let l = try? NWListener(using: parameters(psks: psks)) else { retryLater(); return }
        var txt = NWTXTRecord()
        txt["id"] = deviceID
        txt["name"] = name
        l.service = NWListener.Service(name: deviceID, type: NotchLink.serviceType, domain: "local.", txtRecord: txt)
        l.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self, let l, self.listener === l else { return }
            if case .failed = state { self.listener = nil; l.cancel(); self.retryLater() }
        }
        listener = l
        l.start(queue: queue)
    }

    private func retryLater() {
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.running, self.listener == nil else { return }
            self.startListener()
        }
    }

    private func startBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = false
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: NotchLink.serviceType, domain: "local."), using: params)
        b.browseResultsChangedHandler = { [weak self, weak b] results, _ in
            guard let self, let b, self.browser === b else { return }
            self.updateNearby(results)
        }
        b.stateUpdateHandler = { [weak self, weak b] state in
            guard let self, let b, self.browser === b else { return }
            if case .failed = state {
                b.cancel()
                self.browser = nil
                self.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
                    guard let self, self.running, self.browser == nil else { return }
                    self.startBrowser()
                }
            }
        }
        browser = b
        b.start(queue: queue)
    }

    private func updateNearby(_ results: Set<NWBrowser.Result>) {
        var found: [String: (peer: LinkPeer, endpoint: NWEndpoint)] = [:]
        for result in results {
            guard found.count < Self.maxNearby else { break }
            guard case .service = result.endpoint, case .bonjour(let txt) = result.metadata,
                  let id = txt["id"], LinkValidation.isValidDeviceID(id), id != deviceID else { continue }
            let name = txt["name"].flatMap(LinkValidation.cleanName) ?? "Mac"
            found[id] = (LinkPeer(id: id, name: name), result.endpoint)
        }
        // A Mac re-registering its service (it restarts its listener when pairings change) briefly
        // disappears; keep it for a few seconds so that blip doesn't break a send.
        let now = Date()
        for id in found.keys { missingSince[id] = nil }
        for (id, entry) in nearby where found[id] == nil && found.count < Self.maxNearby {
            if missingSince[id] == nil { missingSince[id] = now }
            if let since = missingSince[id], now.timeIntervalSince(since) < Self.nearbyGrace { found[id] = entry }
        }
        missingSince = missingSince.filter { found[$0.key] != nil }
        if !missingSince.isEmpty {
            queue.asyncAfter(deadline: .now() + Self.nearbyGrace + 0.1) { [weak self] in
                guard let self, self.running, let b = self.browser else { return }
                self.updateNearby(b.browseResults)
            }
        }
        nearby = found
        publishNearby()
    }

    private func publishNearby() {
        let list = nearby.values.map(\.peer).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard list != lastNearby else { return }
        lastNearby = list
        emit(.nearby(list))
    }

    // MARK: Pairing window (queue)

    private func schedulePairingExpiry() {
        pairingTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.endPairingWindow()
            self.publishPairing()
        }
        pairingTimer = work
        queue.asyncAfter(deadline: .now() + NotchLink.codeLifetime, execute: work)
    }

    private func endPairingWindow() {
        let wasOpen = pairing.code != nil
        pairing.close()
        pairingTimer?.cancel(); pairingTimer = nil
        pairingTarget = nil
        if wasOpen && running { restartListenerSoon() }
    }

    fileprivate func publishPairing() {
        let now = Date()
        let code = pairing.activeCode(at: now)
        emit(.pairing(code: code, peerID: code == nil ? nil : pairingTarget,
                      expires: code == nil ? nil : pairing.expiresAt,
                      lockedUntil: pairing.isLocked(at: now) ? pairing.lockedUntil : nil))
    }

    /// A wrong attempt from `address` while a code is shown: counts for that address (which is
    /// shut out after 5) and toward the window's global cap (code burned after 10).
    fileprivate func pairingFailedAttempt(from address: String) {
        guard pairing.code != nil else { return }
        let now = Date()
        var limiter = addressLimiters[address] ?? AttemptLimiter()
        limiter.recordFailure(at: now)
        addressLimiters[address] = limiter
        if addressLimiters.count > 256 { addressLimiters = addressLimiters.filter { $0.value.isLocked(at: now) } }
        pairing.recordFailure(at: now)
        if pairing.code == nil { endPairingWindow() }
        publishPairing()
    }

    /// The code is used up and pairing closes. Only a successful pairing resets the failure count;
    /// a mismatch, cancel, timeout or dropped connection keeps it.
    fileprivate func burnPairingCode(success: Bool) {
        if success { pairing.consume() } else { pairing.close() }
        endPairingWindow()
        publishPairing()
    }

    // MARK: Inbound (queue)

    private func accept(_ connection: NWConnection) {
        guard running, inbound.count < Self.maxInbound, let address = Self.localAddress(connection.endpoint) else {
            connection.cancel()
            return
        }
        // An address that kept failing while a code is shown is shut out for a minute.
        if pairing.code != nil, addressLimiters[address]?.isLocked(at: Date()) == true {
            connection.cancel()
            return
        }
        let session = InboundSession(engine: self, channel: LinkChannel(connection, queue: queue), address: address)
        inbound[ObjectIdentifier(session)] = session
        session.start()
    }

    /// The remote address if it's on the local network, else nil.
    private static func localAddress(_ endpoint: NWEndpoint) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        let text: String
        switch host {
        case .ipv4(let a): text = "\(a)"
        case .ipv6(let a): text = "\(a)"
        default: return nil
        }
        return LinkValidation.isLocalAddress(text) ? text : nil
    }

    fileprivate func removeInbound(_ session: InboundSession) { inbound[ObjectIdentifier(session)] = nil }

    fileprivate var ownID: String { deviceID }
    fileprivate var ownName: String { name }
    fileprivate func key(for peer: String) -> SymmetricKey? { keys[peer] }
    fileprivate var activePairingCode: String? { pairing.activeCode(at: Date()) }
    fileprivate var currentPairingTarget: String? { pairingTarget }
    fileprivate func allowPoke(from peer: String) -> Bool { pokeLimiter.allow(peer, at: Date()) }
    fileprivate var receiveDir: URL { downloadDir }
    fileprivate var isBusyReceiving: Bool { inbound.values.contains { $0.offerID != nil } }
    /// Only one pairing exchange at a time.
    fileprivate var isPairingBusy: Bool { inbound.values.contains { $0.inPairing } || outbound.values.contains { $0.inPairing } }

    /// A pairing both users confirmed: keep the key and let paired connections through.
    fileprivate func storePairing(_ peer: LinkPeer, key: SymmetricKey) -> Bool {
        guard LinkKeychain.save(key, for: peer.id) else { return false }
        keys[peer.id] = key
        clientLimiters[peer.id] = nil
        emit(.paired(peer))
        restartListenerSoon()
        return true
    }

    /// Leftovers of transfers cut short by a crash (nothing is in flight at start).
    private func sweepPartials() {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: downloadDir.path) else { return }
        for f in files where f.hasPrefix(".notchlink-") && f.hasSuffix(".partial") {
            unlink(downloadDir.appendingPathComponent(f).path)
        }
    }

    // MARK: Outbound (queue)

    enum Action {
        case pair(code: String)
        case poke
        case file(URL)
    }

    private func startOutbound(_ action: Action, to peerID: String, id: UUID = UUID()) {
        guard running, let target = nearby[peerID] else {
            failOutbound(action, peerID: peerID, id: id, message: "Not nearby")
            return
        }
        let psk: (SymmetricKey, String)
        switch action {
        case .pair(let code):
            let now = Date()
            var limiter = clientLimiters[peerID] ?? AttemptLimiter()
            guard !limiter.isLocked(at: now) else {
                emit(.pairFailed(peerID: peerID, message: "Too many tries. Wait a minute."))
                return
            }
            guard !isPairingBusy else {
                emit(.pairFailed(peerID: peerID, message: "Finish the other pairing first."))
                return
            }
            guard LinkCrypto.isValidCode(code) else {
                limiter.recordFailure(at: now)
                clientLimiters[peerID] = limiter
                emit(.pairFailed(peerID: peerID, message: "Enter the 6-digit code."))
                return
            }
            psk = (LinkCrypto.pairingKey(code: code, client: deviceID, server: peerID), "pair:" + deviceID)
        case .poke, .file:
            guard let key = keys[peerID] else { failOutbound(action, peerID: peerID, id: id, message: "Not paired"); return }
            psk = (key, deviceID)
        }
        let session = OutboundSession(engine: self, id: id, action: action, peer: target.peer, psk: psk.0)
        outbound[id] = session
        let endpoint = target.endpoint
        session.start { [unowned self] in
            LinkChannel(NWConnection(to: endpoint, using: self.parameters(psks: [psk])), queue: self.queue) // fresh per attempt
        }
    }

    private func failOutbound(_ action: Action, peerID: String, id: UUID, message: String) {
        switch action {
        case .pair: emit(.pairFailed(peerID: peerID, message: message))
        case .poke: emit(.pokeSent(peerID: peerID, ok: false))
        case .file: emit(.transferEnded(id: id, direction: .sending, savedTo: nil, message: message))
        }
    }

    fileprivate func removeOutbound(_ id: UUID) { outbound[id] = nil }

    fileprivate func clientPairingFailure(_ peerID: String, message: String) {
        var limiter = clientLimiters[peerID] ?? AttemptLimiter()
        let locked = limiter.recordFailure(at: Date())
        clientLimiters[peerID] = limiter
        emit(.pairFailed(peerID: peerID, message: locked ? "Too many tries. Wait a minute." : message))
    }
}

// MARK: - Pairing confirmation (shared by both sides)

/// The check-number stage: the key is stored only once the local user pressed Match AND the
/// peer's confirmation MAC (sent after its user pressed Match) verified.
private struct SASStage {
    let prompt: LinkSASPrompt
    let peer: LinkPeer
    let key: SymmetricKey
    let transcript: Data
    /// Set before our confirm is sent, so a second Match can't send another.
    var confirmSent = false
    var localConfirmed = false
    var peerConfirmed = false
}

// MARK: - Inbound session (server side)

private final class InboundSession {
    enum State {
        case start
        case awaitingProof(peer: LinkPeer, nonce: Data, key: SymmetricKey)
        case authed(LinkPeer)
        case pairAwaitingNonce(peer: LinkPeer, ephC: Data, mine: Curve25519.KeyAgreement.PrivateKey, nonceS: Data, names: (c: String, s: String))
        case pairSAS(SASStage)
        case offered(LinkPeer, LinkOffer)
        case receiving(LinkPeer, LinkOffer, Receiver)
        case finished
    }

    unowned let engine: LinkEngine
    let channel: LinkChannel
    let address: String
    private var state = State.start
    private var deadline: DispatchWorkItem?
    private(set) var offerID: UUID?
    /// The id the client claimed in its hello / pairHello (tracked from the first message, so
    /// Forget can cut the session in any state).
    private(set) var claimedPeerID: String?
    private var lastProgress = Date.distantPast
    private var lastFraction = 0.0

    var sasID: UUID? { if case .pairSAS(let s) = state { return s.prompt.id }; return nil }
    var inPairing: Bool {
        switch state {
        case .pairAwaitingNonce, .pairSAS: return true
        default: return false
        }
    }

    init(engine: LinkEngine, channel: LinkChannel, address: String) {
        self.engine = engine
        self.channel = channel
        self.address = address
    }

    func start() {
        channel.onReady = { [weak self] in self?.arm(15) } // authentication after the handshake
        channel.onFrame = { [weak self] frame in self?.handle(frame) }
        channel.onClose = { [weak self] reason in self?.closed(reason) }
        arm(LinkEngine.handshakeTimeout)
        channel.start()
    }

    private func arm(_ seconds: TimeInterval, _ onTimeout: (() -> Void)? = nil) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let onTimeout { onTimeout() } else { self.channel.close(.timeout) }
        }
        deadline = work
        engine.queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fail() { channel.close(.malformed) }

    private func handle(_ frame: LinkFrame) {
        switch (state, frame.type) {
        case (.start, .hello):
            guard let hello = LinkValidation.hello(frame.payload) else { return fail() }
            claimedPeerID = hello.id
            guard let key = engine.key(for: hello.id) else { return fail() }
            let nonce = LinkCrypto.nonce()
            // The name in hello is ignored: the app shows the name saved when pairing.
            state = .awaitingProof(peer: LinkPeer(id: hello.id, name: ""), nonce: nonce, key: key)
            channel.send(.challenge, nonce)

        case (.awaitingProof(let peer, let nonce, let key), .proof):
            let fields = [nonce, Data(peer.id.utf8), Data(engine.ownID.utf8)]
            guard LinkCrypto.verify(frame.payload, key, "auth-client", fields) else { return fail() }
            state = .authed(peer)
            arm(30)
            channel.send(.welcome, LinkCrypto.mac(key, "auth-server", fields))

        case (.authed(let peer), .poke):
            state = .finished
            if engine.allowPoke(from: peer.id) { engine.emit(.poked(peerID: peer.id)) }
            channel.close(.done)

        case (.authed(let peer), .offer):
            guard let offer = LinkValidation.offer(frame.payload) else { return fail() }
            // One offer at a time, and only when there's room for it.
            guard !engine.isBusyReceiving, Receiver.hasSpace(for: offer.size, in: engine.receiveDir) else {
                state = .finished
                channel.send(.decline) { [weak self] in self?.channel.close(.done) }
                return
            }
            let id = UUID()
            offerID = id
            state = .offered(peer, offer)
            engine.emit(.offer(LinkOfferInfo(id: id, peerID: peer.id, fileName: LinkFileName.sanitize(offer.name), size: offer.size)))
            arm(NotchLink.offerTimeout) { [weak self] in self?.respond(accept: false) }

        case (.receiving(let peer, let offer, let receiver), .chunk):
            arm(30)
            guard receiver.write(frame.payload, limit: offer.size) else { return fail() }
            progress(peer: peer, offer: offer, received: receiver.received)

        case (.receiving(let peer, let offer, let receiver), .end):
            guard receiver.received == offer.size, let url = receiver.finish(name: offer.name) else { return fail() }
            state = .finished
            deadline?.cancel()
            let id = offerID ?? UUID()
            offerID = nil
            engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: url.lastPathComponent, direction: .receiving, fraction: 1)))
            engine.emit(.transferEnded(id: id, direction: .receiving, savedTo: url, message: nil))
            channel.send(.received) { [weak self] in self?.channel.close(.done) }

        case (.start, .pairHello):
            handlePairHello(frame.payload)

        case (.pairAwaitingNonce(let peer, let ephC, let mine, let nonceS, let names), .pairNonce):
            let me = engine.ownID
            let ephS = mine.publicKey.rawRepresentation
            guard let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephC),
                  let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs) else { return fail() }
            let t = LinkCrypto.transcript(client: peer.id, server: me, ephC: ephC, ephS: ephS, nonceC: frame.payload, nonceS: nonceS,
                                          nameC: names.c, nameS: names.s)
            let key = LinkCrypto.longTermKey(shared: shared, transcript: t, client: peer.id, server: me)
            let prompt = LinkSASPrompt(id: UUID(), peerID: peer.id, peerName: peer.name, code: LinkCrypto.sas(transcript: t),
                                       replacing: engine.key(for: peer.id) != nil)
            state = .pairSAS(SASStage(prompt: prompt, peer: peer, key: key, transcript: t))
            channel.send(.pairReveal, nonceS)
            engine.emit(.sas(prompt))
            arm(NotchLink.sasTimeout) // no answer = cancel

        case (.pairSAS(var stage), .pairConfirm):
            guard !stage.peerConfirmed, LinkCrypto.verify(frame.payload, stage.key, "pair-confirm-c", [stage.transcript]) else { return fail() }
            stage.peerConfirmed = true
            state = .pairSAS(stage)
            completeIfConfirmed()

        default:
            fail()
        }
    }

    private func handlePairHello(_ payload: Data) {
        // Only the Mac the user chose, only while its code is shown, one pairing at a time.
        guard let code = engine.activePairingCode, let target = engine.currentPairingTarget, !engine.isPairingBusy else { return fail() }
        guard let hello = LinkValidation.pairMessage(payload, reply: false) else {
            engine.pairingFailedAttempt(from: address)
            return fail()
        }
        claimedPeerID = hello.id
        let me = engine.ownID
        let pairingKey = LinkCrypto.pairingKey(code: code, client: hello.id, server: me)
        guard hello.id == target,
              LinkCrypto.verify(hello.mac, pairingKey, "pair-hello", [Data(hello.id.utf8), Data(me.utf8), hello.eph]),
              (try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hello.eph)) != nil else {
            engine.pairingFailedAttempt(from: address)
            return fail()
        }
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let ephS = mine.publicKey.rawRepresentation
        let nonceS = LinkCrypto.nonce()
        // The names exactly as sent (theirs as received) go into the commitment and transcript.
        let myName = engine.ownName
        let commit = LinkCrypto.commitment(client: hello.id, server: me, ephC: hello.eph, ephS: ephS, nonceS: nonceS,
                                           nameC: hello.name, nameS: myName)
        let mac = LinkCrypto.mac(pairingKey, "pair-reply", [Data(hello.id.utf8), Data(me.utf8), hello.eph, ephS, commit])
        let peer = LinkPeer(id: hello.id, name: LinkValidation.cleanName(hello.name) ?? "Mac")
        state = .pairAwaitingNonce(peer: peer, ephC: hello.eph, mine: mine, nonceS: nonceS, names: (hello.name, myName))
        channel.send(.pairReply, json: LinkPairMessage(id: me, name: myName, eph: ephS, commit: commit, mac: mac))
    }

    /// The local user's answer to the check number.
    func userConfirmed(_ match: Bool) {
        guard case .pairSAS(var stage) = state, !stage.confirmSent else { return }
        guard match else { return channel.close(.cancelled) }
        stage.confirmSent = true
        state = .pairSAS(stage)
        channel.send(.pairConfirm, LinkCrypto.mac(stage.key, "pair-confirm-s", [stage.transcript])) { [weak self] in
            guard let self, case .pairSAS(var s) = self.state else { return }
            s.localConfirmed = true
            self.state = .pairSAS(s)
            self.completeIfConfirmed()
        }
    }

    private func completeIfConfirmed() {
        guard case .pairSAS(let stage) = state, stage.localConfirmed, stage.peerConfirmed else { return }
        state = .finished
        deadline?.cancel()
        engine.emit(.sasClosed(stage.prompt.id))
        engine.burnPairingCode(success: true) // single use
        guard engine.storePairing(stage.peer, key: stage.key) else { return fail() }
        channel.close(.done)
    }

    func respond(accept: Bool) {
        guard case .offered(let peer, let offer) = state, let id = offerID else { return }
        engine.emit(.offerClosed(id))
        guard accept, let receiver = Receiver(dir: engine.receiveDir) else {
            state = .finished
            offerID = nil
            deadline?.cancel()
            if accept { engine.emit(.transferEnded(id: id, direction: .receiving, savedTo: nil, message: "Couldn't save the file")) }
            channel.send(.decline) { [weak self] in self?.channel.close(.done) }
            return
        }
        state = .receiving(peer, offer, receiver)
        arm(30)
        engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: LinkFileName.sanitize(offer.name), direction: .receiving, fraction: 0)))
        channel.send(.accept)
    }

    private func progress(peer: LinkPeer, offer: LinkOffer, received: Int64) {
        guard let id = offerID, offer.size > 0 else { return }
        let fraction = Double(received) / Double(offer.size)
        let now = Date()
        guard fraction - lastFraction >= 0.01 || now.timeIntervalSince(lastProgress) > 0.2 else { return }
        lastFraction = fraction
        lastProgress = now
        engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: LinkFileName.sanitize(offer.name), direction: .receiving, fraction: fraction)))
    }

    private func closed(_ reason: LinkClose) {
        deadline?.cancel()
        // A failed handshake while a code is shown counts as a wrong attempt from that address.
        if reason == .tls, !channel.wasReady { engine.pairingFailedAttempt(from: address) }
        switch state {
        case .pairAwaitingNonce(let peer, _, _, _, _):
            engine.burnPairingCode(success: false)
            engine.emit(.pairFailed(peerID: peer.id, message: "Pairing cancelled."))
        case .pairSAS(let stage):
            // Mismatch, cancel or timeout on either Mac: the code is used up.
            engine.burnPairingCode(success: false)
            engine.emit(.sasClosed(stage.prompt.id))
            engine.emit(.pairFailed(peerID: stage.peer.id, message: reason == .timeout ? "Not confirmed in time." : "Pairing cancelled."))
        case .offered:
            if let id = offerID { engine.emit(.offerClosed(id)) }
        case .receiving(_, _, let receiver):
            receiver.discard()
            if let id = offerID {
                engine.emit(.transferEnded(id: id, direction: .receiving, savedTo: nil, message: reason == .cancelled ? "Cancelled" : "Transfer failed"))
            }
        default:
            break
        }
        offerID = nil
        state = .finished
        engine.removeInbound(self)
    }
}

// MARK: - Receiving a file

/// Streams one file to a hidden partial file in the download folder, quarantined from the first
/// byte, then renames it to a sanitised, unique name. Deleted on any failure.
private final class Receiver {
    let dir: URL
    let partial: URL
    private var handle: FileHandle?
    private(set) var received: Int64 = 0

    static func hasSpace(for size: Int64, in dir: URL) -> Bool {
        let probe = FileManager.default.fileExists(atPath: dir.path) ? dir : dir.deletingLastPathComponent()
        guard let free = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        else { return false } // can't tell: decline rather than risk filling the disk
        return free > size + 200 * 1024 * 1024
    }

    init?(dir: URL) {
        let fm = FileManager.default
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return nil }
        // The folder must be a real directory, not a symlink planted somewhere else.
        var st = stat()
        guard lstat(dir.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
        self.dir = dir
        partial = dir.appendingPathComponent(".notchlink-\(UUID().uuidString).partial")
        let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard Self.quarantine(partial, fd: fd) else { discard(); return nil }
    }

    /// Marks the file like a browser download so Gatekeeper checks it before it can run.
    private static func quarantine(_ url: URL, fd: Int32) -> Bool {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Notch",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
        var u = url
        if (try? u.setResourceValues(values)) != nil { return true }
        let stamp = String(format: "%x", Int(Date().timeIntervalSince1970))
        let value = "0083;\(stamp);Notch;\(UUID().uuidString)"
        return value.withCString { fsetxattr(fd, "com.apple.quarantine", $0, strlen($0), 0, 0) } == 0
    }

    func write(_ data: Data, limit: Int64) -> Bool {
        guard let handle, received + Int64(data.count) <= limit else { return false }
        do { try handle.write(contentsOf: data) } catch { return false }
        received += Int64(data.count)
        return true
    }

    /// Closes the file and gives it its final name. nil (and the partial deleted) on failure.
    func finish(name: String) -> URL? {
        guard let handle else { return nil }
        do {
            try handle.synchronize()
            fchmod(handle.fileDescriptor, 0o644)
            try handle.close()
        } catch { discard(); return nil }
        self.handle = nil
        let clean = LinkFileName.sanitize(name)
        for _ in 0..<5 {
            guard let finalName = LinkFileName.unique(clean, exists: { candidate in
                var st = stat()
                return lstat(self.dir.appendingPathComponent(candidate).path, &st) == 0
            }) else { break }
            let target = dir.appendingPathComponent(finalName)
            if renamex_np(partial.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            if errno != EEXIST { break }
        }
        discard()
        return nil
    }

    func discard() {
        try? handle?.close()
        handle = nil
        unlink(partial.path)
    }
}


// MARK: - Outbound session (client side)

private final class OutboundSession {
    enum State {
        case connecting
        case awaitingChallenge
        case awaitingWelcome(nonce: Data)
        case pairAwaitingReply(Curve25519.KeyAgreement.PrivateKey, myName: String)
        case pairAwaitingReveal(mine: Curve25519.KeyAgreement.PrivateKey, ephS: Data, commit: Data, nonceC: Data, names: (c: String, s: String))
        case pairSAS(SASStage)
        case awaitingDecision
        case sending
        case awaitingReceipt
        case finished
    }

    unowned let engine: LinkEngine
    let id: UUID
    let action: LinkEngine.Action
    let peer: LinkPeer
    let psk: SymmetricKey
    private(set) var channel: LinkChannel?
    private var state = State.connecting
    private var deadline: DispatchWorkItem?
    private var succeeded = false
    // File sending.
    private var file: FileHandle?
    private var fileSize: Int64 = 0
    private var sent: Int64 = 0
    private var fileName = ""
    private var lastProgress = Date.distantPast
    private var lastFraction = 0.0

    var inPairing: Bool { if case .pair = action { return true }; return false }

    init(engine: LinkEngine, id: UUID, action: LinkEngine.Action, peer: LinkPeer, psk: SymmetricKey) {
        self.engine = engine
        self.id = id
        self.action = action
        self.peer = peer
        self.psk = psk
    }

    private var makeChannel: (() -> LinkChannel)?
    private var retried = false

    func start(_ makeChannel: @escaping () -> LinkChannel) {
        self.makeChannel = makeChannel
        if case .file(let url) = action {
            guard prepareFile(url) else {
                finish("Can't read this file")
                engine.removeOutbound(id)
                return
            }
            engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: fileName, direction: .sending, fraction: 0)))
        }
        connect()
    }

    private func connect() {
        guard let makeChannel else { return }
        let channel = makeChannel()
        self.channel = channel
        state = .connecting
        channel.onReady = { [weak self] in self?.ready() }
        channel.onFrame = { [weak self] frame in self?.handle(frame) }
        channel.onClose = { [weak self] reason in self?.closed(reason) }
        arm(LinkEngine.handshakeTimeout) // a wrong pairing code can leave the connection stuck here
        channel.start()
    }

    /// Cancels from the app (or Forget): no retry.
    func cancel() {
        makeChannel = nil
        if let channel { channel.close(.cancelled) } else { closed(.cancelled) }
    }

    private func prepareFile(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, Int64(size) <= NotchLink.maxFileSize,
              let handle = try? FileHandle(forReadingFrom: resolved) else { return false }
        file = handle
        fileSize = Int64(size)
        fileName = LinkFileName.sanitize(url.lastPathComponent)
        return true
    }

    private func arm(_ seconds: TimeInterval) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.channel?.close(.timeout) }
        deadline = work
        engine.queue.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private var me: String { engine.ownID }

    private func ready() {
        guard let channel else { return }
        arm(15)
        switch action {
        case .pair:
            let eph = Curve25519.KeyAgreement.PrivateKey()
            let pub = eph.publicKey.rawRepresentation
            let mac = LinkCrypto.mac(psk, "pair-hello", [Data(me.utf8), Data(peer.id.utf8), pub])
            let myName = engine.ownName
            state = .pairAwaitingReply(eph, myName: myName)
            channel.send(.pairHello, json: LinkPairMessage(id: me, name: myName, eph: pub, mac: mac))
        case .poke, .file:
            state = .awaitingChallenge
            channel.send(.hello, json: LinkHello(id: me, name: engine.ownName))
        }
    }

    private func handle(_ frame: LinkFrame) {
        guard let channel else { return }
        switch (state, frame.type) {
        case (.awaitingChallenge, .challenge):
            let nonce = frame.payload
            state = .awaitingWelcome(nonce: nonce)
            channel.send(.proof, LinkCrypto.mac(psk, "auth-client", [nonce, Data(me.utf8), Data(peer.id.utf8)]))

        case (.awaitingWelcome(let nonce), .welcome):
            guard LinkCrypto.verify(frame.payload, psk, "auth-server", [nonce, Data(me.utf8), Data(peer.id.utf8)]) else {
                return channel.close(.malformed)
            }
            authenticated()

        case (.pairAwaitingReply(let mine, let myName), .pairReply):
            let ephC = mine.publicKey.rawRepresentation
            guard let reply = LinkValidation.pairMessage(frame.payload, reply: true), reply.id == peer.id, let commit = reply.commit,
                  LinkCrypto.verify(reply.mac, psk, "pair-reply", [Data(me.utf8), Data(peer.id.utf8), ephC, reply.eph, commit]) else {
                return channel.close(.malformed)
            }
            // Our nonce goes out only now, after the server committed to its own.
            let nonceC = LinkCrypto.nonce()
            state = .pairAwaitingReveal(mine: mine, ephS: reply.eph, commit: commit, nonceC: nonceC, names: (myName, reply.name))
            channel.send(.pairNonce, nonceC)

        case (.pairAwaitingReveal(let mine, let ephS, let commit, let nonceC, let names), .pairReveal):
            let ephC = mine.publicKey.rawRepresentation
            let nonceS = frame.payload
            let name = LinkValidation.cleanName(names.s) ?? peer.name
            guard LinkCrypto.commitment(client: me, server: peer.id, ephC: ephC, ephS: ephS, nonceS: nonceS,
                                        nameC: names.c, nameS: names.s) == commit,
                  let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephS),
                  let shared = try? mine.sharedSecretFromKeyAgreement(with: theirs) else {
                return channel.close(.malformed)
            }
            let t = LinkCrypto.transcript(client: me, server: peer.id, ephC: ephC, ephS: ephS, nonceC: nonceC, nonceS: nonceS,
                                          nameC: names.c, nameS: names.s)
            let key = LinkCrypto.longTermKey(shared: shared, transcript: t, client: me, server: peer.id)
            let prompt = LinkSASPrompt(id: id, peerID: peer.id, peerName: name, code: LinkCrypto.sas(transcript: t),
                                       replacing: engine.key(for: peer.id) != nil)
            state = .pairSAS(SASStage(prompt: prompt, peer: LinkPeer(id: peer.id, name: name), key: key, transcript: t))
            engine.emit(.sas(prompt))
            arm(NotchLink.sasTimeout)

        case (.pairSAS(var stage), .pairConfirm):
            guard !stage.peerConfirmed, LinkCrypto.verify(frame.payload, stage.key, "pair-confirm-s", [stage.transcript]) else {
                return channel.close(.malformed)
            }
            stage.peerConfirmed = true
            state = .pairSAS(stage)
            completeIfConfirmed()

        case (.awaitingDecision, .accept):
            state = .sending
            arm(30)
            sendNextChunk()

        case (.awaitingDecision, .decline):
            state = .finished
            finish("Declined")
            channel.close(.done)

        case (.awaitingReceipt, .received):
            state = .finished
            succeeded = true
            engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: fileName, direction: .sending, fraction: 1)))
            finish(nil)
            channel.close(.done)

        default:
            channel.close(.malformed)
        }
    }

    /// The local user's answer to the check number.
    func userConfirmed(_ match: Bool) {
        guard case .pairSAS(var stage) = state, !stage.confirmSent, let channel else { return }
        guard match else { return cancel() }
        stage.confirmSent = true
        state = .pairSAS(stage)
        channel.send(.pairConfirm, LinkCrypto.mac(stage.key, "pair-confirm-c", [stage.transcript])) { [weak self] in
            guard let self, case .pairSAS(var s) = self.state else { return }
            s.localConfirmed = true
            self.state = .pairSAS(s)
            self.completeIfConfirmed()
        }
    }

    private func completeIfConfirmed() {
        guard case .pairSAS(let stage) = state, stage.localConfirmed, stage.peerConfirmed else { return }
        state = .finished
        engine.emit(.sasClosed(stage.prompt.id))
        succeeded = engine.storePairing(stage.peer, key: stage.key)
        channel?.close(.done)
    }

    private func authenticated() {
        guard let channel else { return }
        switch action {
        case .poke:
            state = .finished
            channel.send(.poke) { [weak self] in
                guard let self else { return }
                self.succeeded = true
                self.channel?.close(.done)
            }
        case .file:
            state = .awaitingDecision
            arm(NotchLink.offerTimeout + 15)
            channel.send(.offer, json: LinkOffer(name: fileName, size: fileSize))
        case .pair:
            channel.close(.malformed)
        }
    }

    /// One chunk at a time: the next is read only after the previous one was handed to the network.
    private func sendNextChunk() {
        guard let channel, case .sending = state, let file else { return }
        let remaining = fileSize - sent
        if remaining <= 0 {
            state = .awaitingReceipt
            arm(30)
            channel.send(.end)
            return
        }
        let count = Int(min(Int64(NotchLink.maxPayload), remaining))
        guard let data = try? file.read(upToCount: count), !data.isEmpty else { return channel.close(.malformed) }
        sent += Int64(data.count)
        channel.send(.chunk, data) { [weak self] in
            guard let self else { return }
            self.arm(30)
            self.reportProgress()
            self.sendNextChunk()
        }
    }

    private func reportProgress() {
        guard fileSize > 0 else { return }
        let fraction = Double(sent) / Double(fileSize)
        let now = Date()
        guard fraction - lastFraction >= 0.01 || now.timeIntervalSince(lastProgress) > 0.2 else { return }
        lastFraction = fraction
        lastProgress = now
        engine.emit(.transfer(LinkTransferInfo(id: id, peerID: peer.id, fileName: fileName, direction: .sending, fraction: fraction)))
    }

    private var reported = false
    private func finish(_ message: String?) {
        guard !reported else { return }
        reported = true
        if case .file = action {
            engine.emit(.transferEnded(id: id, direction: .sending, savedTo: nil, message: message))
        }
    }

    private func closed(_ reason: LinkClose) {
        deadline?.cancel()
        // A peer that was re-registering its service: try once more (never for pairing).
        let wasReady = channel?.wasReady ?? false
        if !wasReady, !retried, reason == .network || reason == .timeout, makeChannel != nil {
            if case .pair = action {} else {
                retried = true
                channel = nil
                engine.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.connect() }
                return
            }
        }
        try? file?.close()
        file = nil
        switch action {
        case .pair:
            if case .pairSAS(let stage) = state { engine.emit(.sasClosed(stage.prompt.id)) }
            if !succeeded {
                let sawReply: Bool
                switch state {
                case .pairAwaitingReveal, .pairSAS: sawReply = true
                default: sawReply = false
                }
                if sawReply {
                    // The code was right; the exchange was cancelled, timed out or didn't check out.
                    engine.emit(.pairFailed(peerID: peer.id, message: reason == .timeout ? "Not confirmed in time." : "Pairing cancelled."))
                } else if reason == .tls || reason == .malformed || (reason == .timeout && !wasReady) {
                    engine.clientPairingFailure(peer.id, message: "Wrong code, or no response.")
                } else {
                    engine.emit(.pairFailed(peerID: peer.id, message: reason == .timeout ? "No response" : "Couldn't connect"))
                }
            }
        case .poke:
            engine.emit(.pokeSent(peerID: peer.id, ok: succeeded))
        case .file:
            if !succeeded {
                finish(reason == .cancelled ? "Cancelled" : reason == .tls ? "Not paired on that Mac" : "Transfer failed")
            }
        }
        state = .finished
        channel = nil
        engine.removeOutbound(id)
    }
}
