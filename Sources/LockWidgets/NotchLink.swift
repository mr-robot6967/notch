import AppKit
import Combine
import SwiftUI
import SystemConfiguration
import UniformTypeIdentifiers
import LockWidgetsCore

/// A Mac this one is paired with (its key is in the Keychain; only id and name are saved here).
struct LinkPeerRecord: Codable, Equatable, Identifiable {
    var id: String
    var name: String
}

/// Notch Link: send files and pokes to paired Macs on the same network. Off by default. The
/// networking runs in `LinkEngine` on its own queue; this object mirrors its state for the UI.
@MainActor
final class NotchLinkManager: ObservableObject {
    static let shared = NotchLinkManager()

    @Published private(set) var running = false
    @Published private(set) var nearby: [LinkPeer] = []
    /// This Mac's pairing code while it's shown.
    @Published private(set) var code: String?
    /// The nearby Mac the shown code is for.
    @Published private(set) var codePeer: String?
    @Published private(set) var codeExpires: Date?
    /// A check number waiting for the user to compare (pairing isn't stored until they confirm).
    @Published private(set) var sas: LinkSASPrompt?
    /// Match stays disabled for a moment after the number appears (no stray click or key confirms it)
    /// and after it's pressed once.
    @Published private(set) var sasMatchEnabled = false
    @Published private(set) var lockedUntil: Date?
    /// The incoming offer waiting for Accept/Decline.
    @Published private(set) var offer: LinkOfferInfo?
    @Published private(set) var transfers: [LinkTransferInfo] = []
    /// Last pairing message per peer ("Wrong code…"), cleared on success.
    @Published private(set) var pairMessages: [String: String] = [:]
    @Published private(set) var pairingPeer: String?
    /// Files just dropped on the shelf, offered for sending to a paired Mac for a few seconds.
    @Published private(set) var candidates: [URL] = []
    private var candidatesWork: DispatchWorkItem?

    private let settings = AppSettings.shared
    private var engine: LinkEngine?
    private var cancellables = Set<AnyCancellable>()
    private var asleep = false

    static var downloadFolder: URL {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        return downloads.appendingPathComponent("Notch Link", isDirectory: true)
    }

