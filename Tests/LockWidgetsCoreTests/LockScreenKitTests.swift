import CoreGraphics
import Foundation
import Testing
@testable import LockWidgetsCore

// MARK: - Info strip

@Test func infoStripDefaultsShowWeatherAndBattery() {
    let on = InfoStripEntry.defaults.filter(\.enabled).map(\.item)
    #expect(on == [.weather, .macBattery])
    #expect(Set(InfoStripEntry.defaults.map(\.item)) == Set(InfoStripItem.allCases))
}

@Test func infoStripNormalizeKeepsOrderDropsDuplicatesAddsMissing() {
    let saved = [
        InfoStripEntry(item: .nextEvent, enabled: true),
        InfoStripEntry(item: .weather, enabled: false),
        InfoStripEntry(item: .nextEvent, enabled: false),
    ]
    let n = InfoStripEntry.normalized(saved)
    #expect(n.count == InfoStripItem.allCases.count)
    #expect(n[0] == InfoStripEntry(item: .nextEvent, enabled: true))
    #expect(n[1] == InfoStripEntry(item: .weather, enabled: false))
    #expect(n.filter { $0.item == .nextEvent }.count == 1)
}

@Test func infoStripMoveUpAndDown() {
    let list = InfoStripEntry.defaults
    let up = InfoStripEntry.move(list, item: .macBattery, by: -1)
    #expect(up.map(\.item).prefix(2) == [.macBattery, .weather])
    // Out of range: unchanged.
    #expect(InfoStripEntry.move(list, item: .weather, by: -1) == list)
    #expect(InfoStripEntry.move(list, item: .nextEvent, by: 1) == list)
}

@Test func primaryAccessoryPrefersAudioThenLowest() {
    let mouse = DeviceBattery(name: "Mouse", kind: .mouse, level: 10)
    let keyboard = DeviceBattery(name: "Keys", kind: .keyboard, level: 60)
    let pods = DeviceBattery(name: "Pods", kind: .earbuds, level: 80)
    let podsCase = DeviceBattery(name: "Pods", kind: .earbudCase, level: 5, component: "Case")
    #expect(InfoStripLogic.primaryAccessory([mouse, pods, podsCase])?.name == "Pods")
    #expect(InfoStripLogic.primaryAccessory([keyboard, mouse])?.name == "Mouse")
    #expect(InfoStripLogic.primaryAccessory([podsCase])?.kind == .earbudCase)
    #expect(InfoStripLogic.primaryAccessory([]) == nil)
}

@Test func gaugeFractionsAreClamped() {
    #expect(InfoStripLogic.aqiFraction(150) == 0.5)
    #expect(InfoStripLogic.aqiFraction(900) == 1)
    #expect(InfoStripLogic.aqiFraction(-3) == 0)
    let now = Date(timeIntervalSince1970: 10_000)
    #expect(InfoStripLogic.eventFraction(start: now.addingTimeInterval(-60), end: now.addingTimeInterval(60), now: now) == 1)
    #expect(abs(InfoStripLogic.eventFraction(start: now.addingTimeInterval(30 * 60), end: now.addingTimeInterval(3600), now: now) - 0.5) < 0.0001)
    #expect(InfoStripLogic.eventFraction(start: now.addingTimeInterval(5 * 3600), end: now.addingTimeInterval(6 * 3600), now: now) == 0.02)
    #expect(InfoStripLogic.joined(["22°", "", "85%"]) == "22°  ·  85%")
}

@Test func sunEventPicksNextRiseOrSet() {
    let day = 86_400.0
    let rise0 = Date(timeIntervalSince1970: 6 * 3600), set0 = Date(timeIntervalSince1970: 18 * 3600)
    let days = [(sunrise: rise0, sunset: set0), (sunrise: rise0.addingTimeInterval(day), sunset: set0.addingTimeInterval(day))]
    let noon = SunEvent.next(days: days, now: Date(timeIntervalSince1970: 12 * 3600))
    #expect(noon?.isSunrise == false)
    #expect(noon?.date == set0)
    #expect(abs((noon?.progress ?? 0) - 0.5) < 0.0001)
    #expect(noon?.symbol == "sunset.fill")
    let night = SunEvent.next(days: days, now: Date(timeIntervalSince1970: 24 * 3600))
    #expect(night?.isSunrise == true)
    #expect(night?.date == rise0.addingTimeInterval(day))
    #expect(abs((night?.progress ?? 0) - 0.5) < 0.0001)
    #expect(SunEvent.next(days: days, now: Date(timeIntervalSince1970: 3 * day)) == nil)
}

