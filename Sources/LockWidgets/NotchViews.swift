import SwiftUI
import UniformTypeIdentifiers
import LockWidgetsCore

// MARK: - Root

struct NotchRootView: View {
    let controller: NotchController
    @EnvironmentObject private var model: NotchModel
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var media = MediaController.shared
    @ObservedObject private var timer = NotchTimer.shared
    @ObservedObject private var store = WidgetStore.shared
    @ObservedObject private var watching = WatchingDetector.shared
    @ObservedObject private var link = NotchLinkManager.shared
    /// Shared by the closed and the open island, so the album art morphs between them.
    @Namespace private var island
    @Environment(\.colorSchemeContrast) private var contrast

    /// The thin edge: on when asked for in Settings, and always with Increase Contrast.
    private var outlineOpacity: Double {
        contrast == .increased ? 0.35 : (settings.config.contrastOutline ? 0.18 : 0)
    }

    var body: some View {
        let size = controller.islandSize()
        let geometry = controller.geometry
        let k = controller.scale
        let content = NotchContent.current(model: model)
        // Music/video that just ended keeps its wings on screen while they retract into the notch.
        let ghost = controller.retractingContent(for: content)
        // Size, both corner radii and the content padding are pure functions of the state, changed in
        // one transaction, so ONE spring (open / close / activity) moves the whole silhouette.
        let corners = IslandCorners.radii(expanded: model.expanded, peek: isPeek(content), scale: k)
        let shape = NotchShape(bottomRadius: corners.bottom, flare: corners.flare)
        let compact: NotchContent? = model.expanded || isPeek(content) ? nil : ghost ?? (content != .idle ? content : nil)
        let art = artworkPlacement(content: content, compact: compact, scale: k)
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                shape
                    .fill(Color.black)
                    .overlay(shape.stroke(Color.white.opacity(outlineOpacity), lineWidth: 1))
                // One artwork for both states: it follows whichever slot is on screen (the closed
                // wing's thumbnail or the open player's), so opening morphs the thumbnail into place
                // and closing shrinks it back, carried by the same spring as the shell.
                if let art {
                    FlippingArtwork(size: art.size, radius: art.radius)
                        .scaleEffect(art.pausedScale * (ghost == nil ? 1 : 0.6))
                        .animation(.spring(response: 0.3, dampingFraction: 0.82), value: media.info?.isPlaying)
                        .matchedGeometryEffect(id: IslandArtwork.id, in: island, properties: .position, anchor: .center, isSource: false)
                        .opacity(ghost == nil ? 1 : 0)
                        .allowsHitTesting(false)
                        .transition(.opacity.animation(.easeInOut(duration: 0.18)))
                }
                if model.expanded {
                    // Laid out at the 37.5 pt-notch size, then scaled to this Mac's notch.
                    ExpandedNotch(notchHeight: geometry.height / k, notchWidth: geometry.width / k)
                        .frame(width: size.width / k, height: size.height / k)
                        .scaleEffect(k, anchor: .top)
                        .frame(width: size.width, height: size.height, alignment: .top)
                        // Shell first, content second: it fades in just after the island starts
                        // growing, and is gone before it has finished collapsing.
                        .transition(.asymmetric(
                            insertion: .modifier(active: SoftAppear(progress: 0, scale: 0.97), identity: SoftAppear(progress: 1, scale: 0.97))
                                .animation(IslandMotion.contentIn),
                            removal: .modifier(active: SoftAppear(progress: 0, scale: 0.98), identity: SoftAppear(progress: 1, scale: 0.98))
                                .animation(IslandMotion.contentOut)))
                } else if case .transient(.songChange(let title, let artist)) = content {
                    SongPeek(title: title, artist: artist, notchHeight: geometry.height)
                        .transition(.opacity.animation(.easeOut(duration: 0.2).delay(0.08)))
                } else if case .transient(.notification(let note)) = content {
                    NotificationBanner(note: note, notchHeight: geometry.height)
                        .transition(.opacity.animation(.easeInOut(duration: 0.18)))
                } else if let shown = compact {
                    // Same view identity while retracting (no removal snap): the wings fade and
                    // shrink toward the notch as the island eases back to the bare notch.
                    CompactActivity(content: shown, notchWidth: geometry.width, height: geometry.height)
                        .opacity(ghost == nil ? 1 : 0)
                        .scaleEffect(ghost == nil ? 1 : 0.6)
                        .id(contentKey(shown))
                        .transition(.asymmetric(
                            // Arrives from just under full size (no pop), after a collapsing panel has
                            // cleared; leaves smaller and faster so it clears the stage. (Music arrives
                            // unscaled: its artwork slot must already be where the shared art lands.)
                            insertion: .modifier(active: SoftAppear(progress: 0, scale: shown == .nowPlaying ? 1 : 0.965),
                                                 identity: SoftAppear(progress: 1, scale: shown == .nowPlaying ? 1 : 0.965))
                                .animation(IslandMotion.compactIn(afterCollapse: controller.justCollapsed)),
                            removal: .modifier(active: SoftAppear(progress: 0, scale: 0.92), identity: SoftAppear(progress: 1, scale: 0.92))
                                .animation(IslandMotion.compactOut)))
                }
            }
            .environment(\.islandNamespace, island)
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .compositingGroup()
            // Skip jiggle: the whole island lurches and stretches a little, then wobbles back.
            .scaleEffect(x: 1 + abs(model.nudge) / 150, y: 1 - abs(model.nudge) / 420, anchor: .top)
            .offset(x: model.nudge)
            .contentShape(NotchShape(bottomRadius: 14))
            .contextMenu { IslandContextMenu(controller: controller) }
            .onTapGesture {
                guard !model.expanded else { return }
                if case .notification(let note) = model.transient {
                    // It's been acted on; don't leave the banner covering the notch for the rest of its time.
                    model.dismissTransient()
                    // Messages: open the reply right here. Other apps: open the app.
                    if !controller.openReply(to: note),
                       let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: note.bundleID) {
                        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
                    }
                } else if !model.expanded {
                    controller.expand()
                }
            }
            // Any kind of item (files, folders, images, links, text), several per drag.
            .onDrop(of: ShelfModel.acceptedTypes, isTargeted: $model.dropTargeted) { providers in
                // With the File Shelf page turned off the items would be stored on a shelf that
                // can't be seen (or emptied); refuse the drop so it springs back to its source.
                guard settings.config.notchPages.contains(NotchPage.shelf.rawValue) else { return false }
                ShelfModel.shared.accept(providers)
                return true
            }
            Spacer(minLength: 0)
        }
        // Playback ending (pause grace over, player quit, video ended) retracts slowly and softly,
        // whatever transaction (or none) the change arrived in. Appearing keeps its own spring.
        .transaction(value: ghost != nil) { t in
            if ghost != nil { t.animation = IslandMotion.retract }
        }
        // Now Watching ending while music keeps playing narrows the island smoothly, not in a snap.
        .transaction(value: content == .watching) { t in
            if content == .nowPlaying, t.animation == nil { t.animation = IslandMotion.retract }
        }
        .frame(width: NotchController.panelSize.width, height: NotchController.panelSize.height, alignment: .top)
        .preferredColorScheme(.dark)
        .ignoresSafeArea()
    }

    /// Where the shared album art sits: the open player's slot (Now Playing page) or the closed
    /// music wing's / song peek's thumbnail. Nil when none of them is on screen.
    private func artworkPlacement(content: NotchContent, compact: NotchContent?, scale k: CGFloat) -> IslandArtwork? {
        if model.expanded {
            guard model.page == .nowPlaying, link.offer == nil else { return nil }
            let paused = media.info.map { !$0.isPlaying } ?? false
            return IslandArtwork(size: IslandArtwork.openSize * k, radius: IslandArtwork.openRadius * k,
                                 pausedScale: paused ? IslandArtwork.pausedScale : 1)
        }
        let songPeek: Bool
        if case .transient(.songChange) = content { songPeek = true } else { songPeek = false }
        guard compact == .nowPlaying || songPeek else { return nil }
        return IslandArtwork(size: IslandArtwork.closedSize, radius: IslandArtwork.closedRadius, pausedScale: 1)
    }

    /// Identity of the collapsed content, so a new activity animates in instead of morphing text.
    private func contentKey(_ content: NotchContent) -> String {
        switch content {
        case .hud(let kind, _, _): return "hud-\(kind)"
        case .transient(let t): return "t-\(t.settingKey)"
        default: return String(describing: content).prefix(12).description
        }
    }
}

