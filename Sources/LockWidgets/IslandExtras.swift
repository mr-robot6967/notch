import AppKit
import Combine
import SwiftUI
import LockWidgetsCore

// MARK: - Screenshots → File Shelf

/// Puts new screenshots on the File Shelf. A Spotlight query for kMDItemIsScreenCapture == 1 (set
/// by macOS on every screenshot) created after Notch launched: precise, no polling, and it sees the
/// finished file after macOS renames its temporary ".Screenshot …" file. Scoped to the screenshot
/// folder (`defaults read com.apple.screencapture location`, else the Desktop) and the home folder,
/// so a location changed later inside the home folder is still covered.
@MainActor
final class ScreenshotWatcher {
    static let shared = ScreenshotWatcher()

    private var query: NSMetadataQuery?
    private var observers: [NSObjectProtocol] = []
    private var cancellables = Set<AnyCancellable>()
    /// Only screenshots taken after this moment are added.
    private let launchedAt = Date()
    /// Paths already handled, so an update for the same file (metadata changes, renames) adds it once.
    private var seen = Set<String>()

    func start() {
        AppSettings.shared.$config
            .map { $0.screenshotsToShelf && $0.notchPages.contains(NotchPage.shelf.rawValue) }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] on in
                guard let self else { return }
                if on { self.startQuery() } else { self.stopQuery() }
            }
            .store(in: &cancellables)
    }

    nonisolated static func screenshotFolder() -> URL {
        let raw = UserDefaults(suiteName: "com.apple.screencapture")?.string(forKey: "location")
        return ScreenshotFiles.folder(fromDefault: raw, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private func startQuery() {
        guard query == nil else { return }
        let q = NSMetadataQuery()
        q.predicate = NSPredicate(format: "%K == 1 AND %K >= %@", "kMDItemIsScreenCapture",
                                  NSMetadataItemFSCreationDateKey, launchedAt as NSDate)
        var scopes: [Any] = [NSMetadataQueryUserHomeScope]
        let folder = Self.screenshotFolder()
        if !folder.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path + "/") { scopes.insert(folder, at: 0) }
        q.searchScopes = scopes
        q.notificationBatchingInterval = 0.5
        q.operationQueue = .main
        let center = NotificationCenter.default
        // The first gather lists what already exists (re-enabling the setting); remember those
        // without adding them, then add only what arrives later.
        observers.append(center.addObserver(forName: .NSMetadataQueryDidFinishGathering, object: q, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handle(initial: true) }
        })
        observers.append(center.addObserver(forName: .NSMetadataQueryDidUpdate, object: q, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handle(initial: false) }
        })
        query = q
        if !q.start() { stopQuery() }
        // Spotlight only returns files Notch is allowed to see. Screenshots usually go to the
        // Desktop, which macOS protects: looking at the folder once makes macOS ask for access
        // ("Notch would like to access files in your Desktop folder"); until then results are empty.
        let path = folder.path
        DispatchQueue.global(qos: .utility).async {
            _ = try? FileManager.default.contentsOfDirectory(atPath: path)
        }
    }

    private func stopQuery() {
        query?.stop()
        query = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
    }

    private func handle(initial: Bool) {
        guard let q = query else { return }
        q.disableUpdates()
        defer { q.enableUpdates() }
        var fresh: [URL] = []
        for case let item as NSMetadataItem in q.results {
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String, !seen.contains(path) else { continue }
            let url = URL(fileURLWithPath: path)
            guard ScreenshotFiles.isFinalized(name: url.lastPathComponent),
                  FileManager.default.fileExists(atPath: path) else { continue }
            seen.insert(path)
            if !initial { fresh.append(url) }
        }
        guard !fresh.isEmpty else { return }
        ShelfModel.shared.add(fresh)
        if let last = fresh.last { NotchModel.shared.flash(.screenshot(last.standardizedFileURL)) }
    }
}

// MARK: - Charging sound

enum ChargingSound {
    /// Built-in macOS sounds offered for the plug-in pop-up (in /System/Library/Sounds).
    static let choices = ["Glass", "Pop", "Purr", "Tink", "Hero", "Bottle"]

    /// The Mac's own power chime (what "Default" means), played only for the Settings preview:
    /// on a real plug-in macOS plays it itself.
    private static let macChime = "/System/Library/CoreServices/PowerChime.app/Contents/Resources/connect_power.aif"
    private static var chime: NSSound?

    /// Plays the chosen sound. `preview` also plays the Mac's chime for "default" (Settings).
    @MainActor
    static func play(_ choice: String, preview: Bool = false) {
        switch choice {
        case "off": return
        case "default":
            guard preview else { return }
            if chime == nil { chime = NSSound(contentsOfFile: macChime, byReference: true) }
            chime?.stop()
            chime?.play()
        default:
            guard choices.contains(choice) else { return }
            SystemSounds.play(choice)
        }
    }
}

// MARK: - Charging pop-up animations

/// "Fill": a small battery whose charge springs up from empty to the level when it appears.
struct BatteryFillGlyph: View {
    let level: Int
    let color: Color
    @StateObject private var state = FillState()

    var body: some View {
        HStack(spacing: 1) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(Color.white.opacity(0.22))
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(color)
                    .frame(width: max(2, 19 * state.fill))
                    .padding(.leading, 2)
            }
            .frame(width: 23, height: 11.5)
            RoundedRectangle(cornerRadius: 1, style: .continuous)
                .fill(Color.white.opacity(0.22))
                .frame(width: 1.5, height: 4)
        }
        .onAppear {
            state.fill = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                withAnimation(.spring(response: 0.7, dampingFraction: 0.8)) { state.fill = CGFloat(min(100, max(0, level))) / 100 }
            }
        }
        .onChange(of: level) { _, newLevel in
            withAnimation(.spring(response: 0.5, dampingFraction: 0.85)) { state.fill = CGFloat(min(100, max(0, newLevel))) / 100 }
        }
        .accessibilityLabel("\(level) percent")
    }
}

private final class FillState: ObservableObject {
    @Published var fill: CGFloat = 0
}

/// "Pulse": the bolt gently scales up and back while the pop-up is on screen.
struct PulsingBolt: View {
    @StateObject private var state = PulseState()

    var body: some View {
        Image(systemName: "bolt.fill")
            .foregroundStyle(.green)
            .scaleEffect(state.big ? 1.18 : 0.94)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { state.big = true }
            }
    }
}

private final class PulseState: ObservableObject {
    @Published var big = false
}

/// Screenshot notice: the screenshot's thumbnail (or a photo symbol until it's ready).
struct ScreenshotPeekThumb: View {
    let url: URL
    @ObservedObject private var shelf = ShelfModel.shared

    var body: some View {
        Group {
            if let image = shelf.thumbnails[url] {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 26, height: 17)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: "camera.viewfinder").font(.system(size: 14, weight: .semibold))
            }
        }
        .frame(width: 26, height: 20)
    }
}
