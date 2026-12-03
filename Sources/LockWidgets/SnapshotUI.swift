#if DEBUG
import AppKit
import SwiftUI
import LockWidgetsCore

/// `LockWidgets --snapshot <dir> --ui` (debug builds only): renders the island states, every
/// Settings page, the menu bar panel and the welcome steps to PNGs off-screen (windows are never
/// ordered in), with sample data and without touching saved settings.
@MainActor
enum SnapshotUI {
    static func run(into dir: URL, settings: AppSettings) {
        settings.persist = false
        var base = Config()
        base.onboardingDone = true
        base.notchPages = NotchPage.allCases.map(\.rawValue)
        base.idleActivity = "notPlaying"
        base.notchPageDots = true
        base.mirrorNotifications = true
        settings.config = base
        WidgetStore.shared.start()
        WidgetStore.shared.injectDemoDevices()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        Task { @MainActor in
            await island(dir, settings: settings)
            await settingsPages(dir)
            await panel(dir)
            await onboarding(dir)
            print("snapshot-ui: done → \(dir.path)")
            NSApp.terminate(nil)
        }
    }

    // MARK: Island

    private static func sampleArt() -> NSImage {
        NSImage(size: NSSize(width: 200, height: 200), flipped: false) { rect in
            NSGradient(colors: [.systemPink, .systemOrange, .systemPurple])?.draw(in: rect, angle: 45)
            return true
        }
    }

    private static func island(_ dir: URL, settings: AppSettings) async {
        let media = MediaController.shared
        let song = NowPlayingInfo(title: "Midnight City", artist: "M83", album: "Hurry Up, We're Dreaming", isPlaying: true,
                                  duration: 243, elapsed: 61, elapsedDate: Date(), rate: 1,
                                  bundleIdentifier: "com.apple.Music", appName: "Music", shuffleMode: 2, repeatMode: 1)
        media.injectSnapshotSong(song, artwork: sampleArt(), color: Color(red: 0.95, green: 0.45, blue: 0.5))
        let note = MirroredNotification(id: 1, bundleID: "com.apple.MobileSMS", appName: "Messages", title: "Alex",
                                        subtitle: "", body: "Are we still on for lunch tomorrow? I booked the table for one.",
                                        date: Date().addingTimeInterval(-300))
        NotificationMirror.shared.injectSnapshotNotifications([
            note,
            MirroredNotification(id: 2, bundleID: "com.apple.mail", appName: "Mail", title: "Your order has shipped",
                                 subtitle: "", body: "Arriving Thursday.", date: Date().addingTimeInterval(-7200)),
        ])

        func wrap<V: View>(_ view: V) -> some View {
            view.padding(24).background(Color(white: 0.5))
        }
        let compact: [(String, NotchContent)] = [
            ("nowplaying", .nowPlaying),
            ("volume", .hud(.volume, 0.62, false)),
            ("brightness", .hud(.brightness, 0.4, false)),
            ("charging", .transient(.charging(level: 76, state: .charging))),
            ("onhold", .transient(.charging(level: 80, state: .onHold))),
            ("focus", .transient(.focus(true, .doNotDisturb))),
            ("lowpower", .transient(.lowPower(true))),
            ("event", .transient(.event(title: "Design review", minutes: 5, colorHex: "#FF9500"))),
            ("accessory", .transient(.accessoryBattery(name: "Magic Mouse", symbol: "magicmouse.fill", level: 10))),
            ("notplaying", .idleNotPlaying),
            ("timerdone", .transient(.timerDone)),
        ]
        for (name, content) in compact {
            await render(wrap(IslandSnapshot.compact(content)), dark: true, to: dir.appendingPathComponent("island-compact-\(name).png"))
        }
        settings.config.lockedIndicator = "glow"
        await render(wrap(IslandSnapshot.compact(.locked)), dark: true, to: dir.appendingPathComponent("island-compact-locked-dot.png"))
        settings.config.lockedIndicator = "icon"
        await render(wrap(IslandSnapshot.compact(.locked)), dark: true, to: dir.appendingPathComponent("island-compact-locked-icon.png"))

        for page in NotchPage.allCases {
            await render(wrap(IslandSnapshot.expanded(page)), dark: true, to: dir.appendingPathComponent("island-open-\(page.rawValue).png"))
        }
        media.injectSnapshotSong(nil, artwork: nil, color: .white)
        await render(wrap(IslandSnapshot.expanded(.nowPlaying)), dark: true, to: dir.appendingPathComponent("island-open-notplaying.png"))
        media.injectSnapshotSong(song, artwork: sampleArt(), color: .pink)
        await render(wrap(IslandSnapshot.banner(note)), dark: true, to: dir.appendingPathComponent("island-banner.png"))
        await render(wrap(IslandSnapshot.songPeek(title: song.title, artist: song.artist)), dark: true,
                     to: dir.appendingPathComponent("island-songpeek.png"))
    }