/// Flat top that melts into the screen edge with concave "ears", rounded bottom corners.
struct NotchShape: Shape {
    var bottomRadius: CGFloat
    var flare: CGFloat = 7

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(bottomRadius, flare) }
        set { bottomRadius = newValue.first; flare = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = min(bottomRadius, rect.height / 2, rect.width / 2)
        let f = min(flare, rect.width / 4, rect.height / 2)
        p.move(to: CGPoint(x: rect.minX - f, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY + f), control: CGPoint(x: rect.minX, y: rect.minY))
        // Continuous ("squircle") bottom corners like Apple's own rounded shapes: the curve starts
        // further along each edge and eases in, so there's no visible point where the rounding begins.
        let e = min(r * 1.28, rect.height - f, rect.width / 2)   // how far along each edge the curve runs
        let k = e * 0.36                                          // handle length: lower = rounder
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - e))
        p.addCurve(to: CGPoint(x: rect.minX + e, y: rect.maxY),
                   control1: CGPoint(x: rect.minX, y: rect.maxY - k),
                   control2: CGPoint(x: rect.minX + k, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - e, y: rect.maxY))
        p.addCurve(to: CGPoint(x: rect.maxX, y: rect.maxY - e),
                   control1: CGPoint(x: rect.maxX - k, y: rect.maxY),
                   control2: CGPoint(x: rect.maxX, y: rect.maxY - k))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + f))
        p.addQuadCurve(to: CGPoint(x: rect.maxX + f, y: rect.minY), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

// MARK: - Shared pieces

/// Smooth equalizer: rounded bars driven by layered sine waves at 60 fps, drawn with Canvas
/// (one cheap draw call). When playback pauses the bars glide down to rest instead of stopping dead.
struct WaveformBars: View {
    var color: Color
    var playing: Bool
    var count = 6
    var maxHeight: CGFloat = 10
    var fps: Double = 30
    var barWidth: CGFloat = 1.9
    var gap: CGFloat = 1.9
    @StateObject private var energy = WaveEnergy()
    @StateObject private var live = LiveBars()
    /// Only `isLive` is published (rarely changes); the bands themselves are read per frame.
    @ObservedObject private var audio = AudioLevels.shared
    @ObservedObject private var visibility = IslandVisibility.shared
    @EnvironmentObject private var settings: AppSettings
    private var style: String { settings.config.waveformColor }

    var body: some View {
        let width = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
        let liveOn = settings.config.waveformReactsToAudio && audio.isLive
        // Real audio arrives 20×/s and the bars glide linearly between updates: 30 fps looks the
        // same as 60 there at half the drawing. Nothing is drawn while the island can't be seen.
        let rate = liveOn ? min(fps, 30) : fps
        let paused = !visibility.visible || (!playing && energy.resting)
        // The one timeline that drives these bars (synthetic and live alike).
        TimelineView(.animation(minimumInterval: 1.0 / rate, paused: paused)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            let level = energy.step(towards: playing ? 1 : 0, at: t)
            // Real audio levels (read each frame, not observed) blended in when capture is live.
            let mix = live.step(bands: audio.bands, generation: audio.bandsGeneration, count: count, live: liveOn, at: t)
            let liveValues = live.values
            Canvas { context, size in
                for i in 0..<count {
                    let fi = Double(i)
                    // Layered waves with different speeds per bar → organic, never in lockstep.
                    let wave = 0.55 * sin(t * (3.1 + fi * 0.73) + fi * 1.9)
                        + 0.30 * sin(t * (5.7 + fi * 0.41) + fi * 0.6)
                        + 0.15 * sin(t * 9.3 + fi * 2.4)
                    let synthetic = 0.5 + 0.5 * wave               // 0...1
                    let shaped = mix > 0.001 && i < liveValues.count
                        ? (1 - mix) * synthetic + mix * liveValues[i]
                        : synthetic
                    // Flattens to a row of dots when paused, rises smoothly when playing.
                    let h = max(barWidth, size.height * CGFloat((0.22 + 0.78 * shaped) * level))
                    let x = CGFloat(i) * (barWidth + gap)
                    let rect = CGRect(x: x, y: (size.height - h) / 2, width: barWidth, height: h)
                    let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)
                    switch style {
                    case "monochrome":
                        context.fill(path, with: .color(.white.opacity(0.85)))
                    case "gradient":
                        context.fill(path, with: .linearGradient(
                            Gradient(colors: [color, color.opacity(0.35)]),
                            startPoint: CGPoint(x: rect.midX, y: rect.minY), endPoint: CGPoint(x: rect.midX, y: rect.maxY)))
                    default:
                        context.fill(path, with: .color(color))
                    }
                }
            }
            .frame(width: width, height: maxHeight)
        }
        // Decoration: the playing state is already spoken by the play/pause control.
        .accessibilityHidden(true)
        .onAppear { AudioLevels.shared.waveformAppeared() }
        .onDisappear { AudioLevels.shared.waveformDisappeared() }
    }
}

/// Per-frame interpolation of the live audio bands for one waveform: resamples the published
/// bands (low → high) to the bar count, moves linearly to each new update over one update period
/// (20 Hz → 50 ms), and cross-fades between the synthetic animation and the live one.
/// Allocation-free after the first frame.
final class LiveBars: ObservableObject {
    private(set) var values: [Double] = []
    private var from: [Double] = []
    private var to: [Double] = []
    private var segmentStart: Double = 0
    private var generation = -1
    private var mix: Double = 0
    private var last: Double = 0

    func step(bands: [Float], generation newGeneration: Int, count: Int, live: Bool, at time: Double) -> Double {
        let dt = last == 0 ? 0 : min(0.1, time - last)
        last = time
        if values.count != count {
            values = Array(repeating: 0, count: count)
            from = values
            to = values
            generation = -1
        }
        mix += ((live ? 1 : 0) - mix) * min(1, dt * 8)
        if mix < 0.001 && !live { mix = 0; generation = -1; return 0 }
        if newGeneration != generation {
            generation = newGeneration
            segmentStart = time
            let n = bands.count
            for i in 0..<count {
                from[i] = values[i]
                var target = 0.0
                if n > 0 {
                    let p = count > 1 ? Double(i) * Double(n - 1) / Double(count - 1) : 0
                    let i0 = min(n - 1, Int(p)), i1 = min(n - 1, i0 + 1)
                    let f = p - Double(i0)
                    target = Double(bands[i0]) * (1 - f) + Double(bands[i1]) * f
                }
                to[i] = target
            }
        }
        let progress = min(1, max(0, (time - segmentStart) * AudioLevels.updateRate))
        for i in 0..<count { values[i] = from[i] + (to[i] - from[i]) * progress }
        return mix
    }
}

/// Eases the waveform's energy in and out (critically damped), so play/pause transitions glide.
final class WaveEnergy: ObservableObject {
    private(set) var level: Double = 0
    /// Bars have settled flat while paused. Published (unlike `level`) so the view re-renders and
    /// pauses its TimelineView: `paused:` is only read when the body runs, so after a pause the
    /// timeline kept redrawing flat bars at 30–60 fps until something else updated the view.
    @Published private(set) var resting = true
    private var last: Double = 0

    func step(towards target: Double, at time: Double) -> Double {
        let dt = last == 0 ? 0 : min(0.1, time - last)
        last = time
        level += (target - level) * min(1, dt * 6)
        let rest = target == 0 && level < 0.01
        if rest != resting {
            // Not during the view update that called us.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.resting != rest else { return }
                self.resting = rest
            }
        }
        return level
    }
}

/// The album art shared by the closed and open island (drawn once by NotchRootView).
struct IslandArtwork: Equatable {
    static let id = "albumArt"
    static let closedSize: CGFloat = 20
    static let closedRadius: CGFloat = 5
    /// In the open player (before scaling to this Mac's notch).
    static let openSize: CGFloat = 56
    static let openRadius: CGFloat = 10
    /// Paused art sits back a little in the open player.
    static let pausedScale: CGFloat = 0.857

    var size: CGFloat
    var radius: CGFloat
    var pausedScale: CGFloat
}

private struct IslandNamespaceKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }

extension EnvironmentValues {
    /// The island's matched-geometry namespace (nil outside the island).
    var islandNamespace: Namespace.ID? {
        get { self[IslandNamespaceKey.self] }
        set { self[IslandNamespaceKey.self] = newValue }
    }
}

/// Where the album art goes in a layout. Inside the island it only reserves the space and marks the
/// position (the root draws the one shared artwork there); elsewhere it draws the art itself.
struct ArtworkSlot: View {
    let size: CGFloat
    let radius: CGFloat
    @Environment(\.islandNamespace) private var namespace

    var body: some View {
        if let namespace {
            Color.clear
                .frame(width: size, height: size)
                .matchedGeometryEffect(id: IslandArtwork.id, in: namespace, properties: .position, anchor: .center, isSource: true)
        } else {
            FlippingArtwork(size: size, radius: radius)
        }
    }
}

/// Album art that flips (3D) when the track changes.
struct FlippingArtwork: View {
    let size: CGFloat
    let radius: CGFloat
    var body: some View { FlipContainer(size: size, radius: radius) }
}

private struct ArtworkFace: View {
    let size: CGFloat
    let radius: CGFloat
    /// The picture for this face. Passed in (not read live) so the face turning away keeps the old
    /// song's art instead of showing the new one mid-flip.
    let image: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
            } else {
                Color.white.opacity(0.12)
                    .overlay(Image(systemName: "music.note").font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.8)))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
    }
}

/// Wraps the artwork so it does a 3D card flip when the SONG changes.
///
/// The flip is driven by state, not by an insertion/removal transition: the artwork view is
/// removed and re-inserted whenever the island's content changes (pausing, the song-change peek),
/// and a transition replayed the flip on every re-insertion (two flips per skip, one on pause/play).
/// Now a freshly shown artwork never flips; only a change of title|artist while it's on screen
/// does, and changes arriving mid-flip are coalesced into that one flip.
struct FlipContainer: View {
    let size: CGFloat
    let radius: CGFloat
    @ObservedObject private var media = MediaController.shared
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var flip = FlipState()

    /// Title|artist (or a constant with the flip turned off), so pause/play and seeks never flip.
    private var key: String {
        settings.config.artworkFlip ? "\(media.info?.title ?? "")|\(media.info?.artist ?? "")" : "art"
    }

    var body: some View {
        ZStack {
            ArtworkFace(size: size, radius: radius, image: flip.started ? flip.image : media.artwork)
                .id(flip.imageID)
                .transition(.opacity.animation(.easeInOut(duration: 0.18)))
                .modifier(FlipModifier(angle: flip.angle))
        }
        .frame(width: size, height: size)
        .onAppear { flip.start(key: key, image: media.artwork) }
        .onChange(of: key) { _, newKey in flip.change(to: newKey, reduceMotion: reduceMotion) }
        .onChange(of: media.artwork) { _, image in flip.artworkChanged(image) }
    }
}

/// The face the flip shows and its angle. Only `change(to:)` ever turns it.
@MainActor
final class FlipState: ObservableObject {
    @Published private(set) var image: NSImage?
    /// Bumped when the picture is swapped without a flip, for a short cross-fade.
    @Published private(set) var imageID = 0
    @Published private(set) var angle: Double = 0
    private(set) var started = false
    private(set) var shownKey = ""
    /// The key the current (or next) flip lands on.
    private var targetKey = ""
    private var flipping = false

    /// A newly shown artwork: no animation at all.
    func start(key: String, image: NSImage?) {
        guard !started else { return }
        started = true
        shownKey = key
        targetKey = key
        self.image = image
        angle = 0
    }

