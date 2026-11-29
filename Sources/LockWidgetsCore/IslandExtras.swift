import Foundation

// MARK: - Accessory battery alerts

/// Decides when a Bluetooth accessory's battery deserves an island alert: once when it drops to
/// each threshold (20 %, then 10 %) per discharge. A threshold re-arms only once the device has
/// charged back above it plus `hysteresis`, so a level wobbling around 20 % can't alert twice.
public struct BatteryAlertTracker: Sendable {
    /// Highest first (20, 10).
    public let thresholds: [Int]
    public let hysteresis: Int
    /// Thresholds already alerted for, per device id.
    private var alerted: [String: Set<Int>] = [:]

    public init(thresholds: [Int] = [20, 10], hysteresis: Int = 5) {
        self.thresholds = thresholds.sorted(by: >)
        self.hysteresis = hysteresis
    }

    /// Updates the re-arm state for one reading and returns the threshold to alert for (the lowest
    /// one reached that hasn't alerted yet), or nil. Doesn't mark it: call `markAlerted` once the
    /// alert was actually shown, so an alert that couldn't be shown is offered again next reading.
    public mutating func check(id: String, level: Int, isCharging: Bool) -> Int? {
        // 0 % is what some devices report for "unknown" while connecting; never alert on it.
        guard level > 0 else { return nil }
        if var done = alerted[id] {
            done = done.filter { level <= $0 + hysteresis }
            alerted[id] = done.isEmpty ? nil : done
        }
        guard !isCharging else { return nil }
        let done = alerted[id] ?? []
        return thresholds.filter { level <= $0 && !done.contains($0) }.min()
    }

    /// Records that `threshold` (and every higher one) has alerted for this discharge.
    public mutating func markAlerted(id: String, threshold: Int) {
        alerted[id, default: []].formUnion(thresholds.filter { $0 >= threshold })
    }

    public func hasAlerted(id: String, threshold: Int) -> Bool {
        alerted[id]?.contains(threshold) == true
    }
}

// MARK: - Edge progress

/// What the thin progress line on the island's edge is showing.
public enum EdgeProgressSource: String, Sendable, Equatable {
    case timer, meeting, charging
}

public enum EdgeProgress {
    /// The one source to show, by priority (timer > meeting in progress > charging toward the
    /// limit), and how far along it is (0...1). Nil when nothing is active.
    /// - timer: seconds elapsed and the timer's total length.
    /// - meeting: the current event's start and end.
    /// - charging: battery level and charge limit, only while actually charging.
    public static func pick(timer: (remaining: TimeInterval, total: TimeInterval)?,
                            meeting: (start: Date, end: Date)?,
                            charging: (level: Int, limit: Int)?,
                            now: Date) -> (source: EdgeProgressSource, fraction: Double)? {
        if let timer, timer.total > 0, timer.remaining > 0 {
            return (.timer, clamp(1 - timer.remaining / timer.total))
        }
        if let meeting, meeting.end > meeting.start, meeting.start <= now, now < meeting.end {
            return (.meeting, clamp(now.timeIntervalSince(meeting.start) / meeting.end.timeIntervalSince(meeting.start)))
        }
        if let charging {
            let limit = min(100, max(1, charging.limit))
            if charging.level < limit { return (.charging, clamp(Double(charging.level) / Double(limit))) }
        }
        return nil
    }

    static func clamp(_ x: Double) -> Double { min(1, max(0, x.isFinite ? x : 0)) }
}

// MARK: - Screenshots

public enum ScreenshotFiles {
    /// The folder screenshots are saved to, from `defaults read com.apple.screencapture location`
    /// (may start with "~", may be missing or empty → the Desktop).
    public static func folder(fromDefault raw: String?, home: URL) -> URL {
        let desktop = home.appendingPathComponent("Desktop", isDirectory: true)
        guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return desktop }
        if path == "~" { return home }
        if path.hasPrefix("~/") { path = home.path + "/" + path.dropFirst(2) }
        guard path.hasPrefix("/") else { return desktop }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    /// While macOS writes a screenshot it is a hidden ".Screenshot …" file that is renamed when
    /// finished; only the finished, visible file counts.
    public static func isFinalized(name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".")
    }
}
