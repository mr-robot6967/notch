import Foundation
import Testing
@testable import LockWidgetsCore

// MARK: - Accessory battery alerts

@Test func accessoryAlertsOncePerThresholdPerDischarge() {
    var t = BatteryAlertTracker()
    #expect(t.check(id: "m", level: 50, isCharging: false) == nil)
    #expect(t.check(id: "m", level: 20, isCharging: false) == 20)
    t.markAlerted(id: "m", threshold: 20)
    #expect(t.check(id: "m", level: 19, isCharging: false) == nil)
    #expect(t.check(id: "m", level: 22, isCharging: false) == nil) // wobble, still within +5
    #expect(t.check(id: "m", level: 18, isCharging: false) == nil)
    #expect(t.check(id: "m", level: 10, isCharging: false) == 10)
    t.markAlerted(id: "m", threshold: 10)
    #expect(t.check(id: "m", level: 5, isCharging: false) == nil)
}

@Test func accessoryAlertsRearmAboveThresholdPlusHysteresis() {
    var t = BatteryAlertTracker()
    t.markAlerted(id: "m", threshold: 10) // marks 10 and 20
    #expect(t.hasAlerted(id: "m", threshold: 20))
    _ = t.check(id: "m", level: 16, isCharging: true) // 10 re-armed (16 > 15), 20 not yet
    #expect(!t.hasAlerted(id: "m", threshold: 10))
    #expect(t.hasAlerted(id: "m", threshold: 20))
    _ = t.check(id: "m", level: 26, isCharging: true)
    #expect(!t.hasAlerted(id: "m", threshold: 20))
    #expect(t.check(id: "m", level: 20, isCharging: false) == 20)
}

@Test func accessoryAlertsNeverWhileChargingOrAtZero() {
    var t = BatteryAlertTracker()
    #expect(t.check(id: "a", level: 8, isCharging: true) == nil)
    #expect(t.check(id: "a", level: 0, isCharging: false) == nil)
    // Seen first already very low: one alert, the lowest threshold.
    #expect(t.check(id: "a", level: 8, isCharging: false) == 10)
    // Unshown alerts are offered again.
    #expect(t.check(id: "a", level: 8, isCharging: false) == 10)
    // Devices are independent.
    #expect(t.check(id: "b", level: 15, isCharging: false) == 20)
}

// MARK: - Edge progress

@Test func edgeProgressPriorityAndFractions() {
    let now = Date(timeIntervalSince1970: 10_000)
    let meeting = (start: now.addingTimeInterval(-900), end: now.addingTimeInterval(2700))
    let timer = EdgeProgress.pick(timer: (remaining: 45, total: 60), meeting: meeting, charging: (40, 80), now: now)
    #expect(timer?.source == .timer)
    #expect(abs((timer?.fraction ?? 0) - 0.25) < 0.0001)
    let m = EdgeProgress.pick(timer: nil, meeting: meeting, charging: (40, 80), now: now)
    #expect(m?.source == .meeting)
    #expect(abs((m?.fraction ?? 0) - 0.25) < 0.0001)
    let c = EdgeProgress.pick(timer: (0, 60), meeting: (now.addingTimeInterval(60), now.addingTimeInterval(120)),
                              charging: (40, 80), now: now)
    #expect(c?.source == .charging)
    #expect(abs((c?.fraction ?? 0) - 0.5) < 0.0001)
    #expect(EdgeProgress.pick(timer: nil, meeting: nil, charging: (80, 80), now: now) == nil)
    #expect(EdgeProgress.pick(timer: nil, meeting: nil, charging: nil, now: now) == nil)
}

// MARK: - Screenshots

@Test func screenshotFolderFromDefaults() {
    let home = URL(fileURLWithPath: "/Users/test", isDirectory: true)
    #expect(ScreenshotFiles.folder(fromDefault: nil, home: home).path == "/Users/test/Desktop")
    #expect(ScreenshotFiles.folder(fromDefault: "  ", home: home).path == "/Users/test/Desktop")
    #expect(ScreenshotFiles.folder(fromDefault: "~/Pictures/Shots", home: home).path == "/Users/test/Pictures/Shots")
    #expect(ScreenshotFiles.folder(fromDefault: "/Volumes/X/Shots/", home: home).path == "/Volumes/X/Shots")
    #expect(ScreenshotFiles.folder(fromDefault: "relative", home: home).path == "/Users/test/Desktop")
    #expect(ScreenshotFiles.isFinalized(name: "Screenshot 2026-11-29 at 10.00.00.png"))
    #expect(!ScreenshotFiles.isFinalized(name: ".Screenshot 2026-11-29 at 10.00.00.png-abc"))
}