@Test func decodesSunriseAndSunsetAsAbsoluteTimes() throws {
    let json = """
    {"timezone":"Asia/Kolkata","utc_offset_seconds":19800,
     "current":{"temperature_2m":24,"weather_code":0,"is_day":1},
     "daily":{"time":["2026-12-03"],"weather_code":[0],"temperature_2m_max":[30],"temperature_2m_min":[15],
              "sunrise":["2026-12-03T06:59"],"sunset":["2026-12-03T17:58"]}}
    """
    let w = try OpenMeteo.decodeForecast(Data(json.utf8), locationName: "Pune", unit: .celsius)
    let rise = try #require(w.daily.first?.sunrise)
    // 06:59 at UTC+5:30 is 01:29 UTC.
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    #expect(utc.component(.hour, from: rise) == 1)
    #expect(utc.component(.minute, from: rise) == 29)
    #expect(w.daily.first?.sunset != nil)
    #expect(OpenMeteo.forecastURL(latitude: 1, longitude: 2, unit: .celsius).absoluteString.contains("sunrise"))
}

@Test func forecastWithoutSunTimesStillDecodes() throws {
    let json = """
    {"current":{"temperature_2m":8},"daily":{"time":["2026-11-27"],"weather_code":[3],"temperature_2m_max":[9],"temperature_2m_min":[4]}}
    """
    let w = try OpenMeteo.decodeForecast(Data(json.utf8), locationName: "X", unit: .celsius)
    #expect(w.daily.first?.sunrise == nil)
    #expect(w.nextSunEvent() == nil)
}

// MARK: - Player

@Test func seekTargetStaysInsideTrack() {
    #expect(PlayerSeek.target(position: 5, duration: 200, delta: -10) == 0)
    #expect(PlayerSeek.target(position: 50, duration: 200, delta: 10) == 60)
    #expect(PlayerSeek.target(position: 195, duration: 200, delta: 10) == 199.5)
    #expect(PlayerSeek.target(position: 5, duration: 0, delta: 10) == nil)
    #expect(PlayerSeek.position(x: 50, width: 100, duration: 300) == 150)
    #expect(PlayerSeek.position(x: 150, width: 100, duration: 300) == 300)
    #expect(PlayerSeek.position(x: 10, width: 0, duration: 300) == nil)
}

@Test func skipModeSymbols() {
    #expect(PlayerSkipMode.track.forwardSymbol == "forward.fill")
    #expect(PlayerSkipMode.seek.backSymbol == "gobackward.10")
}

@Test func likeGlyphFollowsService() {
    #expect(LikeService.from(bundleID: "com.apple.Music", isYouTubeMusic: false) == .appleMusic)
    #expect(LikeService.from(bundleID: "com.spotify.client", isYouTubeMusic: false) == .spotify)
    #expect(LikeService.from(bundleID: "com.google.Chrome", isYouTubeMusic: true) == .youtubeMusic)
    #expect(LikeService.from(bundleID: nil, isYouTubeMusic: false) == .other)
    #expect(LikeService.appleMusic.symbol(liked: true) == "star.fill")
    #expect(LikeService.spotify.symbol(liked: false) == "plus.circle")
    #expect(LikeService.youtubeMusic.symbol(liked: true) == "hand.thumbsup.fill")
    #expect(LikeService.other.symbol(liked: false) == "heart")
}

// MARK: - Layout

@Test func reflowMovesPlayerBelowWidgets() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let widgets = CGRect(x: 300, y: 500, width: 400, height: 100)
    let player = CGRect(x: 330, y: 520, width: 340, height: 150)
    let r = LockReflow.resolve(player: player, widgets: widgets, screen: screen, gap: 8)
    #expect(!r.intersects(widgets))
    #expect(r.maxY == widgets.minY - 8)
}