    /// The Mac's name from Sharing settings (no network lookup).
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    }

    var displayName: String {
        LinkValidation.cleanName(settings.config.linkName) ?? LinkValidation.cleanName(Self.computerName) ?? "Mac"
    }

    var paired: [LinkPeerRecord] { settings.config.linkPeers }
    func isPaired(_ id: String) -> Bool { paired.contains { $0.id == id } }
    func isNearby(_ id: String) -> Bool { nearby.contains { $0.id == id } }
    /// The name saved when pairing. Names from Bonjour are never used for paired Macs.
    func name(for id: String) -> String { paired.first { $0.id == id }?.name ?? "Unknown Mac" }
    /// Paired Macs that can be reached right now.
    var reachable: [LinkPeerRecord] { running ? paired.filter { isNearby($0.id) } : [] }

    func start() {
        guard engine == nil else { return }
        engine = LinkEngine(downloadDir: Self.downloadFolder) { event in
            DispatchQueue.main.async { MainActor.assumeIsolated { NotchLinkManager.shared.handle(event) } }
        }
        settings.$config.map(\.linkEnabled).removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.apply() }
            .store(in: &cancellables)
        settings.$config.map(\.linkName).removeDuplicates().dropFirst()
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.engine?.setName(self.displayName)
            }
            .store(in: &cancellables)
        // Nothing listens or advertises while the Mac sleeps.
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.asleep = true; self?.apply() }
            .store(in: &cancellables)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .delay(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.asleep = false; self?.apply() }
            .store(in: &cancellables)
    }

    private func apply() {
        guard let engine else { return }
        let wanted = settings.config.linkEnabled && !asleep
        if wanted {
            if !LinkValidation.isValidDeviceID(settings.config.linkDeviceID) {
                settings.config.linkDeviceID = LinkCrypto.newDeviceID()
            }
            engine.start(deviceID: settings.config.linkDeviceID, name: displayName, pairedIDs: paired.map(\.id))
        } else if running {
            engine.stop()
        }
        if running != wanted { running = wanted }
        if !wanted {
            nearby = []
            code = nil; codeExpires = nil; codePeer = nil
            sas = nil
            offer = nil
            transfers = []
            pairingPeer = nil
            clearCandidates()
        }
    }

    // MARK: Actions

    /// Shows a code for `peerID` (the only Mac that can use it).
    func showCode(for peerID: String) {
        pairMessages[peerID] = nil
        engine?.openPairing(for: peerID)
    }
    func hideCode() { engine?.closePairing() }

    /// The user's answer to the check number. Cancel (or no answer in 60 s) ends the pairing.
    func confirmSAS(match: Bool) {
        guard let sas else { return }
        if match {
            guard sasMatchEnabled else { return }
            sasMatchEnabled = false // one confirm only
        }
        engine?.confirmSAS(sas.id, match: match)
        if !match { self.sas = nil }
    }

    func pair(with peerID: String, code: String) {
        let digits = code.filter(\.isNumber)
        pairMessages[peerID] = nil
        pairingPeer = peerID
        engine?.pair(with: peerID, code: digits)
    }

    func forget(_ peerID: String) {
        settings.config.linkPeers.removeAll { $0.id == peerID }
        engine?.forget(peerID)
        pairMessages[peerID] = nil
    }

    func poke(_ peerID: String) {
        guard running else { return }
        engine?.poke(peerID)
        Haptics.play(.generic)
    }

    /// Regular files only (no folders), up to 2 GB.
    static func canSend(_ url: URL) -> Bool {
        let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        return values?.isRegularFile == true && Int64(values?.fileSize ?? Int.max) <= NotchLink.maxFileSize
    }

    func send(_ url: URL, to peerID: String) {
        guard running, let engine else { return }
        guard Self.canSend(url) else {
            ShelfModel.shared.showNotice("Only files up to 2 GB")
            return
        }
        engine.send(file: url, to: peerID)
    }

    /// Called when files land on the shelf: offer them to paired Macs that are nearby.
    func offerToSend(_ urls: [URL]) {
        let files = urls.filter(Self.canSend)
        guard running, !files.isEmpty, !reachable.isEmpty else { return }
        candidates = files
        candidatesWork?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { NotchLinkManager.shared.clearCandidates() } }
        candidatesWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: work)
    }

    func sendCandidates(to peerID: String) {
        candidates.forEach { send($0, to: peerID) }
        clearCandidates()
    }

    func clearCandidates() {
        candidatesWork?.cancel()
        candidatesWork = nil
        if !candidates.isEmpty { candidates = [] }
    }

    func respond(accept: Bool) {
        guard let offer else { return }
        engine?.respond(to: offer.id, accept: accept)
        self.offer = nil
    }

    func cancel(_ transfer: LinkTransferInfo) { engine?.cancelTransfer(transfer.id) }

    // MARK: Events

    private func handle(_ event: LinkEvent) {
        guard running else { return }
        switch event {
        case .nearby(let list):
            // Display only: saved names of paired Macs are never updated from Bonjour.
            nearby = list

        case .pairing(let newCode, let peerID, let expires, let locked):
            code = newCode
            codePeer = peerID
            codeExpires = expires
            lockedUntil = locked

        case .sas(let prompt):
            sas = prompt
            sasMatchEnabled = false
            pairingPeer = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    let link = NotchLinkManager.shared
                    if link.sas?.id == prompt.id { link.sasMatchEnabled = true }
                }
            }
            // Never take focus: Settings opens on the prompt next time, and the user is told.
            SettingsNavigation.shared.page = .link
            UpdateNotifier.shared.notifyLinkPairing(peerName: prompt.peerName)
            NSApp.requestUserAttention(.informationalRequest)

        case .sasClosed(let id):
            if sas?.id == id { sas = nil; sasMatchEnabled = false }
            UpdateNotifier.shared.removeLinkPairingNotice()

        case .paired(let peer):
            var peers = settings.config.linkPeers.filter { $0.id != peer.id }
            peers.append(LinkPeerRecord(id: peer.id, name: peer.name))
            settings.config.linkPeers = peers
            pairMessages[peer.id] = nil
            if pairingPeer == peer.id { pairingPeer = nil }
            Haptics.play(.levelChange)

        case .pairFailed(let peerID, let message):
            pairMessages[peerID] = message
            if pairingPeer == peerID { pairingPeer = nil }

        case .poked(let peerID):
            guard isPaired(peerID) else { return }
            NotchModel.shared.wobble()

        case .pokeSent(let peerID, let ok):
            if !ok, let name = paired.first(where: { $0.id == peerID })?.name {
                ShelfModel.shared.showNotice("Couldn't reach \(name)")
            }

        case .offer(let info):
            // Only from a Mac in the paired list (shown by its saved name), one at a time, never locked.
            guard offer == nil, isPaired(info.peerID), !NotchModel.shared.locked else {
                engine?.respond(to: info.id, accept: false)
                return
            }
            offer = info
            AppDelegate.shared?.notch?.showLinkOffer()

        case .offerClosed(let id):
            if offer?.id == id { offer = nil }

        case .transfer(let info):
            if let i = transfers.firstIndex(where: { $0.id == info.id }) {
                transfers[i] = info
            } else {
                transfers.append(info)
            }

        case .transferEnded(let id, let direction, let url, let message):
            let ended = transfers.first { $0.id == id }
            transfers.removeAll { $0.id == id }
            if let url {
                ShelfModel.shared.add([url])
                ShelfModel.shared.showNotice("Saved to Downloads › Notch Link")
                Haptics.play(.levelChange)
            } else if let message {
                ShelfModel.shared.showNotice(message)
            } else if direction == .sending, let ended {
                ShelfModel.shared.showNotice("Sent to \(name(for: ended.peerID))")
            }
        }
    }
}