    /// The song changed: one flip to the newest key, however many changes arrive meanwhile.
    func change(to key: String, reduceMotion: Bool) {
        guard started else { return }
        targetKey = key
        guard key != shownKey, !flipping else { return }
        if reduceMotion {
            withAnimation(.easeInOut(duration: 0.2)) { swapFace() }
            return
        }
        flipping = true
        withAnimation(.easeIn(duration: 0.18)) { angle = 90 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                self.swapFace(crossFade: false)
                self.angle = -90
            }
            withAnimation(.snappy(duration: 0.3, extraBounce: 0)) { self.angle = 0 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let self else { return }
                self.flipping = false
                // A change that arrived while turning, and isn't on show yet: one more catch-up
                // without a second flip (a quick cross-fade).
                if self.targetKey != self.shownKey {
                    withAnimation(.easeInOut(duration: 0.18)) { self.swapFace() }
                }
            }
        }
    }

    /// New artwork for the song already shown (art arriving late, or re-sent on pause/resume):
    /// a quick cross-fade, never a flip. During a flip the turn picks it up when it swaps faces.
    func artworkChanged(_ newImage: NSImage?) {
        guard started, !flipping, targetKey == shownKey, newImage !== image else { return }
        withAnimation(.easeInOut(duration: 0.18)) {
            image = newImage
            imageID += 1
        }
    }

    /// Shows the target song's art. Mid-flip (edge-on, invisible) it's swapped in place; otherwise
    /// a new identity gives it a cross-fade.
    private func swapFace(crossFade: Bool = true) {
        shownKey = targetKey
        image = MediaController.shared.artwork
        if crossFade { imageID += 1 }
    }
}

private struct FlipModifier: ViewModifier {
    let angle: Double
    func body(content: Content) -> some View {
        content
            .rotation3DEffect(.degrees(angle), axis: (x: 0, y: 1, z: 0), perspective: 0.45)
            .scaleEffect(1 - 0.12 * abs(angle) / 90)
            .opacity(abs(angle) >= 89 ? 0 : 1)
    }
}

private struct MiniRing: View {
    let level: Int
    var body: some View {
        ZStack {
            Circle().stroke(Color.white.opacity(0.2), lineWidth: 2.5)
            Circle().trim(from: 0, to: CGFloat(level) / 100)
                .stroke(level < 20 ? Color.red : level < 50 ? Color.orange : Color.green,
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .accessibilityElement()
        .accessibilityLabel("Battery")
        .accessibilityValue("\(level)%")
    }
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds.rounded(.down)))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
        : String(format: "%d:%02d", s / 60, s % 60)
}

// MARK: - Collapsed live activities

/// Shared metrics for the Focus pop-up, so the island's width (NotchController) matches the label.
enum FocusLabel {
    static let font = Font.system(size: Wing.fontSize, weight: .semibold)
    /// Longest name shown in full; longer custom names end in "…".
    static let maxNameWidth: CGFloat = 108

    /// Width of the name as drawn (capped at `maxNameWidth`).
    static func nameWidth(_ name: String) -> CGFloat {
        let w = (name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: Wing.fontSize, weight: .semibold)]).width
        return min(maxNameWidth, ceil(w) + 1)
    }

    /// The outline variant of a filled symbol ("moon.fill" → "moon"), if the system has one.
    static func offSymbol(_ symbol: String) -> String {
        guard symbol.hasSuffix(".fill") else { return symbol }
        let outline = String(symbol.dropLast(5))
        return NSImage(systemSymbolName: outline, accessibilityDescription: nil) == nil ? symbol : outline
    }

    /// Focus's own tint names ("systemIndigoColor", …) as SwiftUI colours.
    static func tint(_ name: String) -> Color {
        switch name {
        case "systemRedColor": return .red
        case "systemOrangeColor": return .orange
        case "systemYellowColor": return .yellow
        case "systemGreenColor": return .green
        case "systemMintColor": return .mint
        case "systemTealColor": return .teal
        case "systemCyanColor": return .cyan
        case "systemBlueColor": return .blue
        case "systemPurpleColor": return .purple
        case "systemPinkColor": return .pink
        case "systemBrownColor": return .brown
        case "systemGrayColor": return .gray
        default: return .indigo
        }
    }
}

/// A streaming service's mark for the collapsed island: Netflix's red "N", YouTube's red play
/// button, otherwise the service's SF Symbol in white (a TV for an unknown site).
private struct WatchingMark: View {
    let service: WatchingService

    static func tint(for service: WatchingService) -> Color? {
        switch service.name {
        case "Netflix": return Color(red: 0.898, green: 0.035, blue: 0.078) // #E50914
        case "YouTube": return Color(red: 1.0, green: 0.0, blue: 0.0)       // #FF0000
        default: return nil
        }
    }

    var body: some View {
        Group {
            if service.name == "Netflix" {
                Text("N").font(.system(size: 17, weight: .black)).foregroundStyle(Self.tint(for: service) ?? .white)
            } else {
                Image(systemName: service.symbol).font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Self.tint(for: service) ?? .white)
                    .contentTransition(.symbolEffect(.replace))
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityLabel(service.name)
    }
}

private struct CompactActivity: View {
    let content: NotchContent
    let notchWidth: CGFloat
    let height: CGFloat
    @EnvironmentObject private var model: NotchModel
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var media = MediaController.shared
    @ObservedObject private var timer = NotchTimer.shared
    @ObservedObject private var watching = WatchingDetector.shared

    var body: some View {
        HStack(spacing: 0) {
            left.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, Wing.leadingInset)
            Color.clear.frame(width: notchWidth)
            right.frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, Wing.trailingInset)
        }
        .frame(height: height)
        .foregroundStyle(.white)
        .font(.system(size: Wing.fontSize, weight: .semibold))
    }

    @ViewBuilder private var left: some View {
        switch content {
        case .nowPlaying:
            ArtworkSlot(size: IslandArtwork.closedSize, radius: IslandArtwork.closedRadius)
        case .watching:
            // Just the service's mark; the title shows when the island opens.
            WatchingMark(service: watching.service)
        case .timer, .transient(.timerDone):
            Image(systemName: "timer").foregroundStyle(.orange)
        case .hud(let kind, let level, let muted):
            // The output's own symbol when that's on (AirPods, display…); otherwise the speaker or
            // sun, whose waves / rays fill to the level as it changes.
            let device = kind != .brightness && !muted && settings.config.hudShowsDevice ? AudioDevices.shared.current?.symbol : nil
            HStack(spacing: 6) {
                Image(systemName: device ?? HUDGlyph.symbol(brightness: kind == .brightness, muted: muted),
                      variableValue: device == nil ? HUDGlyph.variableValue(level: Double(level), muted: muted) : nil)
                    .symbolEffect(.bounce, value: muted)
                Text(kind == .brightness ? "Display" : "Sound").font(.system(size: Wing.fontSize, weight: .semibold)).lineLimit(1).fixedSize()
            }
                .font(.system(size: 13, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
        case .device:
            if case .device(_, let symbol, let level) = model.transient {
                // Bounces in as it connects; symbols with variable layers fill to the battery level.
                Image(systemName: symbol, variableValue: level.map { Double($0) / 100 })
                    .font(.system(size: 15, weight: .semibold))
                    .modifier(AppearBounce())
            }
        case .locked:
            if settings.config.lockedIndicator == "icon" {
                Image(systemName: "lock.fill").font(.system(size: height * 0.27, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            } else {
                AccentDot(color: WidgetStore.shared.systemAccent)
            }
        case .transient(.unlocked):
            UnlockGlyph(size: height * 0.27)
        case .transient(.charging(_, let state)):
            switch state {
            case .charging where settings.config.chargingAnimation == "pulse": PulsingBolt()
            case .charging: Image(systemName: "bolt.fill").foregroundStyle(.green).modifier(AppearBounce())
            case .onHold: Image(systemName: "powerplug.fill").foregroundStyle(.orange)
            case .charged: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .onBattery: Image(systemName: SFSymbol.unpluggedPlug).foregroundStyle(.white)
            }
        case .transient(.lowBattery):
            Image(systemName: "battery.25percent").foregroundStyle(.red)
        case .transient(.accessoryBattery(_, let symbol, let level)):
            Image(systemName: symbol, variableValue: Double(level) / 100).font(.system(size: 15, weight: .semibold))
                .foregroundStyle(level <= 10 ? .red : .white)
                .modifier(AppearBounce())
        case .transient(.screenshot(let url)):
            ScreenshotPeekThumb(url: url)
        case .transient(.event(_, _, let colorHex)):
            Image(systemName: "calendar").foregroundStyle(colorHex.flatMap(Color.init(hex:)) ?? .red)
        case .transient(.lowPower(let on)):
            Image(systemName: on ? "leaf.fill" : "leaf").foregroundStyle(on ? .yellow : .white)
        case .transient(.focus(let on, let mode)):
            // Like the volume pop-up: the Focus's symbol and name here, "On"/"Off" on the right.
            HStack(spacing: 6) {
                // Turning off shows the outline version of the symbol (when there is one), dimmed.
                Image(systemName: on ? mode.symbol : FocusLabel.offSymbol(mode.symbol))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(on ? FocusLabel.tint(mode.tint) : .white.opacity(0.55))
                    .modifier(AppearBounce(enabled: on))
                Text(mode.name).font(FocusLabel.font).lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: FocusLabel.maxNameWidth, alignment: .leading)
                    .fixedSize()
            }
        case .idleWeather:
            if let w = WidgetStore.shared.weather {
                Image(systemName: w.symbol).symbolRenderingMode(.multicolor).font(.system(size: height * 0.34))
            }
        case .idleNotPlaying:
            Image(systemName: "music.note").islandSecondary()
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var right: some View {
        switch content {
        case .nowPlaying:
            WaveformBars(color: media.artworkColor, playing: media.info?.isPlaying == true, count: 5, maxHeight: 12, barWidth: 2.5, gap: 1)
        case .watching:
            WaveformBars(color: WatchingMark.tint(for: watching.service) ?? .white,
                         playing: media.info?.isPlaying == true, count: 5, maxHeight: 12, barWidth: 2.5, gap: 1)
        case .timer:
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(formatDuration(timer.remaining(at: ctx.date))).monospacedDigit().foregroundStyle(.orange).lineLimit(1).fixedSize()
            }
        case .hud(_, let level, let muted):
            let percent = muted ? 0 : Int((level * 100).rounded())
            HStack(spacing: 7) {
                HUDBar(level: muted ? 0 : level, style: settings.config.hudStyle,
                       color: settings.config.hudUsesAccent ? WidgetStore.shared.systemAccent : .white)
                if settings.config.hudShowsPercent {
                    Text("\(percent)")
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(percent)))
                        .lineLimit(1)
                        .fixedSize()
                        .frame(minWidth: 26, alignment: .trailing)
                }
            }
        case .device:
            if case .device(let name, _, let level) = model.transient {
                HStack(spacing: 6) {
                    Text(name).lineLimit(1).truncationMode(.tail).font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.7)).frame(maxWidth: Wing.nameCap)
                    if let level { MiniRing(level: level).frame(width: 17, height: 17) }
                }
            }
        case .locked:
            EmptyView()
        case .transient(.charging(let level, let state)):
            HStack(spacing: 5) {
                if state == .onHold {
                    Text("On Hold").foregroundStyle(.orange).lineLimit(1)
                } else if state == .charged {
                    Text("Charged").foregroundStyle(.green).lineLimit(1)
                }
                Text("\(level)%").monospacedDigit().lineLimit(1)
                    .foregroundStyle(state == .onHold || state == .charged ? .white.opacity(0.7) : .white)
                let tint: Color = state == .onBattery ? (level < 20 ? .red : .white) : (state == .onHold ? .orange : .green)
                if state != .onBattery, settings.config.chargingAnimation == "fill" {
                    BatteryFillGlyph(level: level, color: tint)
                } else {
                    Image(systemName: BatteryLook.symbol(for: level, charging: false)).foregroundStyle(tint)
                }
            }
            .fixedSize()
        case .transient(.lowBattery(let level)):
            Text("\(level)%").monospacedDigit().foregroundStyle(.red).lineLimit(1).fixedSize()
        case .transient(.accessoryBattery(let name, _, let level)):
            HStack(spacing: 6) {
                Text(name).lineLimit(1).truncationMode(.tail).font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7)).frame(maxWidth: Wing.nameCap, alignment: .trailing)
                Text("\(level)%").monospacedDigit().foregroundStyle(level <= 10 ? .red : .orange).lineLimit(1).fixedSize()
            }
        case .transient(.screenshot):
            Text("Added to Shelf").foregroundStyle(.white.opacity(0.85)).lineLimit(1).fixedSize()
        case .transient(.event(let title, let minutes, _)):
            HStack(spacing: 4) {
                Text(title).lineLimit(1).truncationMode(.tail).frame(maxWidth: Wing.titleCap, alignment: .trailing)
                Text(minutes <= 0 ? "now" : "\(minutes)m").foregroundStyle(.white.opacity(0.6)).monospacedDigit().fixedSize()
            }
        case .transient(.lowPower(let on)):
            Text(on ? "Low Power" : "Off").foregroundStyle(on ? .yellow : .white.opacity(0.7)).lineLimit(1).fixedSize()
        case .transient(.focus(let on, let mode)):
            Text(on ? "On" : "Off").foregroundStyle(on ? FocusLabel.tint(mode.tint) : .white.opacity(0.6)).lineLimit(1).fixedSize()
        case .idleWeather:
            if let w = WidgetStore.shared.weather {
                Text("\(Int(w.temperature.rounded()))°").monospacedDigit().foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1).fixedSize() // one line, like every other compact activity
            }
        case .idleNotPlaying:
            Text("Not Playing").islandSecondary().lineLimit(1).fixedSize()
        case .transient(.unlocked):
            EmptyView()
        case .transient(.timerDone):
            Text("Done").foregroundStyle(.orange).lineLimit(1).fixedSize()
        default:
            EmptyView()
        }
    }
}

