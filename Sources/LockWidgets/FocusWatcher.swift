import AppKit
import Combine
import Foundation
import os

private let focusLog = Logger(subsystem: "com.k2a.LockWidgets", category: "focus")

/// A Focus as shown in the island: its name, SF Symbol and tint (a system colour name).
struct FocusMode: Equatable {
    var name: String
    var symbol: String
    var tint: String

    static let doNotDisturb = FocusMode(name: "Do Not Disturb", symbol: "moon.fill", tint: "systemIndigoColor")
}

/// Tracks whether Do Not Disturb or any Focus is on.
///
/// Current macOS no longer posts the old `_NSDoNotDisturb…` distributed notifications and has no
/// public Focus API on the Mac (`INFocusStatusCenter` needs an entitlement a locally signed app
/// can't carry), so the state is read from Focus's own store, `~/Library/DoNotDisturb/DB/
/// Assertions.json`. That folder is protected: reading it needs Full Disk Access, and without it
/// `hasAccess` is false and Settings › Focus says so.
///
/// While a Focus is on, the file lists an assertion record; turning it off moves the record to the
/// invalidation list. The folder is watched (an atomic save renames a new file into it, which a
/// watch on the file itself would miss), with a slow poll as a safety net that also re-attaches the
/// watch once access is granted.
@MainActor
final class FocusWatcher: ObservableObject {
    static let shared = FocusWatcher()

    @Published private(set) var active = false
    /// Name of the active (or, once off, the last) mode ("Do Not Disturb", "Work", …).
    @Published private(set) var modeName = ""
    /// False when Focus's store can't be read (Notch lacks Full Disk Access).
    @Published private(set) var hasAccess = true

    private var mode = FocusMode.doNotDisturb
    private var modeID = ""
    /// A successful read has happened, so a difference to it is a real change (not "access granted").
    private var primed = false

    private let dir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/DoNotDisturb/DB", isDirectory: true)
    private var source: DispatchSourceFileSystemObject?
    private var poll: Timer?
    private var started = false
    private var debounce: DispatchWorkItem?
    private var reading = false
    private var rereadAfter: Bool?
    private var quietUntil = Date.distantPast

