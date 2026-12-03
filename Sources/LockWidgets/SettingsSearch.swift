import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LockWidgetsCore

// MARK: - Navigation, deep links and the highlight pulse

struct SettingsScrollRequest: Equatable {
    let anchor: String
    let token: Int
    /// Time for a newly shown tab to lay out before scrolling.
    let delay: Double
}

final class SettingsNavigation: ObservableObject {
    static let shared = SettingsNavigation()
    @Published var page: SettingsPage? = .notch
    @Published var scrollRequest: SettingsScrollRequest?
    @Published private(set) var highlight: String?
    private var token = 0

    /// Switches to the entry's tab, scrolls its row into the middle and pulses it. A row hidden by
    /// another setting (e.g. Hover delay while opening on click) falls back to the row that shows it.
    @MainActor func reveal(_ entry: SettingsSearchEntry) {
        guard let page = SettingsPage(rawValue: entry.tab) else { return }
        let switching = self.page != page
        self.page = page
        guard entry.anchor != nil else { return }
        let config = AppSettings.shared.config
        var target: SettingsSearchEntry? = entry
        while let current = target, let anchor = current.anchor, !SettingsReveal.isShown(anchor, config) {
            target = current.parent.flatMap(SettingsSearchIndex.entry(id:))
        }
        guard let anchor = target?.anchor ?? entry.anchor else { return }
        token += 1
        scrollRequest = SettingsScrollRequest(anchor: anchor, token: token, delay: switching ? 0.25 : 0.05)
    }

    @MainActor func reveal(entryID: String) {
        if let entry = SettingsSearchIndex.entry(id: entryID) { reveal(entry) }
    }

    /// Pulses a row for about two seconds; a newer pulse replaces it.
    @MainActor func flash(_ anchor: String) {
        token += 1
        let mine = token
        withAnimation(.easeOut(duration: 0.2)) { highlight = anchor }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.token == mine else { return }
            withAnimation(.easeOut(duration: 0.4)) { self.highlight = nil }
        }
    }
}

/// Rows that only exist while another setting allows them (mirrors the conditions in SettingsView).
enum SettingsReveal {
    static func isShown(_ anchor: String, _ c: Config) -> Bool {
        switch anchor {
        case "notch.hoverDelay": return c.notchExpandMode == .hover
        case "notch.screenshots": return c.notchPages.contains(NotchPage.shelf.rawValue)
        case "general.lockSound", "general.unlockSound", "general.customLock", "general.customUnlock": return c.lockSounds
        case "np.peekDuration": return c.songChangePeek
        case "np.swipeDirection": return c.swipeToSkip
        case "np.jiggleAmount": return c.skipJiggle
        case "focus.holdPeeks": return c.respectFocus
        case "calendar.before", "calendar.duration": return c.calendarPeek
        case "notif.body", "notif.sound", "notif.duration", "notif.style", "notif.reply", "notif.apps": return c.mirrorNotifications
        case "notif.tap": return c.mirrorNotifications && c.notificationReply
        case "layout.resetPositions": return c.freeLayout
        case "layout.size": return !c.lockScreenAutoSize
        case "strip.style", "strip.tint", "strip.items": return c.infoStripEnabled
        case "theme.glassFinish": return c.visualStyle == .glass
        case "theme.glassStrength": return c.visualStyle == .glass && ["dark", "light"].contains(c.glassFinish)
        case "theme.glyphs": return c.visualStyle == .floating
        case "theme.card", "theme.radius": return c.visualStyle != .floating
        case "theme.customAccent": return c.accentSource == .custom
        case "weather.city": return c.locationMode == .city
        default: return true
        }
    }
}

extension View {
    /// Marks a settings row as a search target: a scroll anchor that pulses when revealed.
    func settingsAnchor(_ id: String, active: Bool = true) -> some View {
        modifier(SettingsAnchorModifier(id: id, active: active))
    }
}

private struct SettingsAnchorModifier: ViewModifier {
    let id: String
    let active: Bool
    @ObservedObject private var nav = SettingsNavigation.shared

    func body(content: Content) -> some View {
        if active {
            content
                .id(id)
                .background {
                    if nav.highlight == id {
                        HighlightPulse()
                            .padding(.horizontal, -8)
                            .padding(.vertical, -4)
                            .transition(.opacity)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
        }
    }
}

/// A soft accent wash that breathes while the row is highlighted. No outline, no glow.
private struct HighlightPulse: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(Color.accentColor)
            .phaseAnimator([0.08, 0.2]) { shape, opacity in
                shape.opacity(opacity)
            } animation: { _ in .easeInOut(duration: 0.5) }
    }
}

// MARK: - "New" badges

/// Pages with recently added features show "New" in the sidebar until they're first opened.
@MainActor
final class NewBadges: ObservableObject {
    static let shared = NewBadges()
    /// Notch Link, the info strip, screenshots on the shelf and the charging sound.
    static let pages: Set<SettingsPage> = [.link, .widgets, .notch, .battery]
    private static let key = "settingsSeenNewPages"

    @Published private(set) var seen: Set<String>

    private init() {
        seen = Set(UserDefaults.standard.stringArray(forKey: Self.key) ?? [])
    }

    func isNew(_ page: SettingsPage) -> Bool { Self.pages.contains(page) && !seen.contains(page.rawValue) }

    func isNew(_ section: SettingsSection) -> Bool { section.pages.contains { isNew($0.0) } }