// MARK: - Expanded

private struct ExpandedNotch: View {
    let notchHeight: CGFloat
    let notchWidth: CGFloat
    @EnvironmentObject private var model: NotchModel
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var link = NotchLinkManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let pages = model.availablePages
        HStack(spacing: 0) {
            Group {
                // An incoming Notch Link file takes over the open island until it's answered.
                if let offer = link.offer {
                    LinkOfferView(offer: offer)
                } else {
                    switch model.page {
                    case .nowPlaying: NowPlayingPage()
                    case .notifications: NotificationsPage()
                    case .calendar: CalendarPage()
                    case .widgets: WidgetsPage()
                    case .shelf: ShelfPage()
                    case .timer: TimerPage()
                    }
                }
            }
            .id(link.offer == nil ? model.page.rawValue : "offer")
            .transition(.asymmetric(insertion: reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 12)), removal: .opacity))
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if pages.count > 1, settings.config.notchPageDots {
                // Each small dot sits in a 20 pt button, so it can be clicked and reached by
                // VoiceOver; the column overhangs the padding so the dots stay where they were.
                VStack(spacing: 0) {
                    ForEach(pages) { page in
                        let selected = page == model.page
                        Button { model.choosePage(page) } label: {
                            Capsule()
                                .fill(Color.white.opacity(selected ? 0.9 : 0.3))
                                .frame(width: 4, height: selected ? 12 : 4)
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(page.title)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.trailing, -8)
            }
        }
        .padding(.top, model.page == .nowPlaying && link.offer == nil ? 18 : notchHeight + 4)
        .padding(.horizontal, 18)
        .padding(.bottom, 14)
        .foregroundStyle(.white)
    }
}

