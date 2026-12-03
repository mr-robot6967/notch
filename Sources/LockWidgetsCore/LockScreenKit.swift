import CoreGraphics
import Foundation

// MARK: - Info strip

/// Items the lock-screen info strip can show, in the user's order.
public enum InfoStripItem: String, Codable, CaseIterable, Identifiable, Sendable {
    case weather, macBattery, accessoryBattery, airQuality, sunriseSunset, nextEvent

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .weather: return "Weather"
        case .macBattery: return "Mac Battery"
        case .accessoryBattery: return "Accessory Battery"
        case .airQuality: return "Air Quality"
        case .sunriseSunset: return "Sunrise & Sunset"
        case .nextEvent: return "Next Event"
        }
    }

    public var symbol: String {
        switch self {
        case .weather: return "cloud.sun.fill"
        case .macBattery: return "battery.75percent"
        case .accessoryBattery: return "airpods"
        case .airQuality: return "aqi.medium"
        case .sunriseSunset: return "sunrise.fill"
        case .nextEvent: return "calendar"
        }
    }
}

/// "Gauges" = a row of small round gauges; "Text" = one compact line.
public enum InfoStripStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case gauges, text
    public var id: String { rawValue }
    public var title: String { self == .gauges ? "Gauges" : "Text" }
}

public struct InfoStripEntry: Codable, Identifiable, Hashable, Sendable {
    public var item: InfoStripItem
    public var enabled: Bool
    public var id: String { item.rawValue }

    public init(item: InfoStripItem, enabled: Bool) {
        self.item = item
        self.enabled = enabled
    }

    /// Weather and the Mac's battery on; the rest available but off.
    public static let defaults: [InfoStripEntry] = [
        InfoStripEntry(item: .weather, enabled: true),
        InfoStripEntry(item: .macBattery, enabled: true),
        InfoStripEntry(item: .accessoryBattery, enabled: false),
        InfoStripEntry(item: .airQuality, enabled: false),
        InfoStripEntry(item: .sunriseSunset, enabled: false),
        InfoStripEntry(item: .nextEvent, enabled: false),
    ]

    /// Keeps the saved order, drops duplicates and appends any item the saved list doesn't know.
    public static func normalized(_ entries: [InfoStripEntry]) -> [InfoStripEntry] {
        var seen = Set<InfoStripItem>()
        var result: [InfoStripEntry] = []
        for entry in entries where !seen.contains(entry.item) {
            seen.insert(entry.item)
            result.append(entry)
        }
        for entry in defaults where !seen.contains(entry.item) {
            result.append(entry)
        }
        return result
    }

    /// Moves one entry up (-1) or down (+1); out-of-range moves are ignored.
    public static func move(_ entries: [InfoStripEntry], item: InfoStripItem, by offset: Int) -> [InfoStripEntry] {
        guard let from = entries.firstIndex(where: { $0.item == item }) else { return entries }
        let to = from + offset
        guard entries.indices.contains(to) else { return entries }
        var result = entries
        result.swapAt(from, to)
        return result
    }
}

public enum InfoStripLogic {
    /// The accessory worth showing on its own: earbuds/headphones first (what people check before
    /// leaving), otherwise the device with the lowest charge.
    public static func primaryAccessory(_ devices: [DeviceBattery]) -> DeviceBattery? {
        let audio: Set<DeviceKind> = [.earbuds, .earbudLeft, .earbudRight, .headphones]
        let listening = devices.filter { audio.contains($0.kind) }
        let pool = listening.isEmpty ? devices.filter { $0.kind != .earbudCase } : listening
        return (pool.isEmpty ? devices : pool).min { $0.level < $1.level }
    }

    /// Air quality gauge fill (US AQI, 300 and above is full).
    public static func aqiFraction(_ aqi: Int) -> Double {
        min(1, max(0, Double(aqi) / 300))
    }

