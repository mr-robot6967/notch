import Foundation
import Testing
@testable import LockWidgetsCore

// MARK: - Search ranking

@Test func searchRanksTitlePrefixFirst() {
    let results = SettingsSearchIndex.search("hover")
    #expect(results.first?.id == "notch.hoverDelay")
}

@Test func searchEmptyOrBlankQueryMatchesNothing() {
    #expect(SettingsSearchIndex.search("").isEmpty)
    #expect(SettingsSearchIndex.search("   ").isEmpty)
}

@Test func searchNeedsEveryWordAndIgnoresCaseAndAccents() {
    let results = SettingsSearchIndex.search("JIGGLE str")
    #expect(results.first?.id == "np.jiggleAmount")
    #expect(!results.contains { $0.id == "np.jiggle" })
    #expect(SettingsSearchIndex.search("célsius").contains { $0.id == "weather.unit" })
}

@Test func searchFindsByKeywordAndBreadcrumb() {
    #expect(SettingsSearchIndex.search("airpods").contains { $0.id == "devices.show" })
    #expect(SettingsSearchIndex.search("caffeinate").first?.id == "notch.keepAwake")
    // "full screen" splits on the hyphen in "full-screen".
    #expect(SettingsSearchIndex.search("full screen").first?.id == "notch.hideFullscreen")
    // Breadcrumb words match too, below title and keyword hits.
    let lock = SettingsSearchIndex.search("lock screen like")
    #expect(lock.first?.id == "lock.like")
}

@Test func searchPrefersTitleOverKeyword() {
    let entries = [
        SettingsSearchEntry(id: "a", title: "Something else", keywords: ["spacing"], tab: "general"),
        SettingsSearchEntry(id: "b", title: "Spacing", tab: "general"),
    ]
    #expect(SettingsSearchIndex.search("spac", in: entries).map(\.id) == ["b", "a"])
}

@Test func searchRespectsLimit() {
    #expect(SettingsSearchIndex.search("s", limit: 5).count == 5)
}

@Test func breadcrumbsReadSectionThenTab() {
    #expect(SettingsSearchIndex.entry(id: "np.peek")?.breadcrumb == "Island › Now Playing")
    #expect(SettingsSearchIndex.entry(id: "general.export")?.breadcrumb == "General")
}

// MARK: - Index integrity

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func source(_ name: String) -> String {
    (try? String(contentsOf: repoRoot.appendingPathComponent("Sources/LockWidgets/\(name)"), encoding: .utf8)) ?? ""
}

@Test func indexIdsAreUniqueAndTabsExist() {
    let ids = SettingsSearchIndex.entries.map(\.id)
    #expect(Set(ids).count == ids.count)
    for entry in SettingsSearchIndex.entries {
        #expect(SettingsSearchIndex.tab(id: entry.tab) != nil, "unknown tab \(entry.tab)")
        if let parent = entry.parent {
            let p = SettingsSearchIndex.entry(id: parent)
            #expect(p != nil, "missing parent \(parent)")
            #expect(p?.tab == entry.tab, "parent on another tab: \(entry.id)")
        }
    }
}

@Test func everyAnchorExistsInSettingsView() {
    let view = source("SettingsView.swift")
    #expect(!view.isEmpty)
    for entry in SettingsSearchIndex.entries {
        guard let anchor = entry.anchor else { continue }
        let literal = view.contains("settingsAnchor(\"\(anchor)\"")
        let dynamic = anchor.hasPrefix("notch.page.") && view.contains("settingsAnchor(\"notch.page.\" + page.rawValue)")
        #expect(literal || dynamic, "no row for anchor \(anchor)")
    }
}