private struct NowPlayingPage: View {
    @ObservedObject private var media = MediaController.shared
    @ObservedObject private var audio = AudioDevices.shared
    @ObservedObject private var spotify = SpotifyClient.shared
    @ObservedObject private var ytMusic = YTMusicBridge.shared
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        if let info = media.info {
            VStack(spacing: 12) {
                HStack(alignment: .center, spacing: 16) {
                    // Art + title: click to open the app that's playing.
                    HStack(alignment: .center, spacing: 16) {
                        ArtworkSlot(size: IslandArtwork.openSize, radius: IslandArtwork.openRadius)
                            .overlay(alignment: .bottomTrailing) {
                                if settings.config.showSourceBadge, let icon = info.appIcon {
                                    Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                                        .shadow(color: .black.opacity(0.5), radius: 2)
                                        .offset(x: 5, y: 5)
                                }
                            }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(info.displayTitle).font(.system(size: 15, weight: .semibold))
                            Text(info.artist).font(.system(size: 15))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .padding(.top, 14)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { openSource(info) }
                    .help(info.appName.map { "Open \($0)" } ?? "Open the player")
                    Spacer(minLength: 6)
                    WaveformBars(color: media.artworkColor, playing: info.isPlaying, count: 7, maxHeight: 13, fps: 60, barWidth: 2, gap: 2)
                        .padding(.top, 4)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
                .frame(height: 56)
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    let position = info.currentPosition(at: ctx.date)
                    HStack(spacing: 10) {
                        Text(formatDuration(position)).frame(width: 36, alignment: .leading)
                        GeometryReader { geo in
                            Capsule().fill(Color.white.opacity(0.18))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(media.artworkColor.opacity(0.8))
                                        .frame(width: info.duration > 0 ? geo.size.width * CGFloat(position / info.duration) : 0)
                                }
                                .contentShape(Rectangle().inset(by: -6))
                                .onTapGesture(coordinateSpace: .local) { location in
                                    guard info.duration > 0, geo.size.width > 0 else { return }
                                    let fraction = min(1, max(0, Double(location.x / geo.size.width)))
                                    media.seek(to: info.duration * fraction)
                                }
                        }
                        .frame(height: 6)
                        .accessibilityElement()
                        .accessibilityLabel("Playback position")
                        .accessibilityValue(info.duration > 0
                            ? "\(formatDuration(position)) of \(formatDuration(info.duration))" : "Live")
                        Text(info.duration > 0 ? "-" + formatDuration(info.duration - position) : "Live")
                            .frame(width: 40, alignment: .trailing)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .islandSecondary()
                }
                HStack {
                    leftControl(info)
                    Spacer()
                    control("backward.fill", 20, label: "Previous") { media.previous() }
                    Spacer()
                    control(info.isPlaying ? "pause.fill" : "play.fill", 26, label: info.isPlaying ? "Pause" : "Play") { media.playPause() }
                        .contentTransition(.symbolEffect(.replace))
                    Spacer()
                    control("forward.fill", 20, label: "Next") { media.next() }
                    Spacer()
                    Menu {
                        if spotify.connected, info.bundleIdentifier == "com.spotify.client" {
                            Section("Spotify Connect") {
                                ForEach(spotify.devices) { device in
                                    Button {
                                        Task { await spotify.transfer(to: device) }
                                    } label: {
                                        Label(device.name, systemImage: device.isActive ? "checkmark" : device.symbol)
                                    }
                                }
                                Button("Refresh Devices") { Task { await spotify.loadDevices() } }
                            }
                            Section("This Mac's output") {
                                ForEach(audio.outputs) { device in
                                    Button { audio.select(device) } label: {
                                        Label(device.name, systemImage: device.id == audio.currentID ? "checkmark" : device.symbol)
                                    }
                                }
                            }
                        } else {
                        ForEach(audio.outputs) { device in
                            Button {
                                audio.select(device)
                            } label: {
                                Label(device.name, systemImage: device.id == audio.currentID ? "checkmark" : device.symbol)
                            }
                        }
                        }
                    } label: {
                        Image(systemName: audio.current?.symbol ?? "headphones")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Audio Output")
                    .accessibilityValue(audio.current?.name ?? "")
                    .help("Audio Output")
                }
            }
        } else {
            HStack(spacing: 14) {
                ArtworkSlot(size: IslandArtwork.openSize, radius: IslandArtwork.openRadius)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Not Playing").font(.system(size: 15, weight: .semibold))
                    Text("Spotify, Music, YouTube Music or any app").font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    /// Brings the app that's playing to the front (browsers open to their window; macOS doesn't let
    /// other apps pick a tab), then closes the island.
    private func openSource(_ info: NowPlayingInfo) {
        guard settings.config.openSourceOnTap, let id = info.bundleIdentifier,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config)
        Haptics.play(.generic)
        AppDelegate.shared?.notch?.collapse()
    }

    /// The button left of "previous": Like, Shuffle or Repeat (Settings › Island). Like only appears
    /// where it works (Music/Podcasts, or Spotify once connected); otherwise Shuffle is shown.
    @ViewBuilder private func leftControl(_ info: NowPlayingInfo) -> some View {
        let choice = settings.config.notchLeftControl
        if choice == "like" {
            let youtube = YTMusicBridge.browser(for: info.bundleIdentifier) != nil
            let music = info.bundleIdentifier == "com.apple.Music"
            let spotifyApp = info.bundleIdentifier == "com.spotify.client"
            // YouTube's state counts only while its tab is the source (it lingers from the last song).
            let liked = (spotifyApp && spotify.isLiked) || (youtube && ytMusic.active && ytMusic.liked)
                || (music && media.musicFavorited)
            // Each service's own control: Apple Music "Favourite" (star), Spotify "Liked Songs"
            // (plus → green tick), YouTube Music "Like" (thumbs up); a heart elsewhere.
            let symbol: String = music ? (liked ? "star.fill" : "star")
                : spotifyApp ? (liked ? "checkmark.circle.fill" : "plus.circle")
                : youtube ? (liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                : (liked ? "heart.fill" : "heart")
            let tint: Color? = !liked ? nil
                : music ? Color(red: 0.98, green: 0.24, blue: 0.33)       // Apple Music red
                : spotifyApp ? Color(red: 0.11, green: 0.73, blue: 0.33)  // Spotify green
                : youtube ? .white : .red
            let likeLabel = music ? (liked ? "Unfavourite" : "Favourite")
                : spotifyApp ? (liked ? "Remove from Liked Songs" : "Add to Liked Songs")
                : youtube ? (liked ? "Remove like" : "Like") : "Like"
            control(symbol, 16, label: likeLabel, dim: !liked, tint: tint) {
                if info.canLike {
                    media.like()
                } else {
                    // Spotify needs the optional connection; YouTube Music needs the browser setting.
                    if youtube { YTMusicBridge.shared.refresh() } else { AppActions.shared.openSettingsPage("integrations") }
                }
            }
            .help(spotify.busyUntil != nil && spotifyApp ? "Spotify is busy — likes paused for a few minutes" : info.canLike ? likeLabel : (youtube ? (ytMusic.needsAppleEvents ?? "Open YouTube Music in the browser") : "Connect Spotify in Settings › Notifications & Apps to like songs"))
        } else if choice == "repeat" {
            control(info.repeatMode == 2 ? "repeat.1" : "repeat", 16, label: "Repeat", dim: !info.repeatOn, tint: info.repeatOn ? media.artworkColor : nil) { media.toggleRepeat() }
                .accessibilityValue(info.repeatMode == 2 ? "One" : (info.repeatOn ? "On" : "Off"))
        } else if choice == "none" {
            Color.clear.frame(width: 38, height: 34)
        } else {
            control("shuffle", 16, label: "Shuffle", dim: !info.shuffleOn, tint: info.shuffleOn ? media.artworkColor : nil) { media.toggleShuffle() }
                .accessibilityValue(info.shuffleOn ? "On" : "Off")
        }
    }

    private func control(_ symbol: String, _ size: CGFloat, label: String, dim: Bool = false, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        MediaButton(symbol: symbol, size: size, label: label, tint: tint ?? .white.opacity(dim ? 0.55 : 1), haptics: settings.config.notchHaptics, action: action)
    }
}

private struct WidgetsPage: View {
    @EnvironmentObject private var store: WidgetStore
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                if let w = store.weather {
                    item(symbol: w.symbol, multicolor: true, title: "\(Int(w.temperature.rounded()))°",
                         detail: "H:\(Int(w.high.rounded()))° L:\(Int(w.low.rounded()))°")
                    if let aqi = w.airQuality {
                        let level = AirQualityLevel(aqi: aqi)
                        item(symbol: "aqi.medium", tint: Color(red: level.rgb.0, green: level.rgb.1, blue: level.rgb.2),
                             title: "\(aqi)", detail: level.title)
                    }
                }
                if let b = store.mac {
                    item(symbol: BatteryLook.symbol(for: b.level, charging: b.isCharging),
                         tint: b.isCharging ? .green : (b.level < 20 ? .red : .white),
                         title: "\(b.level)%", detail: b.isCharging ? "Charging" : (b.isPluggedIn ? "Plugged in" : "Battery"))
                }
            }
            let devices = store.visiblePeripherals(hidden: settings.config.hiddenDevices)
            if !devices.isEmpty {
                HStack(spacing: 12) {
                    ForEach(devices.prefix(6)) { d in
                        HStack(spacing: 5) {
                            ZStack {
                                MiniRing(level: d.level).frame(width: 24, height: 24)
                                Image(systemName: d.kind.symbol).font(.system(size: 10, weight: .semibold))
                            }
                            Text("\(d.level)%").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        }
                        .help(d.displayName)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(d.displayName)
                        .accessibilityValue("\(d.level)%")
                    }
                }
            }
            if let event = store.nextEvent {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(event.colorHex.flatMap(Color.init(hex:)) ?? .red).frame(width: 3, height: 26)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(event.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Text(event.isHappeningNow ? "Now" : TimeFormat.time(event.start, h24: settings.config.use24Hour))
                            .font(.system(size: 11)).islandSecondary()
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func item(symbol: String, multicolor: Bool = false, tint: Color = .white, title: String, detail: String) -> some View {
        HStack(spacing: 7) {
            Group {
                if multicolor { Image(systemName: symbol).symbolRenderingMode(.multicolor) }
                else { Image(systemName: symbol).foregroundStyle(tint) }
            }
            .font(.system(size: 18, weight: .semibold))
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(.system(size: 15, weight: .semibold, design: .rounded)).monospacedDigit()
                Text(detail).font(.system(size: 10, weight: .medium)).islandSecondary()
            }
        }
    }
}

private struct ShelfPage: View {
    @ObservedObject private var shelf = ShelfModel.shared
    @ObservedObject private var link = NotchLinkManager.shared
    @EnvironmentObject private var model: NotchModel

    var body: some View {
        VStack(spacing: 8) {
            shelfArea
            // Notch Link: files on their way, or "Send to" right after a drop.
            if let transfer = link.transfers.last {
                LinkTransferBar(transfer: transfer).padding(.horizontal, 4)
                    .transition(.opacity)
            } else if !link.candidates.isEmpty, !link.reachable.isEmpty {
                LinkSendStrip().padding(.horizontal, 4)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: link.transfers.isEmpty)
        .animation(.easeInOut(duration: 0.2), value: link.candidates.isEmpty)
    }

    private var shelfArea: some View {
        let border = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Group {
            if shelf.items.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 22))
                    Text("Drop files, images, links or text").font(.system(size: 13, weight: .medium))
                    Text("Drag them back out to any app").font(.system(size: 11))
                        .islandSecondary()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        // Newest first.
                        ForEach(shelf.items.reversed(), id: \.self) { url in
                            ShelfItemView(url: url)
                        }
                    }
                    .padding(8)
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if !shelf.items.isEmpty {
                Button("Clear All") { shelf.confirmAndClear() }
                    .buttonStyle(IslandPillButtonStyle())
                    .padding(4)
            }
        }
        .overlay(alignment: .bottom) {
            if let notice = shelf.notice {
                Text(notice).font(.system(size: 11, weight: .semibold))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.75)))
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: shelf.notice)
        .background(border.strokeBorder(Color.white.opacity(model.dropTargeted ? 0.6 : 0.14),
                                        style: StrokeStyle(lineWidth: 1.3, dash: [5, 4])))
    }
}

/// One shelf item: its Quick Look thumbnail (Finder icon until that arrives) and name; drag it out,
/// double-click to open, hover for a remove button.
private struct ShelfItemView: View {
    let url: URL
    @ObservedObject private var shelf = ShelfModel.shared
    @StateObject private var hover = RowHover()

    var body: some View {
        VStack(spacing: 3) {
            Image(nsImage: shelf.thumbnails[url] ?? NSWorkspace.shared.icon(forFile: url.path))
                .resizable().aspectRatio(contentMode: .fit).frame(width: 40, height: 40)
            Text(url.lastPathComponent).font(.system(size: 10, weight: .medium))
                .lineLimit(2).multilineTextAlignment(.center).frame(width: 64)
        }
        .overlay(alignment: .topTrailing) {
            if hover.on {
                Button { shelf.remove(url) } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                        .symbolRenderingMode(.palette).foregroundStyle(.white, Color.black.opacity(0.7))
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .offset(x: 7, y: -9)
                .help("Remove from Shelf")
                .accessibilityLabel("Remove from Shelf")
            }
        }
        .onHover { hover.on = $0 }
        .onAppear { shelf.loadThumbnail(url) }
        .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
        .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
        .contextMenu {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("AirDrop…") { NSSharingService(named: .sendViaAirDrop)?.perform(withItems: [url]) }
            LinkSendMenu(url: url)
            Divider()
            Button("Remove from Shelf") { shelf.remove(url) }
            Button("Clear Shelf…") { shelf.confirmAndClear() }
        }
    }
}

private struct TimerPage: View {
    @ObservedObject private var timer = NotchTimer.shared
    private let presets = [1, 5, 10, 15, 25, 45]