// MARK: - Island

/// "<Name> wants to send <file> (<size>)" with Decline / Accept.
struct LinkOfferView: View {
    let offer: LinkOfferInfo
    @ObservedObject private var link = NotchLinkManager.shared

    var body: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSWorkspace.shared.icon(for: UTType(filenameExtension: (offer.fileName as NSString).pathExtension) ?? .data))
                .resizable().frame(width: 40, height: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(link.name(for: offer.peerID)) wants to send")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
                Text(offer.fileName)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).truncationMode(.middle)
                Text(ByteCountFormatter.string(fromByteCount: offer.size, countStyle: .file))
                    .font(.system(size: 11))
                    .islandSecondary()
            }
            Spacer(minLength: 8)
            Button("Decline") { link.respond(accept: false) }
                .buttonStyle(LinkPillStyle(prominent: false))
            Button("Accept") { link.respond(accept: true) }
                .buttonStyle(LinkPillStyle(prominent: true))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A thin progress line with the file name, shown while a file is on its way.
struct LinkTransferBar: View {
    let transfer: LinkTransferInfo
    @ObservedObject private var link = NotchLinkManager.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(transfer.direction == .sending ? "Sending to \(link.name(for: transfer.peerID))" : "From \(link.name(for: transfer.peerID))")
                    .islandSecondary()
                Text(transfer.fileName).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Button { link.cancel(transfer) } label: {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white.opacity(0.6))
                        .frame(width: 16, height: 16)
                        .background(Circle().fill(Color.white.opacity(0.12)))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(-4)
                .help("Cancel")
                .accessibilityLabel("Cancel")
            }
            .font(.system(size: 10, weight: .medium))
            GeometryReader { geo in
                Capsule().fill(Color.white.opacity(0.15))
                    .overlay(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.85))
                            .frame(width: max(3, geo.size.width * CGFloat(min(1, max(0, transfer.fraction)))))
                    }
            }
            .frame(height: 3)
            .animation(.easeOut(duration: 0.2), value: transfer.fraction)
        }
    }
}

/// "Send to" chips for paired Macs, shown on the shelf right after files were dropped on it.
struct LinkSendStrip: View {
    @ObservedObject private var link = NotchLinkManager.shared

    var body: some View {
        HStack(spacing: 8) {
            Text("Send to").font(.system(size: 11, weight: .medium))
                .islandSecondary()
            ForEach(link.reachable) { peer in
                Button { link.sendCandidates(to: peer.id) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "laptopcomputer").font(.system(size: 11, weight: .semibold))
                        Text(peer.name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Capsule().fill(Color.white.opacity(0.14)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help("Send to \(peer.name)")
            }
            Spacer(minLength: 0)
            Button { link.clearCandidates() } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 16, height: 16)
                    .background(Circle().fill(Color.white.opacity(0.12)))
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Not Now")
            .accessibilityLabel("Not Now")
        }
    }
}

struct LinkPillStyle: ButtonStyle {
    var prominent: Bool
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(prominent ? Color.black : Color.white)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Capsule().fill(prominent ? Color.white : Color.white.opacity(0.14)))
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
    }
}

/// "Send to <Mac>" items for a shelf item's context menu.
struct LinkSendMenu: View {
    let url: URL
    @ObservedObject private var link = NotchLinkManager.shared

    var body: some View {
        if link.running, !link.paired.isEmpty, NotchLinkManager.canSend(url) {
            ForEach(link.paired) { peer in
                Button("Send to \(peer.name)") { link.send(url, to: peer.id) }
                    .disabled(!link.isNearby(peer.id))
            }
        }
    }
}

// MARK: - Settings

