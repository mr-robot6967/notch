import Foundation
import Testing
@testable import LockWidgetsCore

// Checks for the Apple HIG pass: copy style, sizes and effects that are easy to regress.

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ name: String) -> String {
    (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/LockWidgets/\(name)"), encoding: .utf8)) ?? ""
}

private func appSources() -> [(String, String)] {
    let dir = repoRoot.appendingPathComponent("Sources/LockWidgets")
    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
    return names.filter { $0.hasSuffix(".swift") }.sorted().map { ($0, source($0)) }
}

private func matches(_ pattern: String, in text: String) -> [String] {
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
    return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
        Range($0.range(at: 1), in: text).map { String(text[$0]) }
    }
}

// MARK: - Relative ages

@Test func relativeAgeIsShortAndRoundsDown() {
    let en = Locale(identifier: "en_US")
    #expect(RelativeAge.short(0, locale: en) == "now")
    #expect(RelativeAge.short(59, locale: en) == "now")
    #expect(RelativeAge.short(-30, locale: en) == "now")
    #expect(RelativeAge.short(5 * 60 + 59, locale: en) == "5m")
    #expect(RelativeAge.short(2 * 3600 + 1800, locale: en) == "2h")
    #expect(RelativeAge.short(3 * 86400 + 100, locale: en) == "3d")
}

// MARK: - Shelf

@Test func shelfClearAsksOnlyWhenItWouldDeleteCachedCopies() {
    let cache = "/Users/me/Library/Caches/Notch/Shelf"
    #expect(ShelfCache.isCached("\(cache)/clip.txt", cacheDir: cache))
    #expect(ShelfCache.isCached("\(cache)/../Shelf/image.png", cacheDir: cache))
    #expect(!ShelfCache.isCached("/Users/me/Desktop/report.pdf", cacheDir: cache))
    #expect(!ShelfCache.isCached("\(cache)Other/file", cacheDir: cache)) // a sibling folder, not inside
    #expect(!ShelfCache.isCached(cache, cacheDir: cache))
    #expect(!ShelfCache.clearNeedsConfirmation(items: ["/Users/me/Desktop/a.pdf"], cacheDir: cache))
    #expect(ShelfCache.clearNeedsConfirmation(items: ["/Users/me/Desktop/a.pdf", "\(cache)/b.txt"], cacheDir: cache))
    #expect(!ShelfCache.clearNeedsConfirmation(items: [], cacheDir: cache))
}

// MARK: - Copy

@Test func titleCaseCheck() {
    #expect(TitleCase.isTitleCase("Open Full-Screen Preview"))
    #expect(TitleCase.isTitleCase("View Release Notes on GitHub"))
    #expect(TitleCase.isTitleCase("Add App…"))
    #expect(TitleCase.isTitleCase("Show in Island"))
    #expect(!TitleCase.isTitleCase("Check again"))
    #expect(!TitleCase.isTitleCase("Open full-screen preview"))
}