    var body: some View {
        HStack(spacing: 20) {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let remaining = timer.remaining(at: ctx.date)
                ZStack {
                    Circle().stroke(Color.white.opacity(0.15), lineWidth: 6)
                    Circle()
                        .trim(from: 0, to: timer.isRunning && timer.total > 0 ? CGFloat(remaining / timer.total) : 0)
                        .stroke(Color.orange, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text(timer.isRunning ? formatDuration(remaining) : "0:00")
                        .font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                }
                .frame(width: 88, height: 88)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Timer")
                .accessibilityValue(timer.isRunning ? "\(formatDuration(remaining)) remaining" : "Not running")
            }
            VStack(alignment: .leading, spacing: 8) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(56), spacing: 6), count: 3), spacing: 6) {
                    ForEach(presets, id: \.self) { minutes in
                        Button { timer.start(minutes: minutes) } label: {
                            Text("\(minutes)m").font(.system(size: 13, weight: .semibold))
                                .frame(width: 54, height: 26)
                                .background(Capsule().fill(Color.white.opacity(0.12)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(minutes) minute timer")
                    }
                }
                if timer.isRunning {
                    Button { timer.cancel() } label: {
                        Label("Cancel", systemImage: "xmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.orange)
                            .frame(minHeight: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Notification banner

/// A mirrored notification: app icon, title and message under the notch (click to open the app).
private struct NotificationBanner: View {
    let note: MirroredNotification
    let notchHeight: CGFloat
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Group {
                if let icon = note.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.badge.fill").resizable().foregroundStyle(.white.opacity(0.7))
                }
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(note.title.isEmpty ? note.appName : note.title)
                        .font(.system(size: 13, weight: .semibold))
                    Spacer(minLength: 6)
                    Text(note.appName).font(.system(size: 10, weight: .medium))
                        .islandSecondary()
                }
                .lineLimit(1)
                if settings.config.notificationShowBody {
                    Text([note.subtitle, note.body].filter { !$0.isEmpty }.joined(separator: " — "))
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(2)
                }
            }
            if note.canReply {
                Image(systemName: "arrowshape.turn.up.left.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .islandGlass(Circle())
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.white)
        .padding(11)
        .notificationPlatter(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityHint(note.canReply ? "Opens a reply" : "Opens \(note.appName)")
        .padding(.top, notchHeight + 4)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Scale + fade (blur only where asked for), used for content appearing inside the island.
private struct SoftAppear: ViewModifier {
    var progress: CGFloat
    var scale: CGFloat = 0.9
    var blur: CGFloat = 0
    func body(content: Content) -> some View {
        // Blur only where asked for, and only while it's non-zero: a blur filter on the large
        // expanded view is expensive enough to make the animation stutter.
        let r = blur * (1 - progress)
        let shown = content
            .opacity(Double(progress))
            .scaleEffect(scale + (1 - scale) * progress, anchor: .top)
        if r > 0.01 { shown.blur(radius: r) } else { shown }
    }
}

// MARK: - Lock animations

/// A padlock whose shackle snaps shut (locked) or springs open (unlocked) when it appears.
struct AnimatedPadlock: View {
    let locked: Bool
    @StateObject private var state = PadlockState()

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let bodyH = h * 0.55
            ZStack(alignment: .bottom) {
                // Shackle
                Shackle()
                    .stroke(Color.white, style: StrokeStyle(lineWidth: w * 0.16, lineCap: .round))
                    .frame(width: w * 0.62, height: h * 0.5)
                    .offset(x: state.open ? w * 0.18 : 0, y: -(bodyH - w * 0.05) - (state.open ? h * 0.12 : 0))
                    .rotationEffect(.degrees(state.open ? 12 : 0), anchor: .bottomTrailing)
                // Body
                RoundedRectangle(cornerRadius: w * 0.18, style: .continuous)
                    .fill(Color.white)
                    .frame(width: w, height: bodyH)
                    .scaleEffect(state.pulse ? 1.06 : 1)
            }
            .frame(width: w, height: h, alignment: .bottom)
        }
        .onAppear {
            // Reduce Motion: just the final pose.
            guard !IslandMotion.reduceMotion else { state.open = !locked; return }
            // Start in the opposite pose, then snap into place with one small pulse.
            state.open = locked
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                withAnimation(.snappy(duration: 0.3)) { state.open = !locked }
                withAnimation(.snappy(duration: 0.2).delay(0.18)) { state.pulse = true }
                withAnimation(.snappy(duration: 0.25).delay(0.36)) { state.pulse = false }
            }
        }
    }
}

private final class PadlockState: ObservableObject {
    @Published var open = false
    @Published var pulse = false
}

private struct Shackle: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let r = rect.width / 2
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.midX, y: rect.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return p
    }
}

/// A small, still accent-coloured dot while the Mac is locked (no glow, nothing animating).
struct AccentDot: View {
    let color: Color

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .frame(width: 18, height: 18)
            .accessibilityHidden(true)
    }
}

// MARK: - Symbol effects

/// One SF Symbol bounce shortly after the view appears (a device connecting, the charger going
/// in, Focus turning on). Runs once; nothing repeats while idle.
struct AppearBounce: ViewModifier {
    var enabled = true
    @StateObject private var trigger = BounceTrigger()

    func body(content: Content) -> some View {
        content
            .symbolEffect(.bounce.up.byLayer, value: trigger.count)
            .onAppear {
                guard enabled, !IslandMotion.reduceMotion else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { trigger.count += 1 }
            }
    }
}

private final class BounceTrigger: ObservableObject {
    @Published var count = 0
}

// MARK: - Media button

/// A media control that presses in slightly and plays ONE symbol effect when tapped: the skip
/// buttons wiggle in their direction, the others bounce. Reduce Motion: no symbol effect at all.
private struct MediaButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    let tint: Color
    let haptics: Bool
    let action: () -> Void
    @StateObject private var taps = TapCounter()
    @ObservedObject private var media = MediaController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isForward: Bool { symbol.contains("forward") }
    private var isBackward: Bool { symbol.contains("backward") }

    var body: some View {
        Button {
            if haptics { Haptics.play(.generic) }
            taps.count += 1
            let direction: CGFloat = isForward ? 1 : (isBackward ? -1 : 0)
            if direction != 0 { NotchModel.shared.jiggle(direction) }
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(tint)
                // Skip buttons: directional wiggle (driven by the media controller, so it also plays for
                // key/swipe skips and survives the view rebuilding). Others bounce.
                .modifier(SkipWiggle(forward: isForward && !reduceMotion ? media.skipForwardCount : 0,
                                     back: isBackward && !reduceMotion ? media.skipBackCount : 0))
                .symbolEffect(.bounce, value: isForward || isBackward || reduceMotion ? 0 : taps.count)
                .contentTransition(.symbolEffect(.replace.offUp))
                .frame(width: 38, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(SquishButtonStyle())
        .accessibilityLabel(label)
        .help(label)
    }
}

/// Directional SF Symbol wiggle for the skip buttons (macOS 15+; a bounce before that).
private struct SkipWiggle: ViewModifier {
    let forward: Int
    let back: Int
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .symbolEffect(.wiggle.right.byLayer, options: .speed(1.1), value: forward)
                .symbolEffect(.wiggle.left.byLayer, options: .speed(1.1), value: back)
        } else {
            content.symbolEffect(.bounce, value: forward + back)
        }
    }
}

private final class TapCounter: ObservableObject {
    @Published var count = 0
}

/// Press feedback like Apple's controls: a slight press-in that settles without bouncing.
private struct SquishButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}

/// A small capsule text button in the island ("Clear All"): 24 pt tall, so it's easy to hit.
private struct IslandPillButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.75))
            .padding(.horizontal, 9)
            .frame(minHeight: 24)
            .background(Capsule().fill(Color.white.opacity(configuration.isPressed ? 0.18 : 0.1)))
            .contentShape(Capsule())
    }
}

// MARK: - Song-change peek

/// Quick Peek when the song changes: the compact row stays on top and one centred line
/// "♪ Title · Artist" appears underneath.
private struct SongPeek: View {
    let title: String
    let artist: String
    let notchHeight: CGFloat
    @ObservedObject private var media = MediaController.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                ArtworkSlot(size: IslandArtwork.closedSize, radius: IslandArtwork.closedRadius)
                Spacer()
                WaveformBars(color: media.artworkColor, playing: true, count: 5, maxHeight: 12, barWidth: 2.5, gap: 1)
            }
            .padding(.horizontal, Wing.trailingInset)
            .frame(height: notchHeight)
            Text("♪ \(title) · \(artist)")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .padding(.top, 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Tall transient cards get round, pill-like corners instead of the compact island's small ones.
private func isPeek(_ content: NotchContent) -> Bool {
    switch content {
    case .transient(.songChange), .transient(.notification): return true
    default: return false
    }
}

// MARK: - Notifications page

/// Recent notifications in the open island. Click to open the app; Messages can be replied to here.
private struct NotificationsPage: View {
    @ObservedObject private var mirror = NotificationMirror.shared
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var reply = ReplyState.shared

    var body: some View {
        if !settings.config.mirrorNotifications || !mirror.hasAccess {
            VStack(spacing: 6) {
                Image(systemName: "app.badge").font(.system(size: 20))
                Text(settings.config.mirrorNotifications ? "Allow Full Disk Access to see notifications here" : "Notifications are turned off")
                    .font(.system(size: 13, weight: .medium))
                Button("Open Settings") { AppActions.shared.openSettingsPage("integrations") }
                    .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor)
                    .frame(minHeight: 24)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(.white.opacity(0.8))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if mirror.recent.isEmpty {
            Text("No Notifications").font(.system(size: 13, weight: .medium))
                .islandSecondary()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 6) {
                HStack {
                    Text("Notifications").font(.system(size: 11, weight: .semibold)).islandSecondary()
                    Spacer()
                    Button("Clear All") { withAnimation(IslandMotion.page) { mirror.clearAll() } }
                        .buttonStyle(IslandPillButtonStyle())
                }
                .padding(.horizontal, 4)
                ScrollView(.vertical, showsIndicators: false) {
                    GlassGroup {
                        VStack(spacing: 6) {
                            ForEach(mirror.recent.prefix(8)) { note in
                                NotificationRow(note: note, reply: reply)
                                    .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity),
                                                            removal: .scale(scale: 0.9).combined(with: .opacity)))
                            }
                        }
                    }
                }
            }
        }
    }
}