@Test func reflowUsesAboveWhenNoRoomBelow() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let widgets = CGRect(x: 300, y: 60, width: 400, height: 100)
    let player = CGRect(x: 330, y: 50, width: 340, height: 150)
    let r = LockReflow.resolve(player: player, widgets: widgets, screen: screen, gap: 8)
    #expect(r.minY == widgets.maxY + 8)
}

@Test func reflowLeavesSeparatePlayerAlone() {
    let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let widgets = CGRect(x: 300, y: 500, width: 400, height: 100)
    let player = CGRect(x: 300, y: 100, width: 340, height: 150)
    #expect(LockReflow.resolve(player: player, widgets: widgets, screen: screen) == player)
    // Clamped on screen.
    let off = CGRect(x: 900, y: -40, width: 340, height: 150)
    let c = LockReflow.resolve(player: off, widgets: widgets, screen: screen)
    #expect(c.maxX == 1000 && c.minY == 0)
}

@Test func lockDisplayIsMenuBarThenBuiltInThenFirst() {
    #expect(LockDisplayPicker.pick(displays: [3, 1, 2], main: 1, isBuiltIn: { $0 == 2 }) == 1)
    #expect(LockDisplayPicker.pick(displays: [3, 2], main: 1, isBuiltIn: { $0 == 2 }) == 2)
    #expect(LockDisplayPicker.pick(displays: [3, 4], main: 1, isBuiltIn: { _ in false }) == 3)
    #expect(LockDisplayPicker.pick(displays: [], main: 1, isBuiltIn: { _ in true }) == nil)
}

// MARK: - Lock polling

@Test func sessionLockedReading() {
    #expect(LockSession.isLocked(screenIsLocked: true, onConsole: true))
    #expect(LockSession.isLocked(screenIsLocked: nil, onConsole: false))
    #expect(!LockSession.isLocked(screenIsLocked: nil, onConsole: nil))
    #expect(!LockSession.isLocked(screenIsLocked: false, onConsole: true))
}

@Test func unlockGateNeedsGraceAndTwoReadings() {
    var gate = UnlockPollGate(grace: 1.0, needed: 2)
    let t0 = Date(timeIntervalSince1970: 0)
    // Not locked yet: never fires.
    do { let fired = gate.observe(sessionLocked: false, at: t0); #expect(!fired) }
    gate.didLock(at: t0)
    // Within grace, a stale "unlocked" reading is ignored.
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(0.5)); #expect(!fired) }
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(1.0)); #expect(!fired) }
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(1.5)); #expect(fired) }
    // Fires once.
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(2.0)); #expect(!fired) }
}

@Test func unlockGateResetsOnLockedReading() {
    var gate = UnlockPollGate(grace: 0, needed: 2)
    let t0 = Date(timeIntervalSince1970: 0)
    gate.didLock(at: t0)
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(1)); #expect(!fired) }
    do { let fired = gate.observe(sessionLocked: true, at: t0.addingTimeInterval(1.5)); #expect(!fired) }
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(2)); #expect(!fired) }
    do { let fired = gate.observe(sessionLocked: false, at: t0.addingTimeInterval(2.5)); #expect(fired) }
}

// MARK: - HUD glyph

@Test func hudGlyphs() {
    #expect(HUDGlyph.symbol(brightness: true, muted: true) == "sun.max.fill")
    #expect(HUDGlyph.symbol(brightness: false, muted: true) == "speaker.slash.fill")
    #expect(HUDGlyph.symbol(brightness: false, muted: false) == "speaker.wave.3.fill")
    #expect(HUDGlyph.variableValue(level: 0.5, muted: true) == 0)
    #expect(HUDGlyph.variableValue(level: 0.01, muted: false) == 0.05)
    #expect(HUDGlyph.variableValue(level: 2, muted: false) == 1)
    #expect(HUDGlyph.variableValue(level: 0, muted: false) == 0)
}
