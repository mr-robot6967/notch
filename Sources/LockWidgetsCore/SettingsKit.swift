import Foundation

// Pure logic behind the Settings window: the search index and its ranking, settings backup
// (export / import), per-page reset and the onboarding presets. Kept free of AppKit and of the
// app's Config type so it can be unit-tested; the app maps Config to and from plain JSON.

// MARK: - Tabs

/// One tab of the Settings window. `id` is the app's SettingsPage raw value.
public struct SettingsTabInfo: Sendable, Equatable {
    public let id: String
    public let title: String
    /// The sidebar row the tab lives under.
    public let section: String

    public init(id: String, title: String, section: String) {
        self.id = id
        self.title = title
        self.section = section
    }

    /// "Island › Now Playing", or just "General" for a section with one tab of the same name.
    public var breadcrumb: String { title == section ? section : "\(section) › \(title)" }
}

// MARK: - Search entries

/// One searchable setting. `anchor` is the scroll/highlight id of its row in the page (nil for
/// pages drawn elsewhere, which only switch tab). `parent` is the row to show instead while this
/// row is hidden by another setting. `configKey` names what a per-page reset puts back:
/// a Config key, or "activity:<key>", "duration:<group>" or "page:<island page>".
public struct SettingsSearchEntry: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let keywords: [String]
    public let tab: String
    public let anchor: String?
    public let parent: String?
    public let configKey: String?

    public init(id: String, title: String, keywords: [String] = [], tab: String,
                anchor: String? = nil, parent: String? = nil, configKey: String? = nil) {
        self.id = id
        self.title = title
        self.keywords = keywords
        self.tab = tab
        self.anchor = anchor
        self.parent = parent
        self.configKey = configKey
    }

    public var tabInfo: SettingsTabInfo? { SettingsSearchIndex.tab(id: tab) }
    public var breadcrumb: String { tabInfo?.breadcrumb ?? tab }
}

public enum SettingsSearchIndex {
    /// Sidebar sections and their tabs, in order.
    public static let tabs: [SettingsTabInfo] = [
        .init(id: "general", title: "General", section: "General"),
        .init(id: "notch", title: "Behaviour", section: "Island"),
        .init(id: "nowPlaying", title: "Now Playing", section: "Island"),
        .init(id: "battery", title: "Battery", section: "Activities"),
        .init(id: "connectivity", title: "Devices", section: "Activities"),
        .init(id: "focus", title: "Focus", section: "Activities"),
        .init(id: "sound", title: "Sound", section: "Activities"),
        .init(id: "display", title: "Display", section: "Activities"),
        .init(id: "calendar", title: "Calendar", section: "Activities"),
        .init(id: "timing", title: "Timing", section: "Activities"),
        .init(id: "integrations", title: "Notifications & Apps", section: "Notifications & Apps"),
        .init(id: "link", title: "Notch Link", section: "Notifications & Apps"),
        .init(id: "lockScreen", title: "Lock Screen", section: "Lock Screen"),
        .init(id: "placement", title: "Layout", section: "Lock Screen"),
        .init(id: "widgets", title: "Widgets", section: "Widgets"),
        .init(id: "appearance", title: "Theme", section: "Widgets"),
        .init(id: "weather", title: "Weather", section: "Widgets"),
        .init(id: "batteries", title: "Batteries", section: "Widgets"),
    ]

    public static func tab(id: String) -> SettingsTabInfo? { tabs.first { $0.id == id } }

    public static func tabs(inSection section: String) -> [SettingsTabInfo] { tabs.filter { $0.section == section } }

    public static func entry(id: String) -> SettingsSearchEntry? { entries.first { $0.id == id } }

    /// Config fields a "Reset page" puts back for one tab.
    public static func resetKeys(forTab tab: String) -> [String] {
        var seen = Set<String>()
        return entries.compactMap { $0.tab == tab ? $0.configKey : nil }.filter { seen.insert($0).inserted }
    }

    // MARK: Ranking