final class ReplyState: ObservableObject {
    static let shared = ReplyState()
    @Published var activeID: Int64?
    @Published var text = ""
    @Published var status: String?
}

private struct NotificationRow: View {
    let note: MirroredNotification
    @ObservedObject var reply: ReplyState
    @EnvironmentObject private var settings: AppSettings

    @StateObject private var hover = RowHover()

    var canReply: Bool { settings.config.notificationReply && note.canReply }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .top, spacing: 9) {
                Group {
                    if let icon = note.icon { Image(nsImage: icon).resizable() }
                    else { Image(systemName: "app.badge.fill").resizable() }
                }
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(note.appName).font(.system(size: 10, weight: .semibold))
                            .islandSecondary().lineLimit(1)
                        Spacer(minLength: 4)
                        // Updated once a minute (a per-second relative date redrew every row constantly).
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(shortAgo(note.date, now: context.date)).font(.system(size: 10))
                                .islandSecondary()
                        }
                        if hover.on {
                            // A 24 pt target around the 11 pt glyph; the negative padding keeps the
                            // row's height unchanged while it shows.
                            Button { withAnimation(IslandMotion.page) { NotificationMirror.shared.dismiss(note.id) } } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                                    .frame(width: 24, height: 24)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .padding(-6)
                            .accessibilityLabel("Dismiss")
                            .transition(.opacity)
                        }
                    }
                    if !note.title.isEmpty {
                        Text(note.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    }
                    if settings.config.notificationShowBody {
                        Text([note.subtitle, note.body].filter { !$0.isEmpty }.joined(separator: " — "))
                            .font(.system(size: 11)).foregroundStyle(.white.opacity(0.7)).lineLimit(3)
                    }
                }
                if canReply {
                    Button {
                        withAnimation(IslandMotion.page) {
                            reply.activeID = reply.activeID == note.id ? nil : note.id
                            reply.text = ""
                            reply.status = nil
                        }
                    } label: {
                        Image(systemName: "arrowshape.turn.up.left.fill").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.7)).frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(SquishButtonStyle())
                    .accessibilityLabel("Reply")
                    .help("Reply")
                }
            }
            if reply.activeID == note.id {
                HStack(spacing: 6) {
                    TextField("Reply to \(note.title)…", text: $reply.text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .islandGlass(Capsule())
                        .onSubmit { send() }
                    Button(action: send) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)).foregroundStyle(Color.accentColor)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(SquishButtonStyle())
                    .accessibilityLabel("Send")
                    .disabled(reply.text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let status = reply.status {
                    Text(status).font(.system(size: 11)).islandSecondary(0.6)
                }
            }
        }
        .padding(10)
        .notificationPlatter(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hover.on = inside } }
        .onTapGesture {
            // Messages: tap opens (or closes) the reply. Other apps: open the app.
            if canReply {
                guard reply.activeID != note.id else { return }
                withAnimation(IslandMotion.page) {
                    reply.activeID = note.id
                    reply.text = ""
                    reply.status = nil
                }
                AppDelegate.shared?.notch?.focusPanel()
                return
            }
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: note.bundleID) else { return }
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    private func send() {
        let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        reply.status = "Sending…"
        MessagesReply.send(text, to: note.title) { ok in
            reply.status = ok ? "Sent" : "Couldn't send — open Messages to reply"
            if ok {
                reply.text = ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                    withAnimation(IslandMotion.page) { reply.activeID = nil }
                    reply.status = nil
                }
            }
        }
    }
}

/// Replies to a Messages conversation by the sender's name (the notification title), via the
/// Messages AppleScript dictionary. macOS asks once for permission to control Messages.
enum MessagesReply {
    static func send(_ text: String, to sender: String, completion: @escaping (Bool) -> Void) {
        func escape(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let source = """
        tell application "Messages"
            set target to missing value
            try
                set target to first chat whose name is "\(escape(sender))"
            end try
            if target is missing value then
                repeat with c in chats
                    try
                        if name of c is "\(escape(sender))" then
                            set target to c
                            exit repeat
                        end if
                    end try
                end repeat
            end if
            if target is missing value then
                set target to participant "\(escape(sender))" of (1st account whose service type = iMessage)
            end if
            send "\(escape(text))" to target
        end tell
        """
        appleScriptQueue.async {
            var error: NSDictionary?
            // A script that can't even be created must not be reported as "Sent".
            let ran = NSAppleScript(source: source).map { script in
                _ = script.executeAndReturnError(&error)
                return true
            } ?? false
            DispatchQueue.main.async { completion(ran && error == nil) }
        }
    }
}

// MARK: - Unlock glyph

/// The closed lock briefly morphs into an open lock, then the activity fades away.
private struct UnlockGlyph: View {
    let size: CGFloat
    @StateObject private var state = UnlockState()

    var body: some View {
        Image(systemName: state.open ? "lock.open.fill" : "lock.fill")
            .font(.system(size: size, weight: .semibold))
            .foregroundStyle(.white.opacity(0.85))
            .contentTransition(.symbolEffect(.replace))
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.open = true }
                }
            }
    }
}

private final class UnlockState: ObservableObject {
    @Published var open = false
}

// MARK: - HUD bar

/// Volume / brightness level: plain, gradient or segmented (Settings › Island).
private struct HUDBar: View {
    let level: Float
    let style: String
    let color: Color
    private let width: CGFloat = 44

    /// Green when low → yellow → orange → red near 100 %.
    static func levelColor(_ level: Float) -> Color {
        let stops: [(Float, (Double, Double, Double))] = [
            (0.0, (0.20, 0.84, 0.45)), (0.5, (0.98, 0.84, 0.26)), (0.8, (1.0, 0.58, 0.20)), (1.0, (1.0, 0.27, 0.23)),
        ]
        let l = min(1, max(0, level))
        for i in 1..<stops.count where l <= stops[i].0 {
            let (a, ca) = stops[i - 1], (b, cb) = stops[i]
            let t = Double((l - a) / (b - a))
            return Color(red: ca.0 + (cb.0 - ca.0) * t, green: ca.1 + (cb.1 - ca.1) * t, blue: ca.2 + (cb.2 - ca.2) * t)
        }
        return Color(red: 1.0, green: 0.27, blue: 0.23)
    }

    private static let spectrum = LinearGradient(
        colors: [levelColor(0), levelColor(0.5), levelColor(0.8), levelColor(1)],
        startPoint: .leading, endPoint: .trailing)

    var body: some View {
        Group {
            if style == "level" {
                // The bar takes the colour of the current level (a flat fill, no glow).
                let tint = HUDBar.levelColor(level)
                Capsule().fill(tint.opacity(0.2)).frame(width: width, height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(tint)
                            .frame(width: max(level > 0 ? 3 : 0, width * CGFloat(level)), height: 3)
                    }
                    .animation(.easeOut(duration: 0.2), value: level)
            } else if style == "gradient" {
                // Whole green→red spectrum, revealed up to the level.
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18)).frame(width: width, height: 4)
                    Capsule().fill(HUDBar.spectrum).frame(width: width, height: 4)
                        .mask(alignment: .leading) {
                            Capsule().frame(width: max(level > 0 ? 4 : 0, width * CGFloat(level)), height: 4)
                        }
                }
            } else if style == "glow" {
                // Kept for saved settings: now a thin flat bar (no glow).
                Capsule().fill(color.opacity(0.22)).frame(width: width, height: 3)
                    .overlay(alignment: .leading) {
                        Capsule().fill(color)
                            .frame(width: max(level > 0 ? 3 : 0, width * CGFloat(level)), height: 3)
                    }
            } else if style == "segments" {
                HStack(spacing: 2) {
                    ForEach(0..<10, id: \.self) { i in
                        Capsule()
                            .fill(Float(i) < (level * 10).rounded(.up) ? color : Color.white.opacity(0.2))
                            .frame(width: (width - 18) / 10, height: 6)
                    }
                }
            } else {
                Capsule().fill(Color.white.opacity(0.22)).frame(width: width, height: 5)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(style == "gradient"
                                  ? AnyShapeStyle(LinearGradient(colors: [color.opacity(0.55), color], startPoint: .leading, endPoint: .trailing))
                                  : AnyShapeStyle(color))
                            .frame(width: max(level > 0 ? 3 : 0, width * CGFloat(level)), height: 5)
                    }
            }
        }
        .animation(.snappy(duration: 0.18), value: level)
        .accessibilityElement()
        .accessibilityLabel("Level")
        .accessibilityValue("\(Int((level * 100).rounded()))%")
    }
}

// MARK: - Calendar page

