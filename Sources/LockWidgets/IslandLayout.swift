import AppKit
import SwiftUI

// MARK: - Motion

/// The island's springs. The shell (size, both corner radii, padding) is always changed in ONE
/// transaction, so a single spring moves the whole silhouette; content choreographs around it.
/// Big moves settle with little or no overshoot (closing is critically damped); only small deltas
/// (the hover swell) get a little bounce. Reduce Motion turns every shell move into a short ease-out.
enum IslandMotion {
    /// Global multiplier for the shell springs (1 = as designed; 2 = twice as fast).
    static let speed: Double = 1.0

    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private static func shell(_ animation: Animation) -> Animation {
        reduceMotion ? .easeOut(duration: 0.15) : animation.speed(speed)
    }

    /// Opening: response 0.30 s, damping 0.86 (fast, a hint of settle; ~95 % there in about 0.25 s).
    static var open: Animation { shell(.spring(response: 0.30, dampingFraction: 0.86)) }
    /// Closing: response 0.28 s, damping 1.0 (critically damped, so the retreat never overshoots).
    static var close: Animation { shell(.spring(response: 0.28, dampingFraction: 1.0)) }
    /// Compact activity changes (wings appear / resize / swap): almost no overshoot.
    static var activity: Animation { shell(.spring(response: 0.28, dampingFraction: 0.86)) }
    /// The hover swell (a few points): lively, felt rather than seen.
    static var hover: Animation { shell(.spring(response: 0.26, dampingFraction: 0.72)) }
    /// Changing pages inside the open island.
    static var page: Animation { shell(.spring(response: 0.3, dampingFraction: 0.88)) }
    /// Now Playing / Now Watching retracting into the bare notch: slow, soft, no overshoot.
    static var retract: Animation { shell(.spring(response: 0.6, dampingFraction: 1.0)) }

    /// Open content fades in just after the shell starts growing (no blur: blurring the whole
    /// expanded view every frame made the opening stutter).
    static let contentDelay: Double = 0.04
    static var contentIn: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .easeOut(duration: 0.18).delay(contentDelay)
    }
    /// ...and is gone before the shell has finished collapsing, so no sharp text gets clipped.
    static var contentOut: Animation { .easeIn(duration: reduceMotion ? 0.08 : 0.1) }

    /// A new compact activity arrives (after the old one, or a collapsing panel, has cleared).
    static func compactIn(afterCollapse: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.15)
            : .spring(response: 0.34, dampingFraction: 0.88).delay(afterCollapse ? 0.2 : 0.1)
    }
    static var compactOut: Animation { .smooth(duration: 0.18) }
}

// MARK: - Shape

/// Corner radii of the island's notch shape for a state (before scaling to this Mac's notch).
/// The top "ears" keep the hardware notch's concave curve when closed and widen as it opens.
enum IslandCorners {
    struct Radii: Equatable { var bottom: CGFloat; var flare: CGFloat }

    static let closed = Radii(bottom: 12, flare: 6)
    /// Tall transient cards (song peek, notification banner).
    static let peek = Radii(bottom: 28, flare: 12)
    static let expanded = Radii(bottom: 35, flare: 19)

    static func radii(expanded isExpanded: Bool, peek isPeek: Bool, scale: CGFloat) -> Radii {
        let r = isExpanded ? expanded : (isPeek ? peek : closed)
        return Radii(bottom: r.bottom * scale, flare: r.flare * scale)
    }
}

// MARK: - Wings

/// Width rules for compact activities: [left wing] [notch] [right wing].
/// Each side = its padding + its content + a clearance gap to the notch, and BOTH wings take the
/// wider of the two so the notch (camera) stays centred. Content widths are reserved from the
/// fixed point sizes the views draw with (widest digits for numbers), so nothing jitters or clips.
@MainActor
enum Wing {
    /// Outer padding of the left and right content (matches CompactActivity). Equal on both ends,
    /// like the Dynamic Island.
    static let leadingInset: CGFloat = 10
    static let trailingInset: CGFloat = 10
    /// Clearance between a wing's content and the notch.
    static let gap: CGFloat = 8
    /// The square box a glyph or the artwork thumbnail sits in.
    static let glyph: CGFloat = 20
    /// Battery-shaped symbols are wider than a square.
    static let batteryGlyph: CGFloat = 26
    /// Longest device / accessory name shown before it ends in "…".
    static let nameCap: CGFloat = 84
    /// Longest event title in the compact event activity.
    static let titleCap: CGFloat = 70
    /// Hover swell of the closed island (points, before scaling).
    static let hoverGrowth = CGSize(width: 6, height: 2)

    /// One side's width for the given left and right content widths.
    static func side(left: CGFloat, right: CGFloat) -> CGFloat {
        max(leadingInset + left, trailingInset + right) + gap
    }

    /// Point size of compact-activity text (SF Pro, semibold).
    nonisolated static let fontSize: CGFloat = 13

    /// Width of `text` as drawn in the island (SF Pro, optionally rounded / monospaced digits).
    static func text(_ text: String, size: CGFloat = Wing.fontSize, weight: NSFont.Weight = .semibold,
                     rounded: Bool = false, digits: Bool = false) -> CGFloat {
        let key = "\(size)|\(weight.rawValue)|\(rounded)|\(digits)|\(text)"
        if let cached = cache[key] { return cached }
        var font = digits ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            : NSFont.systemFont(ofSize: size, weight: weight)
        if rounded, let descriptor = font.fontDescriptor.withDesign(.rounded),
           let roundedFont = NSFont(descriptor: descriptor, size: size) {
            font = roundedFont
        }
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width) + 1
        if cache.count > 256 { cache.removeAll() }
        cache[key] = width
        return width
    }
    private static var cache: [String: CGFloat] = [:]

    /// The widest string a countdown can show in its current format, so the digits never shift.
    static func countdownTemplate(for seconds: TimeInterval) -> String {
        seconds >= 3600 ? "00:00:00" : (seconds >= 600 ? "00:00" : "0:00")
    }
}