    /// Entries matching every word of `query`, best first: title starts with the query, then a
    /// word of the title starts with it, then the title contains it, then keywords, then the
    /// breadcrumb. Case- and accent-insensitive. An empty query matches nothing.
    public static func search(_ query: String, in entries: [SettingsSearchEntry] = entries,
                              limit: Int = 40) -> [SettingsSearchEntry] {
        let q = normalize(query)
        let tokens = q.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return [] }
        var scored: [(entry: SettingsSearchEntry, score: Int, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            let title = normalize(entry.title)
            let keywords = entry.keywords.map(normalize)
            let crumb = normalize(entry.breadcrumb)
            var total = 0
            var matchedAll = true
            for token in tokens {
                let s = score(token, title: title, keywords: keywords, crumb: crumb)
                if s == 0 { matchedAll = false; break }
                total += s
            }
            guard matchedAll else { continue }
            if title == q { total += 60 } else if title.hasPrefix(q) { total += 30 }
            scored.append((entry, total, index))
        }
        scored.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.entry.title.count != $1.entry.title.count { return $0.entry.title.count < $1.entry.title.count }
            return $0.index < $1.index
        }
        return scored.prefix(limit).map(\.entry)
    }

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func words(_ s: String) -> [Substring] {
        s.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
    }

    private static func score(_ token: String, title: String, keywords: [String], crumb: String) -> Int {
        if title.hasPrefix(token) { return 100 }
        if words(title).contains(where: { $0.hasPrefix(token) }) { return 80 }
        if title.contains(token) { return 60 }
        if keywords.contains(where: { $0.hasPrefix(token) }) { return 55 }
        if keywords.contains(where: { k in words(k).contains { $0.hasPrefix(token) } }) { return 45 }
        if keywords.contains(where: { $0.contains(token) }) { return 30 }
        if words(crumb).contains(where: { $0.hasPrefix(token) }) { return 20 }
        if crumb.contains(token) { return 10 }
        return 0
    }
}

// MARK: - Backup (export / import)

public enum SettingsBackupError: Error, Equatable, Sendable {
    case unreadable
    case notABackup
    case newerVersion(Int)
}

/// The settings file: {"format", "version", "appVersion", "exportedAt", "settings": {…}},
/// pretty-printed with sorted keys. Only portable preferences go in; secrets, identity, pairings,
/// machine paths and one-time flags never leave the Mac and are never read back.
public enum SettingsBackup {
    public static let format = "notch.settings"
    public static let version = 1

    /// Never exported or imported.
    public static let excludedKeys: Set<String> = [
        // Notch Link identity and pairings (keys themselves live in the Keychain).
        "linkDeviceID", "linkPeers", "linkName",
        // Paths and per-Mac state.
        "originalWallpapers", "wallpaperMode", "shelfItems", "customLockSoundPath", "customUnlockSoundPath",
        "hiddenDevices",
        // Launch bookkeeping.
        "onboardingDone", "hasLaunchedBefore", "launchAtLoginConfigured", "userDisabledLaunchAtLogin",
    ]

    /// Secret-looking names are dropped by pattern too, so a future field can't leak by accident.
    static let sensitiveFragments = ["token", "secret", "password", "cookie", "credential", "oauth",
                                     "privatekey", "deviceid", "verifier", "session"]

    /// Allowed despite the patterns: the Spotify Client ID identifies the user's own Spotify app,
    /// not the user (the sign-in token itself is in a private file, never in settings).
    static let allowedKeys: Set<String> = ["spotifyClientID"]

    public static func isPortable(_ key: String) -> Bool {
        if allowedKeys.contains(key) { return true }
        if excludedKeys.contains(key) { return false }
        let lower = key.lowercased()
        if lower.hasSuffix("migrated") || lower.hasSuffix("migrationdone") || lower == "idlerestored" { return false }
        return !sensitiveFragments.contains { lower.contains($0) }
    }

    /// The export file for a config encoded as a JSON object.
    public static func makeExport(config: [String: Any], appVersion: String, date: Date = Date()) throws -> Data {
        let settings = config.filter { isPortable($0.key) }
        let iso = ISO8601DateFormatter()
        let file: [String: Any] = [
            "format": format,
            "version": version,
            "appVersion": appVersion,
            "exportedAt": iso.string(from: date),
            "settings": settings,
        ]
        return try JSONSerialization.data(withJSONObject: file, options: [.prettyPrinted, .sortedKeys])
    }

    /// Validates a file and returns its portable settings.
    public static func parse(_ data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { throw SettingsBackupError.unreadable }
        guard let file = object as? [String: Any],
              file["format"] as? String == format,
              let settings = file["settings"] as? [String: Any]
        else { throw SettingsBackupError.notABackup }
        guard let v = file["version"] as? Int, v >= 1 else { throw SettingsBackupError.notABackup }
        guard v <= version else { throw SettingsBackupError.newerVersion(v) }
        return settings.filter { isPortable($0.key) && !($0.value is NSNull) }
    }

