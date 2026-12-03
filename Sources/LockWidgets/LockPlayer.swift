import AppKit
import SwiftUI
import LockWidgetsCore

// MARK: - State

/// Runtime state of the lock-screen player (not saved): its size and the open output list.
@MainActor
final class LockPlayerState: ObservableObject {
    static let shared = LockPlayerState()
    @Published var large = false
    @Published var showingOutputs = false
    /// Pointer tilt for the artwork, kept out of the published state so moving the pointer only
    /// redraws the artwork.
    let tilt = ArtworkTilt()

    /// Each lock starts compact (or large, if the user chose that) with the output list closed.
    func reset(opensLarge: Bool) {
        large = opensLarge
        showingOutputs = false
        tilt.settle()
    }
}

/// Normalised pointer offset (-1...1 on each axis) over the player.
@MainActor
final class ArtworkTilt: ObservableObject {
    @Published private(set) var offset: CGSize = .zero
    var cardSize: CGSize = .zero

    func track(_ point: CGPoint) {
        // Don't tilt while a button is held (dragging the scrubber, pressing a control).
        guard NSEvent.pressedMouseButtons == 0, cardSize.width > 0, cardSize.height > 0 else { return }
        let x = max(-1, min(1, (point.x / cardSize.width) * 2 - 1))
        let y = max(-1, min(1, (point.y / cardSize.height) * 2 - 1))
        withAnimation(.interactiveSpring(response: 0.3, dampingFraction: 0.86)) { offset = CGSize(width: x, height: y) }
    }

    func settle() {
        guard offset != .zero else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { offset = .zero }
    }
}

// MARK: - Section (window root)

/// The music player as its own movable piece on the lock screen.
struct LockPlayerSection: View {
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var media = MediaController.shared
    @Environment(\.isWidgetPreview) private var isPreview
    var screenKey: String? = nil

    var body: some View {
        if settings.config.lockScreenPlayer, media.info != nil || isPreview {
            LockPlayerCard()
                .environment(\.uiScale, settings.lockScale)
                .environment(\.widgetTheme, WidgetTheme.resolve(settings: settings, store: WidgetStore.shared, screenKey: screenKey))
                .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                .padding(12)
        }
    }
}

// MARK: - Card

/// Media player for whatever is playing system-wide. Compact: small art, title, progress and
/// controls. Large: big art beside the title, a scrubber and controls. Its buttons work on the
/// lock screen (no menus, which can't open there: the output list is inline).
struct LockPlayerCard: View {
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var media = MediaController.shared
    @ObservedObject private var state = LockPlayerState.shared
    @ObservedObject private var audio = AudioDevices.shared
    @Environment(\.uiScale) private var k
    @Environment(\.widgetTheme) private var theme
    @Environment(\.isWidgetPreview) private var isPreview
    @Environment(\.bakedRendering) private var baked
    @Namespace private var space

    private static let morph = Animation.spring(response: 0.42, dampingFraction: 0.82)

    /// In Settings previews the size follows the option, so changing it shows straight away.
    private var large: Bool { isPreview ? settings.config.lockPlayerOpensLarge : state.large }

    var body: some View {
        if let info = media.info {
            card(info)
        } else if isPreview {
            card(NowPlayingInfo(title: "Nothing playing", artist: "Play something in any app", album: "",
                                isPlaying: false, duration: 0, elapsed: 0, elapsedDate: Date(), rate: 1,
                                bundleIdentifier: nil, appName: nil))
                .opacity(0.75)
        }
    }