/// Buttons and menu items use title-style capitalisation (HIG Writing).
@Test func buttonAndMenuTitlesAreTitleCase() {
    let patterns = [#"Button\("([^"\\]+)""#, #"menuItem\("([^"\\]+)""#, #"PanelRow\(symbol: "[^"]+", title: "([^"\\]+)""#]
    var checked = 0
    for (name, text) in appSources() {
        for pattern in patterns {
            for title in matches(pattern, in: text) where !title.isEmpty {
                checked += 1
                #expect(TitleCase.isTitleCase(title), "\(name): \"\(title)\" should be title case")
            }
        }
    }
    #expect(checked > 50)
}

@Test func playbackCopySaysNotPlaying() {
    for (name, text) in appSources() {
        #expect(!text.contains("Text(\"Nothing playing\")"), "\(name) still says Nothing playing")
        #expect(!text.contains("Text(\"Not playing\")"), "\(name): use \"Not Playing\"")
    }
}

// MARK: - Island type, sizes and effects

@Test func islandTextIsAtLeastTenPoints() {
    for name in ["NotchViews.swift", "NotchLink.swift", "IslandExtras.swift"] {
        let text = source(name)
        // Text views only (symbols inside small circles may be smaller).
        for line in text.split(separator: "\n") where line.contains("Text(") {
            for size in matches(#"\.system\(size: ([0-9.]+)"#, in: String(line)) {
                #expect((Double(size) ?? 0) >= 10, "\(name): \(line)")
            }
        }
        #expect(!text.contains("size: 14.5"), "\(name): fractional size")
    }
}

@Test func islandUsesSFProExceptBigNumerals() {
    let views = source("NotchViews.swift")
    let rounded = views.split(separator: "\n").filter { $0.contains("design: .rounded") }
    // Only the timer's countdown and the widgets page's big values.
    #expect(rounded.count <= 2, "\(rounded)")
    #expect(rounded.allSatisfy { $0.contains("size: 18") || $0.contains("size: 15") })
    #expect(!source("NotchLink.swift").contains("design: .rounded"))
    #expect(!views.contains(".uppercased()"))
}

@Test func noGlowsOrHairlinesInTheIsland() {
    let views = source("NotchViews.swift")
    #expect(!views.contains(".shadow(color: tint"))
    #expect(!views.contains(".shadow(color: color"))
    #expect(!views.contains("BreathingGlow"))
    #expect(!views.contains("lineWidth: 0.5"))
}

@Test func pressFeedbackIsSubtle() {
    let views = source("NotchViews.swift")
    #expect(views.contains("configuration.isPressed ? 0.92 : 1"))
    #expect(!views.contains("dampingFraction: 0.38"))
    #expect(source("LockPlayer.swift").contains("configuration.isPressed ? 0.92 : 1"))
}

/// The tuned island motion must not drift (fast springs, no blur on the opening content).
@Test func islandMotionKeepsTunedValues() {
    let layout = source("IslandLayout.swift")
    #expect(layout.contains("static var open: Animation { shell(.spring(response: 0.30, dampingFraction: 0.86)) }"))
    #expect(layout.contains("static var close: Animation { shell(.spring(response: 0.28, dampingFraction: 1.0)) }"))
    #expect(layout.contains("static var hover: Animation { shell(.spring(response: 0.26, dampingFraction: 0.72)) }"))
    #expect(layout.contains("static let closed = Radii(bottom: 12, flare: 6)"))
    #expect(layout.contains("static let expanded = Radii(bottom: 35, flare: 19)"))
    #expect(layout.contains("static let contentDelay: Double = 0.04"))
    #expect(!source("NotchViews.swift").contains("blur: 14"))
}

// MARK: - Accessibility

@Test func reduceMotionIsHonouredWhereThingsMove() {
    #expect(source("NotchViews.swift").components(separatedBy: "accessibilityReduceMotion").count - 1 >= 3)
    #expect(source("Onboarding.swift").contains("accessibilityReduceMotion"))
    #expect(source("NotchController.swift").contains("!IslandMotion.reduceMotion"))
}

@Test func contrastAndTransparencySettingsAreHonoured() {
    let views = source("NotchViews.swift")
    #expect(views.contains("colorSchemeContrast"))
    #expect(views.contains("accessibilityReduceTransparency"))
}

@Test func iconOnlyIslandControlsHaveLabels() {
    let views = source("NotchViews.swift")
    for label in ["\"Previous\"", "\"Next\"", "\"Audio Output\"", "\"Reply\"", "\"Send\"", "\"Remove from Shelf\"", "\"Dismiss\""] {
        #expect(views.contains(".accessibilityLabel(\(label)") || views.contains("label: \(label)"), "missing \(label)")
    }
    #expect(source("SettingsView.swift").contains(".accessibilityValue(format(value))"))
}

// MARK: - Destructive actions and windows

@Test func destructiveActionsConfirm() {
    let search = source("SettingsSearch.swift")
    #expect(search.contains("Restore Default Settings?"))
    #expect(search.components(separatedBy: "hasDestructiveAction = true").count - 1 >= 2)
    #expect(source("SettingsView.swift").contains("Button(\"Restore Defaults…\""))
    #expect(source("NotchController.swift").contains("Clear the Shelf?"))
    for (name, text) in appSources() {
        #expect(!text.contains("{ shelf.clear() }"), "\(name): clear the shelf through confirmAndClear()")
        #expect(!text.contains("{ settings.resetToDefaults() }"), "\(name): restore defaults must confirm")
    }
}

@Test func settingsWindowIsSystemSettingsLike() {
    let windows = source("Windows.swift")
    #expect(windows.contains(".fullSizeContentView"))
    #expect(windows.contains("setFrameAutosaveName"))
    #expect(source("SettingsSearch.swift").contains(".pickerStyle(.segmented)"))
}

@Test func menuPanelIsControlCenterLike() {
    let panel = source("MenuPanel.swift")
    #expect(panel.contains("static let width: CGFloat = 320"))
    #expect(!panel.contains(".uppercased()"))
    #expect(!panel.contains(".controlSize(.mini)"))
    #expect(!panel.contains("applicationIconImage"))
}

/// The album-art flip is state-driven: a transition replayed it whenever the art view was
/// re-inserted (two flips per skip, one on pause/play).
@Test func artworkFlipIsNotATransition() {
    let views = source("NotchViews.swift")
    #expect(!views.contains("insertion: .modifier(active: FlipModifier"))
    #expect(views.contains(".modifier(FlipModifier(angle: flip.angle))"))
    #expect(views.contains("onChange(of: key)"))
}

@Test func statusMenuLeavesCommandPForPrint() {
    let delegate = source("AppDelegate.swift")
    #expect(!delegate.contains("key: \"p\""))
    #expect(delegate.contains("orderFrontStandardAboutPanel"))
}
