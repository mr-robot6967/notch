import AppKit
import SwiftUI

// MARK: - Settings window

@MainActor
final class SettingsWindowController {
    /// Size and position are remembered under this name.
    static let frameName = "NotchSettings"
    static let minSize = NSSize(width: 700, height: 500)

    private var window: NSWindow?
    private let settings: AppSettings
    private let store: WidgetStore

    init(settings: AppSettings, store: WidgetStore) {
        self.settings = settings
        self.store = store
    }

    func show() {
        var restored = true
        if window == nil {
            let host = NSHostingController(rootView: SettingsView()
                .environmentObject(settings)
                .environmentObject(store)
                .environmentObject(AppDelegate.shared?.lockOverlay ?? LockScreenOverlay.placeholder))
            let w = NSWindow(contentViewController: host)
            w.title = "Notch Settings"
            // Full-size content, like System Settings: the sidebar runs the full height under the toolbar.
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titlebarSeparatorStyle = .automatic
            w.toolbarStyle = .unified
            w.contentMinSize = Self.minSize
            w.setContentSize(NSSize(width: 780, height: 580))
            w.isReleasedWhenClosed = false
            restored = w.setFrameUsingName(Self.frameName)
            w.setFrameAutosaveName(Self.frameName)
            window = w
        }
        // First time (no saved frame), or a saved frame that's no longer on any screen: open on the
        // screen the mouse is on (center() can pick an off-screen display for menu-bar apps).
        if let window, !window.isVisible,
           !restored || !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.screens.first
            if let vf = screen?.visibleFrame {
                let size = window.frame.size
                window.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.midY - size.height / 2))
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