    // MARK: Settings

    private static func settingsPages(_ dir: URL) async {
        let host = NSHostingController(rootView: SettingsView()
            .environmentObject(AppSettings.shared)
            .environmentObject(WidgetStore.shared)
            .environmentObject(LockScreenOverlay.placeholder))
        let w = NSWindow(contentViewController: host)
        w.title = "Notch Settings"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.titlebarSeparatorStyle = .automatic
        w.toolbarStyle = .unified
        w.setContentSize(NSSize(width: 780, height: 580))
        w.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        w.isReleasedWhenClosed = false
        for (dark, suffix) in [(false, "light"), (true, "dark")] {
            w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let pages: [SettingsPage] = dark ? [.notch, .general] : SettingsPage.allCases
            for page in pages {
                SettingsNavigation.shared.page = page
                try? await Task.sleep(for: .milliseconds(450))
                if let frame = w.contentView?.superview {
                    capture(frame, to: dir.appendingPathComponent("settings-\(page.rawValue)-\(suffix).png"))
                }
            }
        }
        w.close()
    }

    // MARK: Menu bar panel

    private static func panel(_ dir: URL) async {
        for dark in [false, true] {
            for tab in MenuPanelTab.allCases {
                MenuPanelModel.shared.tab = tab
                let view = MenuPanelView(onSize: { _ in })
                    .background(VisualEffect())
                await render(view, dark: dark, to: dir.appendingPathComponent("panel-\(tab.rawValue)-\(dark ? "dark" : "light").png"))
            }
        }
    }

    private struct VisualEffect: NSViewRepresentable {
        func makeNSView(context: Context) -> NSVisualEffectView {
            let v = NSVisualEffectView()
            v.material = .popover
            v.blendingMode = .withinWindow
            v.state = .active
            return v
        }
        func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
    }

    // MARK: Welcome

    private static func onboarding(_ dir: URL) async {
        for step in [0, 1, 2, 3, 5] {
            await render(OnboardingSnapshot.view(step: step).background(Color(white: 0.45)), size: OnboardingSnapshot.size,
                         dark: true, to: dir.appendingPathComponent("welcome-step\(step).png"), settle: 0.9)
        }
    }

    // MARK: Rendering

    /// Lays the view out in a borderless window that is never shown, lets it settle, then draws it.
    private static func render<V: View>(_ view: V, size: CGSize? = nil, dark: Bool, to url: URL, settle: Double = 0.35) async {
        let host = NSHostingView(rootView: view
            .environment(\.colorScheme, dark ? .dark : .light)
            .environmentObject(AppSettings.shared)
            .environmentObject(WidgetStore.shared)
            .environmentObject(NotchModel.shared))
        let fitting = size ?? host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -30000, y: -30000), size: fitting),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: fitting)
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .seconds(settle))
        host.layoutSubtreeIfNeeded()
        capture(host, to: url)
        window.close()
    }

    private static func capture(_ view: NSView, to url: URL) {
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            print("render failed: \(url.lastPathComponent)")
            return
        }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try? png.write(to: url)
    }
}
#endif
