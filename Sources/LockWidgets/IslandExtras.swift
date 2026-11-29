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

// MARK: - Edge progress

/// What the thin line on the island's edge shows: one source at a time (timer > meeting in
/// progress > charging toward the charge limit). Recomputed on change; ticks once a second only
/// while a timer or a meeting is running.
@MainActor
final class EdgeProgressModel: ObservableObject {
    static let shared = EdgeProgressModel()

    @Published private(set) var fraction: Double?
    @Published private(set) var source: EdgeProgressSource?
    @Published private(set) var tint: Color = .white

    private var cancellables = Set<AnyCancellable>()
    private var ticker: Timer?
    private var nextStart: DispatchWorkItem?

    func start() {
        guard cancellables.isEmpty else { return }
        let store = WidgetStore.shared
        Publishers.Merge4(
            NotchTimer.shared.$endDate.map { _ in () },
            store.$mac.map { _ in () },
            store.$nextEvent.map { _ in () }.merge(with: store.$upcomingEvents.map { _ in () }),
            AppSettings.shared.$config.map(\.edgeProgress).removeDuplicates().map { _ in () }
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] in self?.recompute() }
        .store(in: &cancellables)
    }

    /// The current calendar event (start ≤ now < end), if any.
    private func currentMeeting(now: Date) -> NextEvent? {
        let store = WidgetStore.shared
        let candidates = [store.nextEvent].compactMap { $0 } + store.upcomingEvents
        return candidates.first { $0.start <= now && now < $0.end }
    }

    private func recompute() {
        let now = Date()
        guard AppSettings.shared.config.edgeProgress else { apply(nil, now: now); return }
        let timer = NotchTimer.shared
        let timerInput = timer.isRunning ? (remaining: timer.remaining(at: now), total: timer.total) : nil
        let meeting = currentMeeting(now: now)
        var charging: (level: Int, limit: Int)?
        if let mac = WidgetStore.shared.mac, mac.chargeState == .charging { charging = (mac.level, mac.chargeLimit) }
        let picked = EdgeProgress.pick(timer: timerInput, meeting: meeting.map { (start: $0.start, end: $0.end) },
                                       charging: charging, now: now)
        apply(picked, now: now, meeting: meeting)
    }

    private func apply(_ picked: (source: EdgeProgressSource, fraction: Double)?, now: Date, meeting: NextEvent? = nil) {
        let newTint: Color
        switch picked?.source {
        case .timer: newTint = .orange
        case .meeting: newTint = meeting?.colorHex.flatMap(Color.init(hex:)) ?? .white
        case .charging: newTint = .green
        case nil: newTint = .white
        }
        if source != picked?.source { source = picked?.source; tint = newTint }
        // Rounded to 0.1 %: no redraw for changes too small to see.
        let rounded = picked.map { ($0.fraction * 1000).rounded() / 1000 }
        if fraction != rounded { fraction = rounded }
        // Tick only while something moves on its own (timer, meeting).
        let ticking = picked?.source == .timer || picked?.source == .meeting
        if ticking, ticker == nil {
            let t = Timer(timeInterval: 1, repeats: true) { _ in
                MainActor.assumeIsolated { EdgeProgressModel.shared.recompute() }
            }
            t.tolerance = 0.2
            RunLoop.main.add(t, forMode: .common)
            ticker = t
        } else if !ticking, ticker != nil {
            ticker?.invalidate()
            ticker = nil
        }
        scheduleNextMeetingStart(now: now)
    }

    /// A meeting starting changes nothing that's published; wake up for it once.
    private func scheduleNextMeetingStart(now: Date) {
        nextStart?.cancel()
        nextStart = nil
        guard AppSettings.shared.config.edgeProgress, ticker == nil else { return }
        let store = WidgetStore.shared
        let starts = ([store.nextEvent].compactMap { $0 } + store.upcomingEvents).map(\.start).filter { $0 > now }
        guard let soonest = starts.min(), soonest.timeIntervalSince(now) < 36 * 3600 else { return }
        let work = DispatchWorkItem { MainActor.assumeIsolated { EdgeProgressModel.shared.recompute() } }
        nextStart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + soonest.timeIntervalSince(now) + 0.5, execute: work)
    }
}

/// The island's outline (same geometry as NotchShape) as an open path running clockwise from the
/// right ear: down the right side, along the bottom, up the left side to the left ear. The top
/// edge is left out: it sits on the screen's top edge / under the hardware notch, where a stroke
/// can't be seen, so progress spent there would look like a pause.
struct NotchEdgeShape: Shape {
    var bottomRadius: CGFloat
    var flare: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(bottomRadius, flare) }
        set { bottomRadius = newValue.first; flare = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(bottomRadius, rect.height / 2, rect.width / 2)
        let f = min(flare, rect.width / 4, rect.height / 2)
        p.move(to: CGPoint(x: rect.maxX + f, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + f), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + f))
        p.addQuadCurve(to: CGPoint(x: rect.minX - f, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        return p
    }
}

/// The progress line itself, drawn inside the island's clip (so half the stroke shows: ~1.75 pt).
struct EdgeProgressLine: View {
    let bottomRadius: CGFloat
    let flare: CGFloat
    @ObservedObject private var progress = EdgeProgressModel.shared
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        if settings.config.edgeProgress, let fraction = progress.fraction {
            NotchEdgeShape(bottomRadius: bottomRadius, flare: flare)
                .trim(from: 0, to: max(0.005, fraction))
                .stroke(progress.tint.opacity(0.65), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                .animation(.easeInOut(duration: 0.9), value: fraction)
                .transition(.opacity.animation(.easeInOut(duration: 0.3)))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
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