    /// Event ring: full while it's happening, otherwise fills over the hour before it starts.
    public static func eventFraction(start: Date, end: Date, now: Date) -> Double {
        if start <= now && end > now { return 1 }
        let minutes = start.timeIntervalSince(now) / 60
        return max(0.02, min(1, 1 - minutes / 60))
    }

    /// Joins the visible parts of the text strip on one line.
    public static func joined(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }
}

/// The next sunrise or sunset and how far through the day (or night) we are.
public struct SunEvent: Equatable, Sendable {
    public var isSunrise: Bool
    public var date: Date
    /// 0...1: daylight elapsed before a sunset, night elapsed before a sunrise.
    public var progress: Double

    public var symbol: String { isSunrise ? "sunrise.fill" : "sunset.fill" }

    /// `days` holds (sunrise, sunset) pairs in date order, starting today.
    public static func next(days: [(sunrise: Date, sunset: Date)], now: Date) -> SunEvent? {
        for (index, day) in days.enumerated() {
            if now < day.sunrise {
                let previousSunset = index > 0 ? days[index - 1].sunset : day.sunrise.addingTimeInterval(-12 * 3600)
                return SunEvent(isSunrise: true, date: day.sunrise, progress: fraction(now, previousSunset, day.sunrise))
            }
            if now < day.sunset {
                return SunEvent(isSunrise: false, date: day.sunset, progress: fraction(now, day.sunrise, day.sunset))
            }
        }
        return nil
    }

    private static func fraction(_ now: Date, _ start: Date, _ end: Date) -> Double {
        let total = end.timeIntervalSince(start)
        guard total > 0 else { return 0 }
        return min(1, max(0, now.timeIntervalSince(start) / total))
    }
}

// MARK: - Lock-screen player

/// What the two buttons beside play/pause do.
public enum PlayerSkipMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case track, seek
    public var id: String { rawValue }
    public var title: String { self == .track ? "Previous / Next" : "Back 10 s / Forward 10 s" }
    public var backSymbol: String { self == .track ? "backward.fill" : "gobackward.10" }
    public var forwardSymbol: String { self == .track ? "forward.fill" : "goforward.10" }
}

public enum PlayerSeek {
    /// Position after jumping by `delta` seconds, kept inside the track (live streams: nil).
    public static func target(position: Double, duration: Double, delta: Double) -> Double? {
        guard duration > 0 else { return nil }
        return min(max(0, position + delta), max(0, duration - 0.5))
    }

    /// Seek position for a click or drag at `x` across a bar `width` wide.
    public static func position(x: Double, width: Double, duration: Double) -> Double? {
        guard duration > 0, width > 0 else { return nil }
        return duration * min(1, max(0, x / width))
    }
}

/// The like / favourite control looks like each service's own.
public enum LikeService: Equatable, Sendable {
    case appleMusic, spotify, youtubeMusic, other

    public static func from(bundleID: String?, isYouTubeMusic: Bool) -> LikeService {
        if isYouTubeMusic { return .youtubeMusic }
        switch bundleID {
        case "com.apple.Music": return .appleMusic
        case "com.spotify.client": return .spotify
        default: return .other
        }
    }

    public func symbol(liked: Bool) -> String {
        switch self {
        case .appleMusic: return liked ? "star.fill" : "star"
        case .spotify: return liked ? "checkmark.circle.fill" : "plus.circle"
        case .youtubeMusic: return liked ? "hand.thumbsup.fill" : "hand.thumbsup"
        case .other: return liked ? "heart.fill" : "heart"
        }
    }

    public func label(liked: Bool) -> String {
        switch self {
        case .appleMusic: return liked ? "Unfavourite" : "Favourite"
        case .spotify: return liked ? "Remove from Liked Songs" : "Add to Liked Songs"
        case .youtubeMusic: return liked ? "Remove like" : "Like"
        case .other: return "Like"
        }
    }
}

// MARK: - Layout