    private func card(_ info: NowPlayingInfo) -> some View {
        let cfg = settings.config
        let shape = RoundedRectangle(cornerRadius: (large ? 30 : 26) * k, style: .continuous)
        return VStack(spacing: 12 * k) {
            if large { largeLayout(info) } else { compactLayout(info) }
            if state.showingOutputs, cfg.lockPlayerShowOutput, !isPreview {
                outputList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding((large ? 18 : 16) * k)
        .frame(width: (large ? 470 : 340) * k)
        .background(PlayerGlass(shape: shape))
        .clipShape(shape)
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { state.tilt.cardSize = geo.size }
                .onChange(of: geo.size) { _, size in state.tilt.cardSize = size }
        })
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard cfg.lockPlayerTilt else { return }
            switch phase {
            case .active(let point): state.tilt.track(point)
            case .ended: state.tilt.settle()
            }
        }
        .animation(Self.morph, value: large)
        .animation(Self.morph, value: state.showingOutputs)
    }

    // MARK: Layouts

    private func compactLayout(_ info: NowPlayingInfo) -> some View {
        VStack(spacing: 12 * k) {
            HStack(spacing: 12 * k) {
                artwork(size: 56, radius: 12)
                titles(info, titleSize: 16, artistSize: 13)
                Spacer(minLength: 8 * k)
                if let icon = info.appIcon {
                    Image(nsImage: icon).resizable().frame(width: 22 * k, height: 22 * k).opacity(0.9)
                        .matchedGeometryEffect(id: "icon", in: space)
                }
                sizeToggle
            }
            LockScrubber(info: info, accent: accent)
                .matchedGeometryEffect(id: "scrubber", in: space)
            controls(info, main: 28, side: 20)
                .matchedGeometryEffect(id: "controls", in: space)
        }
    }

    private func largeLayout(_ info: NowPlayingInfo) -> some View {
        HStack(alignment: .center, spacing: 18 * k) {
            artwork(size: 150, radius: 20)
            VStack(alignment: .leading, spacing: 10 * k) {
                HStack(alignment: .top, spacing: 8 * k) {
                    titles(info, titleSize: 19, artistSize: 14)
                    Spacer(minLength: 4 * k)
                    if let icon = info.appIcon {
                        Image(nsImage: icon).resizable().frame(width: 20 * k, height: 20 * k).opacity(0.9)
                            .matchedGeometryEffect(id: "icon", in: space)
                    }
                    sizeToggle
                }
                Spacer(minLength: 0)
                LockScrubber(info: info, accent: accent)
                    .matchedGeometryEffect(id: "scrubber", in: space)
                controls(info, main: 32, side: 22)
                    .matchedGeometryEffect(id: "controls", in: space)
            }
            .frame(height: 150 * k)
        }
    }

    private var accent: Color { theme.lightGlyphs ? media.artworkColor : theme.glyph }

    private func artwork(size: CGFloat, radius: CGFloat) -> some View {
        TiltingArtwork(tilt: state.tilt, enabled: settings.config.lockPlayerTilt && !baked) {
            FlippingArtwork(size: size * k, radius: radius * k)
        }
        .matchedGeometryEffect(id: "art", in: space)
        .contentShape(Rectangle())
        .onTapGesture { toggleSize() }
        .help(large ? "Smaller player" : "Larger player")
    }

    private func titles(_ info: NowPlayingInfo, titleSize: CGFloat, artistSize: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 2 * k) {
            Text(info.displayTitle).font(rounded(titleSize * k, .semibold)).foregroundStyle(theme.glyph)
            Text(info.artist).font(rounded(artistSize * k, .medium)).foregroundStyle(theme.secondary)
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .matchedGeometryEffect(id: "titles", in: space)
    }

    private var sizeToggle: some View {
        Button(action: toggleSize) {
            Image(systemName: large ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 11 * k, weight: .semibold))
                .foregroundStyle(theme.secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24 * k, height: 24 * k)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .matchedGeometryEffect(id: "toggle", in: space)
        .help(large ? "Smaller player" : "Larger player")
    }

    private func toggleSize() {
        if isPreview {
            settings.config.lockPlayerOpensLarge.toggle()
        } else {
            withAnimation(Self.morph) { state.large.toggle() }
        }
    }

    // MARK: Controls

    private func controls(_ info: NowPlayingInfo, main: CGFloat, side: CGFloat) -> some View {
        let cfg = settings.config
        let skip = cfg.lockPlayerSkip
        return HStack(spacing: 0) {
            if cfg.lockPlayerShowLike { likeButton(info) } else if cfg.lockPlayerShowOutput { spacer }
            Spacer(minLength: 0)
            LockControl(symbol: skip.backSymbol, size: side, tint: theme.glyph, bounceOnTap: skip == .seek) {
                skipBy(-1, info)
            }
            Spacer(minLength: 0)
            LockControl(symbol: info.isPlaying ? "pause.fill" : "play.fill", size: main, tint: theme.glyph, bounceOnTap: false) {
                media.playPause()
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: info.isPlaying)
            Spacer(minLength: 0)
            LockControl(symbol: skip.forwardSymbol, size: side, tint: theme.glyph, bounceOnTap: skip == .seek) {
                skipBy(1, info)
            }
            Spacer(minLength: 0)
            if cfg.lockPlayerShowOutput { outputButton } else if cfg.lockPlayerShowLike { spacer }
        }
    }

    private var spacer: some View { Color.clear.frame(width: 40 * k, height: 36 * k) }

    private func skipBy(_ direction: Double, _ info: NowPlayingInfo) {
        switch settings.config.lockPlayerSkip {
        case .track:
            if direction > 0 { media.next() } else { media.previous() }
        case .seek:
            let position = info.currentPosition()
            if let target = PlayerSeek.target(position: position, duration: info.duration, delta: 10 * direction) {
                media.seek(to: target)
            }
        }
    }

    @ViewBuilder private func likeButton(_ info: NowPlayingInfo) -> some View {
        let look = LikeLook(info: info)
        if info.canLike || isPreview {
            LockControl(symbol: look.service.symbol(liked: look.liked), size: 17,
                        tint: look.liked ? look.tint : theme.secondary, bounceOnTap: false, bounceValue: look.liked) {
                media.like()
            }
            .help(look.service.label(liked: look.liked))
        } else {
            spacer
        }
    }

    private var outputButton: some View {
        LockControl(symbol: audio.current?.symbol ?? "hifispeaker.fill", size: 17,
                    tint: state.showingOutputs ? theme.glyph : theme.secondary, bounceOnTap: false) {
            guard !isPreview else { return }
            withAnimation(Self.morph) { state.showingOutputs.toggle() }
        }
        .help("Audio output")
    }

    private var outputList: some View {
        VStack(spacing: 2 * k) {
            ForEach(audio.outputs) { device in
                Button {
                    audio.select(device)
                    withAnimation(Self.morph) { state.showingOutputs = false }
                } label: {
                    HStack(spacing: 10 * k) {
                        Image(systemName: device.symbol)
                            .font(.system(size: 13 * k, weight: .semibold))
                            .frame(width: 22 * k)
                        Text(device.name).font(rounded(13 * k, .medium)).lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 8 * k)
                        if device.id == audio.currentID {
                            Image(systemName: "checkmark").font(.system(size: 12 * k, weight: .bold))
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .foregroundStyle(device.id == audio.currentID ? theme.glyph : theme.secondary)
                    .padding(.horizontal, 10 * k)
                    .padding(.vertical, 7 * k)
                    .background(RoundedRectangle(cornerRadius: 10 * k, style: .continuous)
                        .fill(theme.glyph.opacity(device.id == audio.currentID ? 0.12 : 0)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// The like / favourite control, matching the island: each service's own symbol and colour.
@MainActor
struct LikeLook {
    let service: LikeService
    let liked: Bool
    let tint: Color

    init(info: NowPlayingInfo) {
        let youtube = YTMusicBridge.browser(for: info.bundleIdentifier) != nil
        service = LikeService.from(bundleID: info.bundleIdentifier, isYouTubeMusic: youtube)
        switch service {
        case .appleMusic: liked = MediaController.shared.musicFavorited
        case .spotify: liked = SpotifyClient.shared.isLiked
        case .youtubeMusic: liked = YTMusicBridge.shared.active && YTMusicBridge.shared.liked
        case .other: liked = false
        }
        switch service {
        case .appleMusic: tint = Color(red: 0.98, green: 0.24, blue: 0.33)
        case .spotify: tint = Color(red: 0.11, green: 0.73, blue: 0.33)
        case .youtubeMusic: tint = .white
        case .other: tint = .red
        }
    }
}

// MARK: - Pieces

/// A player button: squishes on press, morphs between symbols, bounces when tapped or when
/// `bounceValue` changes (liked / unliked).
private struct LockControl: View {
    let symbol: String
    let size: CGFloat
    let tint: Color
    var bounceOnTap = true
    var bounceValue = false
    let action: () -> Void
    @Environment(\.uiScale) private var k
    @StateObject private var taps = LockTapCounter()

    var body: some View {
        Button {
            taps.count += 1
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size * k, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: bounceOnTap ? taps.count : 0)
                .symbolEffect(.bounce, value: bounceValue)
                .frame(width: 40 * k, height: 36 * k)
                .contentShape(Rectangle())
        }
        .buttonStyle(LockSquishStyle())
    }
}

private final class LockTapCounter: ObservableObject {
    @Published var count = 0
}

private struct LockSquishStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.86 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Album art that leans a few degrees toward the pointer and springs back when it leaves.
private struct TiltingArtwork<Content: View>: View {
    @ObservedObject var tilt: ArtworkTilt
    let enabled: Bool
    @ViewBuilder var content: Content
    private let maxAngle = 7.0

    var body: some View {
        let o = enabled ? tilt.offset : .zero
        content
            .rotation3DEffect(.degrees(-Double(o.height) * maxAngle), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
            .rotation3DEffect(.degrees(Double(o.width) * maxAngle), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
            .scaleEffect(o == .zero ? 1 : 1.02)
    }
}

/// Progress bar that can be clicked or dragged to seek, with elapsed / remaining time.
private struct LockScrubber: View {
    let info: NowPlayingInfo
    let accent: Color
    @ObservedObject private var media = MediaController.shared
    @StateObject private var scrub = ScrubState()
    @Environment(\.uiScale) private var k
    @Environment(\.widgetTheme) private var theme

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let position = scrub.position ?? info.currentPosition(at: ctx.date)
            let fraction = info.duration > 0 ? min(1, max(0, position / info.duration)) : 0
            VStack(spacing: 4 * k) {
                GeometryReader { geo in
                    Capsule().fill(theme.glyph.opacity(0.2))
                        .overlay(alignment: .leading) {
                            Capsule().fill(accent).frame(width: geo.size.width * CGFloat(fraction))
                        }
                        .frame(height: (scrub.position == nil ? 5 : 8) * k)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                guard let p = PlayerSeek.position(x: value.location.x, width: geo.size.width, duration: info.duration) else { return }
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { scrub.position = p }
                            }
                            .onEnded { value in
                                if let p = PlayerSeek.position(x: value.location.x, width: geo.size.width, duration: info.duration) {
                                    media.seek(to: p)
                                }
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { scrub.position = nil }
                            })
                }
                .frame(height: 12 * k)
                HStack {
                    Text(clock(position))
                    Spacer()
                    Text(info.duration > 0 ? "-" + clock(max(0, info.duration - position)) : "Live")
                }
                .font(rounded(10 * k, .medium))
                .monospacedDigit()
                .foregroundStyle(theme.secondary)
            }
        }
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private final class ScrubState: ObservableObject {
    @Published var position: Double?
}

/// Liquid Glass on macOS 26 (window-server glass over the real lock-screen wallpaper), a dark
/// material before that, a flat fill when rendered into an image. No outline.
private struct PlayerGlass<S: Shape>: View {
    let shape: S
    @Environment(\.bakedRendering) private var baked
    @Environment(\.widgetTheme) private var theme

    var body: some View {
        if baked {
            shape.fill(theme.glyph.opacity(0.10))
        } else if #available(macOS 26.0, *) {
            GeometryReader { geo in
                NativeGlass(cornerRadius: cornerRadius(geo.size), style: .regular, tint: nil)
            }
            .clipShape(shape)
        } else {
            shape.fill(.ultraThinMaterial)
                .environment(\.colorScheme, theme.lightGlyphs ? .dark : .light)
        }
    }

    private func cornerRadius(_ size: CGSize) -> CGFloat {
        if let rounded = shape as? RoundedRectangle { return rounded.cornerSize.width }
        return min(size.width, size.height) / 2
    }
}