@Test func everyAnchoredRowIsSearchable() throws {
    let view = source("SettingsView.swift")
    let regex = try NSRegularExpression(pattern: #"settingsAnchor\("([A-Za-z0-9.]+)""#)
    let anchors = Set(SettingsSearchIndex.entries.compactMap(\.anchor))
    let matches = regex.matches(in: view, range: NSRange(view.startIndex..., in: view))
    #expect(matches.count > 100)
    for match in matches {
        let id = String(view[Range(match.range(at: 1), in: view)!])
        if id == "notch.page." { continue }
        #expect(anchors.contains(id), "row \(id) has no search entry")
    }
}

@Test func plainConfigKeysExistInConfig() {
    let settings = source("Settings.swift")
    for entry in SettingsSearchIndex.entries {
        guard let key = entry.configKey, !key.contains(":") else { continue }
        #expect(settings.contains("var \(key):"), "Config has no \(key)")
    }
}

@Test func resetKeysNeverIncludeSecretsOrPairings() {
    for tab in SettingsSearchIndex.tabs {
        let keys = SettingsSearchIndex.resetKeys(forTab: tab.id)
        #expect(keys.allSatisfy { !SettingsReset.protectedKeys.contains($0) })
    }
    #expect(SettingsSearchIndex.resetKeys(forTab: "link").isEmpty)
}

// MARK: - Backup

private func sampleConfig() -> [String: Any] {
    [
        "notchEnabled": true,
        "hoverDelay": 0.25,
        "notchPages": ["nowPlaying", "shelf"],
        "spotifyClientID": "abc123",
        "linkDeviceID": "DEVICE-1",
        "linkPeers": [["id": "peer", "name": "Other Mac"]],
        "linkName": "Studio",
        "shelfItems": ["/Users/me/file.txt"],
        "customLockSoundPath": "/Users/me/lock.aiff",
        "hiddenDevices": ["aa-bb-cc"],
        "onboardingDone": true,
        "hoverMigrated": true,
        "glassMigrationDone": true,
        "idleRestored": true,
        "someAccessToken": "secret",
    ]
}

@Test func exportLeavesOutSecretsIdentityAndPaths() throws {
    let data = try SettingsBackup.makeExport(config: sampleConfig(), appVersion: "1.2.3",
                                             date: Date(timeIntervalSince1970: 0))
    let file = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(file["format"] as? String == SettingsBackup.format)
    #expect(file["version"] as? Int == 1)
    #expect(file["appVersion"] as? String == "1.2.3")
    #expect(file["exportedAt"] as? String == "1970-01-01T00:00:00Z")
    let settings = try #require(file["settings"] as? [String: Any])
    #expect(Set(settings.keys) == ["notchEnabled", "hoverDelay", "notchPages", "spotifyClientID"])
    let text = String(decoding: data, as: UTF8.self)
    #expect(!text.contains("DEVICE-1") && !text.contains("secret") && !text.contains("/Users/me"))
}

@Test func exportImportRoundTrip() throws {
    let data = try SettingsBackup.makeExport(config: sampleConfig(), appVersion: "1")
    let imported = try SettingsBackup.parse(data)
    #expect(imported["hoverDelay"] as? Double == 0.25)
    #expect(imported["notchPages"] as? [String] == ["nowPlaying", "shelf"])
    #expect(imported["linkDeviceID"] == nil)

    let current: [String: Any] = ["notchEnabled": false, "hoverDelay": 0.15, "notchPages": ["nowPlaying"],
                                  "spotifyClientID": "", "linkDeviceID": "MINE", "linkPeers": [] as [Any]]
    let known: Set<String> = ["notchEnabled", "hoverDelay", "notchPages", "spotifyClientID", "linkDeviceID", "linkPeers"]
    let merged = SettingsBackup.merge(imported: imported, into: current, knownKeys: known)
    #expect(merged["notchEnabled"] as? Bool == true)
    #expect(merged["hoverDelay"] as? Double == 0.25)
    #expect(merged["linkDeviceID"] as? String == "MINE")
    #expect(merged["spotifyClientID"] as? String == "abc123")
    #expect(SettingsBackup.changedKeys(old: current, new: merged) == ["hoverDelay", "notchEnabled", "notchPages", "spotifyClientID"])
    // Importing the same file again changes nothing.
    let again = SettingsBackup.merge(imported: imported, into: merged, knownKeys: known)
    #expect(SettingsBackup.changedKeys(old: merged, new: again).isEmpty)
}

@Test func importNeverWritesSecretsOrUnknownKeys() throws {
    let file: [String: Any] = [
        "format": SettingsBackup.format, "version": 1,
        "settings": ["linkPeers": ["x"], "authToken": "t", "notARealKey": 1, "hoverDelay": 0.3, "keepAwake": NSNull()],
    ]
    let data = try JSONSerialization.data(withJSONObject: file)
    let imported = try SettingsBackup.parse(data)
    #expect(Set(imported.keys) == ["notARealKey", "hoverDelay"])
    let merged = SettingsBackup.merge(imported: imported, into: ["hoverDelay": 0.1, "keepAwake": true],
                                      knownKeys: ["hoverDelay", "keepAwake"])
    #expect(merged["notARealKey"] == nil)
    #expect(merged["keepAwake"] as? Bool == true)
}

@Test func importKeepsAWorkingSpotifyClientID() {
    let merged = SettingsBackup.merge(imported: ["spotifyClientID": "theirs"], into: ["spotifyClientID": "mine"],
                                      knownKeys: ["spotifyClientID"])
    #expect(merged["spotifyClientID"] as? String == "mine")
}

@Test func importRejectsOtherFiles() throws {
    #expect(throws: SettingsBackupError.unreadable) { try SettingsBackup.parse(Data("not json".utf8)) }
    let other = try JSONSerialization.data(withJSONObject: ["format": "something.else", "version": 1, "settings": [:] as [String: Any]])
    #expect(throws: SettingsBackupError.notABackup) { try SettingsBackup.parse(other) }
    let noSettings = try JSONSerialization.data(withJSONObject: ["format": SettingsBackup.format, "version": 1])
    #expect(throws: SettingsBackupError.notABackup) { try SettingsBackup.parse(noSettings) }
    let newer = try JSONSerialization.data(withJSONObject: ["format": SettingsBackup.format, "version": 9, "settings": [:] as [String: Any]])
    #expect(throws: SettingsBackupError.newerVersion(9)) { try SettingsBackup.parse(newer) }
}

@Test func portabilityRules() {
    #expect(SettingsBackup.isPortable("hoverDelay"))
    #expect(SettingsBackup.isPortable("spotifyClientID"))
    #expect(!SettingsBackup.isPortable("spotifyRefreshToken"))
    #expect(!SettingsBackup.isPortable("sessionCookie"))
    #expect(!SettingsBackup.isPortable("linkDeviceID"))
    #expect(!SettingsBackup.isPortable("soundsMigrated"))
    #expect(SettingsBackup.humanize("notchExpandMode") == "Notch expand mode")
}

// MARK: - Page reset

@Test func resetPutsBackOnlyTheGivenKeys() {
    let defaults: [String: Any] = ["hoverDelay": 0.15, "keepAwake": false, "disabledActivities": [] as [String],
                                   "activityDurations": [:] as [String: Any], "notchPages": FeatureToggles.allIslandPages]
    let current: [String: Any] = ["hoverDelay": 0.6, "keepAwake": true, "disabledActivities": ["unlock", "focus"],
                                  "activityDurations": ["hud": 3.0, "focus": 4.0], "notchPages": ["nowPlaying"],
                                  "playerPlacement": ["x": 0.5, "y": 0.5], "spotifyClientID": "id"]
    let out = SettingsReset.apply(keys: ["hoverDelay", "activity:unlock", "duration:hud", "page:shelf",
                                         "playerPlacement", "spotifyClientID"],
                                  current: current, defaults: defaults)
    #expect(out["hoverDelay"] as? Double == 0.15)
    #expect(out["keepAwake"] as? Bool == true)
    #expect(out["disabledActivities"] as? [String] == ["focus"])
    #expect((out["activityDurations"] as? [String: Double]) == ["focus": 4.0])
    #expect(out["notchPages"] as? [String] == ["nowPlaying", "shelf"])
    #expect(out["playerPlacement"] == nil)
    #expect(out["spotifyClientID"] as? String == "id")
}

// MARK: - Presets

private let base = FeatureToggles(notifications: true, calendarPeek: true, lockPlayerLarge: false,
                                  islandPages: ["shelf", "nowPlaying", "timer"],
                                  disabledActivities: ["screenshot", "focus"])

@Test func minimalPresetIsIslandAndNowPlayingOnly() {
    let t = SettingsPreset.minimal.apply(to: base)
    #expect(t.island && t.nowPlaying)
    #expect(!t.notifications && !t.calendarPeek && !t.lockScreen && !t.lockPlayer && !t.systemHUD && !t.liveWaveform)
    #expect(t.islandPages == ["nowPlaying"])
    #expect(Set(t.disabledActivities) == Set(FeatureToggles.managedActivities + ["screenshot"]))
}

@Test func musicLoverPresetFocusesOnPlayback() {
    let t = SettingsPreset.musicLover.apply(to: base)
    #expect(t.nowPlaying && t.lockScreen && t.lockPlayer && t.lockPlayerLarge && t.liveWaveform && t.songPeek)
    #expect(!t.notifications)
    #expect(!t.disabledActivities.contains("volume") && t.disabledActivities.contains("charging"))
}

@Test func everythingPresetTurnsEverythingOn() {
    let t = SettingsPreset.everything.apply(to: base)
    #expect(t.island && t.nowPlaying && t.notifications && t.calendarPeek && t.lockScreen && t.lockPlayer
            && t.systemHUD && t.liveWaveform && t.watching && t.lowPower && t.accessoryAlerts)
    // The info strip is an alternative to the widget row, so even "Everything" leaves it off.
    #expect(!t.infoStrip)
    // Existing page order kept, missing pages appended in order.
    #expect(t.islandPages == ["shelf", "nowPlaying", "timer", "notifications", "calendar", "widgets"])
    // Only switches the welcome manages; others (no Settings switch) are left alone.
    #expect(t.disabledActivities == ["screenshot"])
}

@Test func customPresetKeepsCurrentChoices() {
    #expect(SettingsPreset.custom.apply(to: base) == base)
}

@Test func presetsAreIdempotentAndRecognised() {
    for preset in [SettingsPreset.minimal, .musicLover, .everything] {
        let once = preset.apply(to: base)
        var twice = preset.apply(to: once)
        twice.disabledActivities.sort()
        var sortedOnce = once
        sortedOnce.disabledActivities.sort()
        #expect(twice == sortedOnce)
        #expect(SettingsPreset.matching(once) == preset)
    }
    #expect(SettingsPreset.matching(base) == .custom)
}

@Test func trialOrderDoesNotMatterWhenAppliedToTheSameBase() {
    // The welcome applies each pick to the switches from before any pick.
    let direct = SettingsPreset.musicLover.apply(to: base)
    _ = SettingsPreset.everything.apply(to: base)
    #expect(SettingsPreset.musicLover.apply(to: base) == direct)
}