    /// `current` with every known, portable key from `imported` written over it. The Spotify
    /// Client ID is only filled in when none is set, so a working sign-in here is never orphaned.
    public static func merge(imported: [String: Any], into current: [String: Any], knownKeys: Set<String>) -> [String: Any] {
        var merged = current
        for (key, value) in imported where knownKeys.contains(key) && isPortable(key) && !(value is NSNull) {
            if key == "spotifyClientID", let existing = current[key] as? String, !existing.isEmpty { continue }
            merged[key] = value
        }
        return merged
    }

    /// Keys whose values differ between two JSON objects, sorted.
    public static func changedKeys(old: [String: Any], new: [String: Any]) -> [String] {
        Set(old.keys).union(new.keys).filter { key in
            switch (old[key], new[key]) {
            case (nil, nil): return false
            case let (a?, b?): return !jsonEqual(a, b)
            default: return true
            }
        }.sorted()
    }

    static func jsonEqual(_ a: Any, _ b: Any) -> Bool {
        guard let da = try? JSONSerialization.data(withJSONObject: [a], options: .sortedKeys),
              let db = try? JSONSerialization.data(withJSONObject: [b], options: .sortedKeys) else { return false }
        return da == db
    }

    /// "notchExpandMode" → "Notch expand mode".
    public static func humanize(_ key: String) -> String {
        var out = ""
        for (i, ch) in key.enumerated() {
            if ch.isUppercase, i > 0 {
                out.append(" ")
                out.append(contentsOf: ch.lowercased())
            } else {
                out.append(i == 0 ? Character(ch.uppercased()) : ch)
            }
        }
        return out
    }
}

// MARK: - Per-page reset

public enum SettingsReset {
    /// Never touched by a page reset (sign-ins, pairings, files on disk, wallpaper state).
    public static let protectedKeys: Set<String> = SettingsBackup.excludedKeys.union(["spotifyClientID"])

    /// Puts the given keys back to their defaults. Plain keys copy the default value (or remove the
    /// key when the default is nil); "activity:x", "duration:g" and "page:p" reset one member of
    /// the activity on/off list, the per-activity durations and the island page list.
    public static func apply(keys: [String], current: [String: Any], defaults: [String: Any]) -> [String: Any] {
        var out = current
        for key in keys {
            if let name = key.dropPrefix("activity:") {
                var disabled = out["disabledActivities"] as? [String] ?? []
                let defaultOff = (defaults["disabledActivities"] as? [String] ?? []).contains(name)
                disabled.removeAll { $0 == name }
                if defaultOff { disabled.append(name) }
                out["disabledActivities"] = disabled
            } else if let group = key.dropPrefix("duration:") {
                var durations = out["activityDurations"] as? [String: Any] ?? [:]
                if let d = (defaults["activityDurations"] as? [String: Any])?[group] { durations[group] = d } else { durations[group] = nil }
                out["activityDurations"] = durations
            } else if let page = key.dropPrefix("page:") {
                var pages = out["notchPages"] as? [String] ?? []
                let defaultPages = defaults["notchPages"] as? [String] ?? []
                if defaultPages.contains(page) {
                    if !pages.contains(page) { pages.append(page) }
                } else {
                    pages.removeAll { $0 == page }
                }
                out["notchPages"] = pages
            } else if !protectedKeys.contains(key) {
                out[key] = defaults[key]
            }
        }
        return out
    }
}

private extension String {
    func dropPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}

// MARK: - Presets

/// The feature switches a preset sets. The app maps these to and from its Config.
public struct FeatureToggles: Equatable, Sendable {
    public var island: Bool
    public var nowPlaying: Bool
    public var songPeek: Bool
    public var watching: Bool
    public var liveWaveform: Bool
    public var systemHUD: Bool
    public var notifications: Bool
    public var calendarPeek: Bool
    public var lowPower: Bool
    public var accessoryAlerts: Bool
    public var lockScreen: Bool
    public var lockPlayer: Bool
    public var lockPlayerLarge: Bool
    public var infoStrip: Bool
    public var islandPages: [String]
    /// Every disabled activity key (presets change only `managedActivities`).
    public var disabledActivities: [String]

    public init(island: Bool = true, nowPlaying: Bool = true, songPeek: Bool = true, watching: Bool = true,
                liveWaveform: Bool = true, systemHUD: Bool = true, notifications: Bool = false,
                calendarPeek: Bool = false, lowPower: Bool = true, accessoryAlerts: Bool = true,
                lockScreen: Bool = true, lockPlayer: Bool = true, lockPlayerLarge: Bool = false,
                infoStrip: Bool = false, islandPages: [String] = FeatureToggles.allIslandPages,
                disabledActivities: [String] = []) {
        self.island = island
        self.nowPlaying = nowPlaying
        self.songPeek = songPeek
        self.watching = watching
        self.liveWaveform = liveWaveform
        self.systemHUD = systemHUD
        self.notifications = notifications
        self.calendarPeek = calendarPeek
        self.lowPower = lowPower
        self.accessoryAlerts = accessoryAlerts
        self.lockScreen = lockScreen
        self.lockPlayer = lockPlayer
        self.lockPlayerLarge = lockPlayerLarge
        self.infoStrip = infoStrip
        self.islandPages = islandPages
        self.disabledActivities = disabledActivities
    }