public enum LockReflow {
    /// Moves `player` so it doesn't overlap `widgets`: below them if there's room, otherwise above,
    /// otherwise wherever overlaps least. Rects use bottom-left origin (AppKit screen coordinates).
    public static func resolve(player: CGRect, widgets: CGRect, screen: CGRect, gap: CGFloat = 8) -> CGRect {
        guard !widgets.isEmpty, !player.isEmpty, player.intersects(widgets.insetBy(dx: -gap / 2, dy: -gap / 2)) else {
            return clamp(player, to: screen)
        }
        var below = player
        below.origin.y = widgets.minY - gap - player.height
        if below.minY >= screen.minY { return clamp(below, to: screen) }
        var above = player
        above.origin.y = widgets.maxY + gap
        if above.maxY <= screen.maxY { return clamp(above, to: screen) }
        // No vertical room: beside the widgets, on the wider side.
        var side = player
        let roomLeft = widgets.minX - screen.minX, roomRight = screen.maxX - widgets.maxX
        side.origin.x = roomRight >= roomLeft ? widgets.maxX + gap : widgets.minX - gap - player.width
        return clamp(side, to: screen)
    }

    public static func clamp(_ rect: CGRect, to screen: CGRect) -> CGRect {
        var r = rect
        r.origin.x = min(max(screen.minX, r.origin.x), max(screen.minX, screen.maxX - r.width))
        r.origin.y = min(max(screen.minY, r.origin.y), max(screen.minY, screen.maxY - r.height))
        return r
    }
}

/// The lock screen lives on the display with the menu bar (CGMainDisplayID), else the built-in
/// display, else the first one. Never the "main" screen that follows keyboard focus.
public enum LockDisplayPicker {
    public static func pick(displays: [UInt32], main: UInt32, isBuiltIn: (UInt32) -> Bool) -> UInt32? {
        if displays.contains(main) { return main }
        if let builtIn = displays.first(where: isBuiltIn) { return builtIn }
        return displays.first
    }
}

// MARK: - Lock state polling

public enum LockSession {
    /// Locked if the session says so, or if this user's session isn't on the console (another user
    /// switched in). Missing keys mean unlocked.
    public static func isLocked(screenIsLocked: Bool?, onConsole: Bool?) -> Bool {
        screenIsLocked == true || onConsole == false
    }
}

/// Backstop for a late or missing unlock notification while locked. The session flag can read
/// "unlocked" for a moment right after locking or waking, so: ignore readings during a short grace
/// period after locking, then unlock only after `needed` unlocked readings in a row.
public struct UnlockPollGate: Sendable {
    public var grace: TimeInterval
    public var needed: Int
    private var lockedAt: Date?
    private var streak = 0

    public init(grace: TimeInterval = 1.0, needed: Int = 2) {
        self.grace = grace
        self.needed = needed
    }

    public mutating func didLock(at date: Date) {
        lockedAt = date
        streak = 0
    }

    /// Feed one session reading; returns true when the overlay should run its unlock path.
    public mutating func observe(sessionLocked: Bool, at date: Date) -> Bool {
        guard let lockedAt else { return false }
        if sessionLocked || date.timeIntervalSince(lockedAt) < grace {
            streak = 0
            return false
        }
        streak += 1
        if streak >= needed {
            self.lockedAt = nil
            streak = 0
            return true
        }
        return false
    }
}

// MARK: - Island glyphs

public enum HUDGlyph {
    /// Volume or brightness symbol; its variable value (0...1) fills waves / rays to the level.
    public static func symbol(brightness: Bool, muted: Bool) -> String {
        if brightness { return "sun.max.fill" }
        return muted ? "speaker.slash.fill" : "speaker.wave.3.fill"
    }

    /// Variable-value input; keeps a sliver visible above zero so the glyph never looks empty.
    public static func variableValue(level: Double, muted: Bool) -> Double {
        if muted { return 0 }
        let l = min(1, max(0, level))
        return l == 0 ? 0 : max(0.05, l)
    }
}