/// Month grid on the left (today highlighted, dots on days with events) and upcoming events on the right.
private struct CalendarPage: View {
    @EnvironmentObject private var store: WidgetStore
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            MonthGrid(eventDays: store.eventDays)
                .frame(width: 160)
            VStack(alignment: .leading, spacing: 7) {
                Text(TimeFormat.date(Date(), long: true)).font(.system(size: 13, weight: .semibold))
                    .islandSecondary(0.6)
                if store.upcomingEvents.isEmpty {
                    if let w = store.weather {
                        HStack(spacing: 6) {
                            Image(systemName: w.symbol).symbolRenderingMode(.multicolor)
                            Text("Your day is clear · \(Int(w.temperature.rounded()))° \(w.condition)")
                        }
                        .font(.system(size: 13, weight: .medium))
                    } else {
                        Text(store.calendarStatus ?? "Your day is clear")
                            .font(.system(size: 13, weight: .medium))
                    }
                } else {
                    ForEach(Array(store.upcomingEvents.prefix(3).enumerated()), id: \.offset) { _, event in
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                .fill(event.colorHex.flatMap(Color.init(hex:)) ?? .red)
                                .frame(width: 3, height: 26)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(event.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text(event.isHappeningNow ? "Now" : "\(TimeFormat.time(event.start, h24: settings.config.use24Hour)) – \(TimeFormat.time(event.end, h24: settings.config.use24Hour))")
                                    .font(.system(size: 11)).islandSecondary()
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct MonthGrid: View {
    let eventDays: Set<Int>

    var body: some View {
        let calendar = Calendar.current
        let today = Date()
        let interval = calendar.dateInterval(of: .month, for: today)!
        let firstWeekday = calendar.component(.weekday, from: interval.start)
        let lead = (firstWeekday - calendar.firstWeekday + 7) % 7
        let days = calendar.range(of: .day, in: .month, for: today)!.count
        let todayDay = calendar.component(.day, from: today)
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        let ordered = Array(symbols[(calendar.firstWeekday - 1)...] + symbols[..<(calendar.firstWeekday - 1)])
        let columns = Array(repeating: GridItem(.fixed(19), spacing: 3), count: 7)

        VStack(alignment: .leading, spacing: 4) {
            Text(today.formatted(.dateTime.month(.wide))).font(.system(size: 13, weight: .bold))
                .foregroundStyle(.red)
            // One ForEach over cells with unique ids: separate ForEach loops over 0..<7, 0..<lead
            // and 1...days repeated ids, and the lazy grid dropped the first days of the month.
            let cells: [(id: String, day: Int?, weekday: String?)] =
                ordered.enumerated().map { ("w\($0.offset)", nil, $0.element) }
                + (0..<lead).map { ("l\($0)", nil, nil) }
                + (1...days).map { ("d\($0)", $0, nil) }
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(cells, id: \.id) { cell in
                    if let s = cell.weekday {
                        Text(s).font(.system(size: 10, weight: .semibold)).islandSecondary()
                    } else if let day = cell.day {
                        dayCell(day, today: todayDay)
                    } else {
                        Color.clear.frame(height: 16)
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(today.formatted(.dateTime.month(.wide).year()))
    }

    private func dayCell(_ day: Int, today: Int) -> some View {
        // The event dot hangs just under the number, inside the same 16 pt row.
        Text("\(day)")
            .font(.system(size: 10, weight: day == today ? .bold : .medium))
            .monospacedDigit()
            .foregroundStyle(day == today ? .white : .white.opacity(day < today ? 0.55 : 0.85))
            .frame(width: 19, height: 14)
            .background(Circle().fill(day == today ? Color.red : .clear).frame(width: 17, height: 17))
            .overlay(alignment: .bottom) {
                Circle().fill(eventDays.contains(day) && day != today ? Color.white.opacity(0.6) : .clear)
                    .frame(width: 3, height: 3)
                    .offset(y: 3)
            }
            .frame(height: 16, alignment: .top)
    }
}

// MARK: - Right-click menu

/// Right-click on the island: quick actions and the way into Settings.
private struct IslandContextMenu: View {
    let controller: NotchController
    @EnvironmentObject private var model: NotchModel
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        Button("Settings…") { AppActions.shared.openSettings() }
        Divider()
        Button("Quit Notch") { NSApp.terminate(nil) }
    }
}

// MARK: - Glass

extension View {
    /// Apple's Liquid Glass on macOS 26+, frosted material before that.
    @ViewBuilder
    func islandGlass<S: Shape>(_ shape: S) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}

extension View {
    /// Notification banners and rows: Liquid Glass or solid, per Settings › Notifications & Apps.
    func notificationPlatter<S: Shape>(_ shape: S) -> some View {
        modifier(NotificationPlatter(shape: shape))
    }

    /// Secondary text in the island: never fainter than `opacity` (0.55, about 5.9:1 on black),
    /// and 0.7 with Increase Contrast.
    func islandSecondary(_ opacity: Double = IslandInk.secondary) -> some View {
        modifier(IslandSecondaryText(opacity: opacity))
    }
}

/// Text opacities for the (always dark) island.
enum IslandInk {
    static let secondary: Double = 0.55
    static let increasedContrast: Double = 0.7

    static func secondary(_ opacity: Double, increasedContrast: Bool) -> Double {
        increasedContrast ? max(Self.increasedContrast, opacity) : max(secondary, opacity)
    }
}

private struct IslandSecondaryText: ViewModifier {
    let opacity: Double
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.foregroundStyle(.white.opacity(IslandInk.secondary(opacity, increasedContrast: contrast == .increased)))
    }
}

/// The platter styles; with Reduce Transparency the see-through ones (clear, tinted) are solid.
private struct NotificationPlatter<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let style = AppSettings.shared.config.notificationStyle
        switch reduceTransparency && ["clear", "tinted"].contains(style) ? "solid" : style {
        case "solid": content.background(shape.fill(Color.white.opacity(0.09)))
        case "dark": content.background(shape.fill(Color.black.opacity(0.55)))
        case "light": content.background(shape.fill(Color.white.opacity(0.22)))
        case "clear":
            if #available(macOS 26.0, *) { content.glassEffect(.clear, in: shape) } else { content.islandGlass(shape) }
        case "tinted":
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular.tint(Color.accentColor.opacity(0.35)), in: shape)
            } else {
                content.background(shape.fill(Color.accentColor.opacity(0.25)))
            }
        default: content.islandGlass(shape)
        }
    }
}

private final class RowHover: ObservableObject { @Published var on = false }

/// "now", "5m", "2h", "3d" (localised: see RelativeAge).
func shortAgo(_ date: Date, now: Date) -> String {
    RelativeAge.short(now.timeIntervalSince(date))
}

/// Groups glass shapes so they render together (much cheaper than separate glass layers).
struct GlassGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 6) { content }
        } else {
            content
        }
    }
}

/// SF Symbols newer than macOS 14 render as an empty image there, so pick a fallback at runtime.
enum SFSymbol {
    /// "powerplug.portrait" is macOS 15+; "powerplug" exists since macOS 12.
    static let unpluggedPlug: String = NSImage(systemSymbolName: "powerplug.portrait", accessibilityDescription: nil) != nil
        ? "powerplug.portrait" : "powerplug"

    /// First of `names` that actually renders on this OS; the last is the guaranteed fallback so
    /// `Image(systemName:)` is never blank.
    static func first(_ names: String...) -> String {
        for name in names where NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil { return name }
        return names.last ?? ""
    }

    /// Regular AirPods glyph: the two-earbud "airpods.gen3" where available, else the classic "airpods".
    static let airpods: String = first("airpods.gen3", "airpods")

    /// Best earbud glyph for a device name: AirPods Pro and Max keep their own symbol; everything
    /// else (plain AirPods and the combined pair) uses the regular AirPods glyph — never a generic
    /// headphones icon.
    static func earbuds(for name: String) -> String {
        let t = name.lowercased()
        if t.contains("max") { return first("airpodsmax", "airpods.gen3", "airpods") }
        if t.contains("pro") { return first("airpodspro", "airpods.gen3", "airpods") }
        return airpods
    }

    /// Icon for a connected peripheral, routing AirPods (split, combined, or reported as one device)
    /// to the AirPods glyphs and leaving every other device its own symbol.
    static func symbol(for device: DeviceBattery) -> String {
        switch device.kind {
        case .earbuds: return earbuds(for: device.name)
        case .earbudLeft: return device.kind.symbol
        case .earbudRight: return device.kind.symbol
        case .headphones where device.name.lowercased().contains("airpod"): return earbuds(for: device.name)
        default: return device.kind.symbol
        }
    }
}

#if DEBUG
// MARK: - Snapshot renders (debug builds only)

/// Island states drawn off-screen for `--snapshot <dir> --ui`, at a 185 × 37.5 pt notch (scale 1).
@MainActor
enum IslandSnapshot {
    static let geometry = NotchGeometry(centerX: 0, screenTop: 0, width: 185, height: 37.5, hasNotch: true)

    /// A closed island showing `content` (sized by the same rules as the live island).
    static func compact(_ content: NotchContent) -> some View {
        let g = geometry
        let size = NotchController.size(for: content, geometry: g, scale: 1, transient: nil,
                                        hudShowsPercent: AppSettings.shared.config.hudShowsPercent)
        let r = IslandCorners.closed
        let shape = NotchShape(bottomRadius: r.bottom, flare: r.flare)
        return ZStack(alignment: .top) {
            shape.fill(Color.black)
            CompactActivity(content: content, notchWidth: g.width, height: g.height)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
        .overlay(alignment: .top) {
            // Where the camera housing is, for checking the wings clear it.
            Rectangle().stroke(Color.red.opacity(0.5), lineWidth: 1).frame(width: g.width, height: g.height)
        }
    }

    /// The open island on `page`.
    static func expanded(_ page: NotchPage) -> some View {
        let g = geometry
        let size = NotchController.expandedSize(geometry: g, scale: 1)
        let r = IslandCorners.expanded
        let shape = NotchShape(bottomRadius: r.bottom, flare: r.flare)
        NotchModel.shared.page = page
        return ZStack(alignment: .top) {
            shape.fill(Color.black)
            ExpandedNotch(notchHeight: g.height, notchWidth: g.width)
                .frame(width: size.width, height: size.height)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
    }

    static func banner(_ note: MirroredNotification) -> some View {
        let g = geometry
        let size = NotchController.size(for: .transient(.notification(note)), geometry: g, scale: 1, transient: nil, hudShowsPercent: false)
        let shape = NotchShape(bottomRadius: IslandCorners.peek.bottom, flare: IslandCorners.peek.flare)
        return ZStack(alignment: .top) {
            shape.fill(Color.black)
            NotificationBanner(note: note, notchHeight: g.height)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
    }

    static func songPeek(title: String, artist: String) -> some View {
        let g = geometry
        let size = NotchController.size(for: .transient(.songChange(title: title, artist: artist)), geometry: g, scale: 1, transient: nil, hudShowsPercent: false)
        let shape = NotchShape(bottomRadius: IslandCorners.peek.bottom, flare: IslandCorners.peek.flare)
        return ZStack(alignment: .top) {
            shape.fill(Color.black)
            SongPeek(title: title, artist: artist, notchHeight: g.height)
        }
        .frame(width: size.width, height: size.height)
        .clipShape(shape)
    }
}
#endif