private final class LinkFormState: ObservableObject {
    /// The nearby Mac whose code is being typed.
    @Published var open: String?
    @Published var codes: [String: String] = [:]
}

struct NotchLinkSettingsPage: View {
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var link = NotchLinkManager.shared
    @StateObject private var form = LinkFormState()

    var body: some View {
        Form {
            Section {
                Toggle("Notch Link", isOn: $settings.config.linkEnabled)
                TextField("Device name", text: $settings.config.linkName, prompt: Text(NotchLinkManager.computerName))
            } footer: {
                Text("Send files and pokes to your other Macs on this network. Only Macs you pair can connect.")
            }
            if settings.config.linkEnabled {
                if let sas = link.sas {
                    Section {
                        sasView(sas)
                    } header: {
                        Text(sas.replacing ? "Replace existing pairing with \(sas.peerName)?" : "Pair with \(sas.peerName)")
                    } footer: {
                        Text("Check this number matches on the other Mac. If it doesn't, cancel.")
                    }
                }
                Section {
                    ForEach(link.nearby) { peer in pairRow(peer) }
                    if link.nearby.isEmpty {
                        Text("No other Macs nearby").foregroundStyle(.secondary)
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        if let until = link.lockedUntil, until > ctx.date {
                            Text("Too many tries. Wait a minute.").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Pair a Mac")
                } footer: {
                    Text("Show a code for the other Mac, then enter it there. Both Macs then show a number to compare.")
                }
                Section {
                    if link.paired.isEmpty {
                        Text("None yet").foregroundStyle(.secondary)
                    }
                    ForEach(link.paired) { peer in pairedRow(peer) }
                } header: {
                    Text("Paired Macs")
                } footer: {
                    Text("Received files go to Downloads › Notch Link.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func sasView(_ sas: LinkSASPrompt) -> some View {
        HStack {
            Text(sas.code.prefix(3) + " " + sas.code.suffix(3))
                .font(.system(size: 22, weight: .semibold, design: .monospaced))
            Spacer()
            Button("Cancel") { link.confirmSAS(match: false) }
                .keyboardShortcut(.cancelAction)
            // No keyboard shortcut: confirming must be a deliberate click.
            Button("Match") { link.confirmSAS(match: true) }
                .disabled(!link.sasMatchEnabled)
        }
    }

    private func pairRow(_ peer: LinkPeer) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(peer.name)
                        if link.isPaired(peer.id) {
                            Text("Paired").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } icon: {
                    Image(systemName: "laptopcomputer")
                }
                Spacer()
                if link.pairingPeer == peer.id {
                    ProgressView().controlSize(.small)
                } else if let code = link.code, link.codePeer == peer.id, let expires = link.codeExpires {
                    Text(code.prefix(3) + " " + code.suffix(3))
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let left = max(0, Int(expires.timeIntervalSince(ctx.date)))
                        Text(String(format: "%d:%02d", left / 60, left % 60))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    Button("Hide") { link.hideCode() }
                } else if form.open == peer.id {
                    TextField("Code", text: Binding(get: { form.codes[peer.id] ?? "" },
                                                    set: { form.codes[peer.id] = String($0.filter(\.isNumber).prefix(6)) }),
                              prompt: Text("6-digit code"))
                        .labelsHidden()
                        .frame(width: 110)
                        .monospacedDigit()
                        .onSubmit { submit(peer) }
                    Button("Pair") { submit(peer) }
                        .disabled((form.codes[peer.id] ?? "").count != 6)
                    Button("Cancel") { form.open = nil; form.codes[peer.id] = nil }
                } else {
                    Button("Show Code") { link.showCode(for: peer.id) }
                        .disabled(link.sas != nil)
                    Button("Enter Code…") { form.open = peer.id }
                        .disabled(link.sas != nil)
                }
            }
            if let message = link.pairMessages[peer.id] {
                Text(message).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func submit(_ peer: LinkPeer) {
        let code = form.codes[peer.id] ?? ""
        guard code.count == 6 else { return }
        link.pair(with: peer.id, code: code)
        form.codes[peer.id] = nil
        form.open = nil
    }

    private func pairedRow(_ peer: LinkPeerRecord) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 1) {
                    Text(peer.name)
                    Text(link.isNearby(peer.id) ? "Nearby" : "Not nearby")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "laptopcomputer")
            }
            Spacer()
            Button("Poke") { link.poke(peer.id) }
                .disabled(!link.isNearby(peer.id))
            Button("Forget", role: .destructive) { link.forget(peer.id) }
        }
    }
}