    func markSeen(_ page: SettingsPage) {
        guard isNew(page) else { return }
        seen.insert(page.rawValue)
        UserDefaults.standard.set(Array(seen).sorted(), forKey: Self.key)
    }
}

struct NewBadge: View {
    var body: some View {
        Text("New")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.secondary.opacity(0.16)))
    }
}

// MARK: - Sidebar pieces

/// System Settings style icon: a white symbol on a small rounded tile with a soft gradient.
struct SettingsIconTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 22

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.27, style: .continuous).fill(color.gradient))
            .accessibilityHidden(true)
    }
}

struct SearchResultRow: View {
    let entry: SettingsSearchEntry

    var body: some View {
        let section = SettingsSection.containing(SettingsPage(rawValue: entry.tab) ?? .general)
        HStack(spacing: 8) {
            SettingsIconTile(symbol: section.symbol, color: section.color)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title).font(.system(size: 13)).lineLimit(1)
                Text(entry.breadcrumb).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 1)
    }
}

final class SettingsSearchModel: ObservableObject {
    @Published var query = "" {
        didSet { if query != oldValue { picked = nil } }
    }
    /// The result last opened, kept selected while the query stays the same.
    @Published var picked: String?
    var isActive: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    var results: [SettingsSearchEntry] { SettingsSearchIndex.search(query) }
}

// MARK: - Tab bar

/// Segmented tabs for a sidebar section: the selected tab sits on a sliding accent pill.
struct SettingsTabBar: View {
    let pages: [(SettingsPage, String)]
    let selection: SettingsPage
    let select: (SettingsPage) -> Void
    @ObservedObject private var badges = NewBadges.shared
    @Namespace private var pill

    var body: some View {
        HStack(spacing: 2) {
            ForEach(pages, id: \.0) { page, title in
                let selected = page == selection
                Button { select(page) } label: {
                    HStack(spacing: 4) {
                        Text(title).lineLimit(1)
                        if badges.isNew(page) && !selected {
                            Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                        }
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.secondary)
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.accentColor)
                                .matchedGeometryEffect(id: "pill", in: pill)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.06)))
        .animation(.spring(response: 0.32, dampingFraction: 0.82), value: selection)
    }
}

// MARK: - Export / import

@MainActor
enum SettingsBackupActions {
    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static func export() {
        let data: Data
        do {
            data = try SettingsBackup.makeExport(config: AppSettings.shared.config.jsonObject, appVersion: appVersion)
        } catch {
            alert("Couldn't Export Settings", error.localizedDescription)
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        let day = Date().formatted(.iso8601.year().month().day())
        panel.nameFieldStringValue = "Notch Settings \(day).json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            alert("Couldn't Export Settings", error.localizedDescription)
        }
    }

    static func importSettings() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let imported: [String: Any]
        do {
            let data = try Data(contentsOf: url)
            imported = try SettingsBackup.parse(data)
        } catch SettingsBackupError.newerVersion {
            alert("Can't Import Settings", "This file was made by a newer version of Notch. Update Notch and try again.")
            return
        } catch {
            alert("Can't Import Settings", "This file isn't a Notch settings file.")
            return
        }

        let settings = AppSettings.shared
        let before = settings.config.jsonObject
        let merged = SettingsBackup.merge(imported: imported, into: before, knownKeys: Config.knownKeys)
        guard let next = Config.from(jsonObject: merged) else {
            alert("Can't Import Settings", "The settings in this file couldn't be read.")
            return
        }
        let changed = SettingsBackup.changedKeys(old: before, new: next.jsonObject)
        guard !changed.isEmpty else {
            alert("Nothing to Import", "Your settings already match this file.")
            return
        }

        var names: [String] = []
        for key in changed {
            let name = label(for: key)
            if !names.contains(name) { names.append(name) }
        }
        let shown = names.prefix(8).joined(separator: ", ")
        let more = names.count > 8 ? " and \(names.count - 8) more" : ""
        let confirm = NSAlert()
        confirm.messageText = changed.count == 1 ? "Change 1 Setting?" : "Change \(changed.count) Settings?"
        confirm.informativeText = "\(shown)\(more).\n\nSign-ins, Notch Link pairings and your files aren't affected."
        confirm.addButton(withTitle: "Import")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }
        settings.config = next
    }

    /// The name a setting has in the window, for the import summary.
    static func label(for key: String) -> String {
        switch key {
        case "disabledActivities": return "Live activities"
        case "activityDurations": return "Timings"
        case "notchPages": return "Island pages"
        case "notificationKnownApps", "mutedNotificationApps": return "Notifications per app"
        case "widgetPlacements": return "Widget positions"
        default:
            return SettingsSearchIndex.entries.first { $0.configKey == key }?.title ?? SettingsBackup.humanize(key)
        }
    }

    private static func alert(_ title: String, _ message: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        a.runModal()
    }
}

// MARK: - Page reset

@MainActor
enum SettingsPageReset {
    static func canReset(_ page: SettingsPage) -> Bool {
        !SettingsSearchIndex.resetKeys(forTab: page.rawValue).isEmpty
    }

    static func confirmAndReset(_ page: SettingsPage, title: String) {
        let a = NSAlert()
        a.messageText = "Reset \(title)?"
        a.informativeText = "Options on this page go back to their defaults. Other pages stay as they are."
        a.addButton(withTitle: "Reset")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        withAnimation(.easeInOut(duration: 0.2)) { AppSettings.shared.resetTab(page.rawValue) }
    }
}