    public static let allIslandPages = ["nowPlaying", "notifications", "calendar", "widgets", "shelf", "timer"]
    /// Status activities with a switch in Settings (Now Playing is `nowPlaying`).
    public static let managedActivities = ["charging", "lowBattery", "devices", "focus", "volume", "brightness", "unlock", "timer"]

    /// Only these activities on (Now Playing included when `nowPlaying`), others kept as they are.
    mutating func enableOnly(_ on: Set<String>) {
        var disabled = disabledActivities.filter { !Self.managedActivities.contains($0) && $0 != "nowPlaying" }
        disabled += Self.managedActivities.filter { !on.contains($0) }
        if !nowPlaying { disabled.append("nowPlaying") }
        disabledActivities = disabled
    }

    /// Island pages in `pages`, keeping the current order and appending new ones in canonical order.
    mutating func showPages(_ pages: Set<String>) {
        var result = islandPages.filter { pages.contains($0) }
        for p in Self.allIslandPages where pages.contains(p) && !result.contains(p) { result.append(p) }
        islandPages = result
    }
}

/// Starting points offered in the welcome. Each preset sets every switch it manages, and is
/// applied to the state from before any preset was picked, so the result never depends on the
/// order presets were tried in.
public enum SettingsPreset: String, CaseIterable, Sendable, Identifiable {
    case minimal, musicLover, everything, custom
    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .minimal: return "Minimal"
        case .musicLover: return "Music Lover"
        case .everything: return "Everything"
        case .custom: return "Custom"
        }
    }

    public var detail: String {
        switch self {
        case .minimal: return "The island and what's playing."
        case .musicLover: return "Large lock-screen player and a live waveform."
        case .everything: return "Every feature on."
        case .custom: return "Keep your current choices."
        }
    }

    public var symbol: String {
        switch self {
        case .minimal: return "circle.dotted"
        case .musicLover: return "music.note"
        case .everything: return "square.grid.2x2.fill"
        case .custom: return "slider.horizontal.3"
        }
    }

    public func apply(to base: FeatureToggles) -> FeatureToggles {
        var t = base
        switch self {
        case .custom:
            return base
        case .minimal:
            t.island = true; t.nowPlaying = true; t.songPeek = true
            t.watching = false; t.liveWaveform = false; t.systemHUD = false
            t.notifications = false; t.calendarPeek = false; t.lowPower = false; t.accessoryAlerts = false
            t.lockScreen = false; t.lockPlayer = false; t.infoStrip = false
            t.showPages(["nowPlaying"])
            t.enableOnly([])
        case .musicLover:
            t.island = true; t.nowPlaying = true; t.songPeek = true
            t.watching = true; t.liveWaveform = true; t.systemHUD = true
            t.notifications = false; t.calendarPeek = false; t.lowPower = false; t.accessoryAlerts = false
            t.lockScreen = true; t.lockPlayer = true; t.lockPlayerLarge = true; t.infoStrip = false
            t.showPages(["nowPlaying"])
            t.enableOnly(["volume"])
        case .everything:
            t.island = true; t.nowPlaying = true; t.songPeek = true
            t.watching = true; t.liveWaveform = true; t.systemHUD = true
            t.notifications = true; t.calendarPeek = true; t.lowPower = true; t.accessoryAlerts = true
            t.lockScreen = true; t.lockPlayer = true; t.infoStrip = false  // an alternative to the widget row, not an addition: never doubles up
            t.showPages(Set(FeatureToggles.allIslandPages))
            t.enableOnly(Set(FeatureToggles.managedActivities))
        }
        return t
    }

    /// The preset that `toggles` already equals when applied to itself, or Custom.
    public static func matching(_ toggles: FeatureToggles) -> SettingsPreset {
        for preset in [SettingsPreset.minimal, .musicLover, .everything] where same(preset.apply(to: toggles), toggles) {
            return preset
        }
        return .custom
    }

    private static func same(_ a: FeatureToggles, _ b: FeatureToggles) -> Bool {
        var a = a, b = b
        a.disabledActivities.sort(); b.disabledActivities.sort()
        return a == b
    }
}