    func start() {
        guard !started else { return }
        started = true
        armWatch()
        refresh(announce: false)
        let timer = Timer(timeInterval: 15, repeats: true) { _ in
            MainActor.assumeIsolated {
                let watcher = FocusWatcher.shared
                if watcher.source == nil { watcher.armWatch() }   // access granted since, or folder replaced
                watcher.refresh(announce: true)
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
        // A Focus that changed while the Mac slept, was locked or was switched away from (a bedtime
        // or work schedule, the Sleep Focus ending at wake) must not be announced as if the user had
        // just toggled it. Pick such changes up quietly.
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    let watcher = FocusWatcher.shared
                    watcher.quietUntil = Date().addingTimeInterval(10)
                    if watcher.source == nil { watcher.armWatch() }
                    watcher.refresh(announce: false)
                }
            }
        }
    }

    /// Settings' "Check again" (and the welcome window): retry the watch and read now.
    func recheckAccess() {
        guard started else { return }
        if source == nil { armWatch() }
        refresh(announce: false)
    }

    // MARK: Watching

    private func armWatch() {
        source?.cancel()
        source = nil
        // Without Full Disk Access this open fails (EPERM): the poll retries it.
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke],
                                                            queue: .main)
        src.setEventHandler { [weak self, weak src] in
            MainActor.assumeIsolated {
                guard let self, let src else { return }
                // `.write` on a folder = an entry was added, removed or renamed (Assertions.json saved
                // atomically). The folder itself going away leaves the descriptor pointing at nothing:
                // re-attach to the new one shortly.
                if !src.data.isDisjoint(with: [.rename, .delete, .revoke]) {
                    src.cancel()
                    if self.source === src { self.source = nil }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        if FocusWatcher.shared.source == nil { FocusWatcher.shared.armWatch() }
                    }
                }
                self.scheduleRefresh()
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    private func scheduleRefresh() {
        debounce?.cancel()
        let work = DispatchWorkItem { MainActor.assumeIsolated { FocusWatcher.shared.refresh(announce: true) } }
        debounce = work
        // Focus writes several files (Assertions, Metrics…) in a burst; read once it has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    // MARK: Reading

    private func refresh(announce: Bool) {
        // One read at a time; a request meanwhile re-reads once it's done (announcing if any asked).
        if reading { rereadAfter = (rereadAfter ?? false) || announce; return }
        reading = true
        let dir = self.dir
        DispatchQueue.global(qos: .utility).async {
            let result = FocusWatcher.read(dir: dir)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { FocusWatcher.shared.apply(result, announce: announce) }
            }
        }
    }

    private func apply(_ result: ReadResult, announce: Bool) {
        reading = false
        defer {
            if let again = rereadAfter {
                rereadAfter = nil
                refresh(announce: again)
            }
        }
        guard case .state(let on, let id, var newMode) = result else {
            if hasAccess {
                focusLog.notice("Focus store unreadable (Full Disk Access needed)")
                hasAccess = false
            }
            return
        }
        if !hasAccess { hasAccess = true }
        if NSImage(systemSymbolName: newMode.symbol, accessibilityDescription: nil) == nil {
            newMode.symbol = Self.fallback(for: id).symbol
        }
        let wasPrimed = primed
        primed = true
        // On → off, off → on, or one Focus straight to another (Work → Sleep).
        let changed = on != active || (on && id != modeID)
        guard changed || (on && newMode != mode) else { return }
        // Turning off names the Focus that just ended.
        let shown = on ? newMode : mode
        active = on
        if on {
            modeID = id
            mode = newMode
        }
        modeName = mode.name
        guard changed, announce, wasPrimed, Date() >= quietUntil, !NotchModel.shared.locked else { return }
        NotchModel.shared.flash(.focus(on, shown), seconds: 2.5)
    }

    enum ReadResult: Equatable {
        /// The store can't be read (no Full Disk Access).
        case unreadable
        case state(on: Bool, id: String, mode: FocusMode)
    }

    nonisolated static func read(dir: URL) -> ReadResult {
        let data: Data
        do {
            data = try Data(contentsOf: dir.appendingPathComponent("Assertions.json"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Readable store but no assertions file: no Focus on. (Treating this as unreadable would
            // leave a Focus that just ended "on" forever, holding back every notification.)
            return FileManager.default.isReadableFile(atPath: dir.path) ? .state(on: false, id: "", mode: .doNotDisturb) : .unreadable
        } catch {
            return .unreadable
        }
        guard let id = activeModeIdentifier(in: data) else { return .state(on: false, id: "", mode: .doNotDisturb) }
        return .state(on: true, id: id, mode: mode(for: id, dir: dir))
    }

    /// The mode identifier of the newest assertion still in force, or nil when no Focus is on.
    /// Exposed for tests of the file shape.
    nonisolated static func activeModeIdentifier(in data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let entries: [[String: Any]]
        if let list = json["data"] as? [[String: Any]] { entries = list }
        else if let one = json["data"] as? [String: Any] { entries = [one] }
        else { return nil }
        let records = entries.flatMap { ($0["storeAssertionRecords"] as? [[String: Any]]) ?? [] }
        guard !records.isEmpty else { return nil }
        // An ended assertion can linger next to its invalidation; it no longer counts.
        let invalidated = Set(entries
            .flatMap { ($0["storeInvalidationRecords"] as? [[String: Any]]) ?? [] }
            .compactMap { ($0["invalidationAssertion"] as? [String: Any])?["assertionUUID"] as? String })
        let live = records.filter { record in
            guard let uuid = record["assertionUUID"] as? String else { return true }
            return !invalidated.contains(uuid)
        }
        func started(_ r: [String: Any]) -> Double { (r["assertionStartDateTimestamp"] as? Double) ?? 0 }
        guard let newest = live.max(by: { started($0) < started($1) }) else { return nil }
        let details = newest["assertionDetails"] as? [String: Any]
        let id = (details?["assertionDetailsModeIdentifier"] as? String)
            ?? (newest["assertionDetailsModeIdentifier"] as? String) ?? ""
        return id.isEmpty ? "com.apple.donotdisturb.mode.default" : id
    }

    /// Name, symbol and tint from the user's mode configurations (custom Focuses included), falling
    /// back to the built-in Focuses' look.
    nonisolated static func mode(for identifier: String, dir: URL) -> FocusMode {
        var result = fallback(for: identifier)
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("ModeConfigurations.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let entries = json["data"] as? [[String: Any]] else { return result }
        for entry in entries {
            guard let configs = entry["modeConfigurations"] as? [String: Any],
                  let config = configs[identifier] as? [String: Any],
                  let mode = config["mode"] as? [String: Any] else { continue }
            if let name = mode["name"] as? String, !name.isEmpty { result.name = name }
            if let symbol = mode["symbolImageName"] as? String, !symbol.isEmpty { result.symbol = symbol }
            if let tint = mode["tintColorName"] as? String, !tint.isEmpty { result.tint = tint }
            break
        }
        return result
    }

    nonisolated static func fallback(for identifier: String) -> FocusMode {
        let id = identifier.lowercased()
        func has(_ s: String) -> Bool { id.contains(s) }
        if id.isEmpty || id.hasSuffix(".default") { return .doNotDisturb }
        if has("sleep") { return FocusMode(name: "Sleep", symbol: "bed.double.fill", tint: "systemMintColor") }
        if has("work") { return FocusMode(name: "Work", symbol: "briefcase.fill", tint: "systemTealColor") }
        if has("personal") { return FocusMode(name: "Personal", symbol: "person.fill", tint: "systemPurpleColor") }
        if has("driving") { return FocusMode(name: "Driving", symbol: "car.fill", tint: "systemBlueColor") }
        if has("reduce-interruptions") { return FocusMode(name: "Reduce Interruptions", symbol: "moon.fill", tint: "systemIndigoColor") }
        if has("gaming") { return FocusMode(name: "Gaming", symbol: "gamecontroller.fill", tint: "systemBlueColor") }
        if has("fitness") { return FocusMode(name: "Fitness", symbol: "figure.run", tint: "systemGreenColor") }
        if has("mindfulness") { return FocusMode(name: "Mindfulness", symbol: "brain.head.profile", tint: "systemTealColor") }
        if has("reading") { return FocusMode(name: "Reading", symbol: "book.fill", tint: "systemOrangeColor") }
        return FocusMode(name: "Focus", symbol: "moon.fill", tint: "systemIndigoColor")
    }

    /// Whether a banner/peek of this kind should be held back right now.
    func holds(_ kind: HeldKind) -> Bool {
        let cfg = AppSettings.shared.config
        guard active, cfg.respectFocus else { return false }
        switch kind {
        case .notification: return true
        case .peek: return cfg.focusHoldsPeeks
        }
    }

    enum HeldKind { case notification, peek }
}
