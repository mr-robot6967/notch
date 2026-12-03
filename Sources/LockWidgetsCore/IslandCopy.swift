import Foundation

// MARK: - Relative ages

/// Short ages for notification rows: "now", then the system's abbreviated units ("5m", "2h", "3d"
/// in English), so they follow the user's language.
public enum RelativeAge {
    public static func short(_ seconds: TimeInterval, locale: Locale = .current) -> String {
        let s = max(0, seconds)
        if s < 60 { return "now" }
        let unit: NSCalendar.Unit = s < 3600 ? .minute : (s < 86400 ? .hour : .day)
        let rounded: TimeInterval = s < 3600 ? (s / 60).rounded(.down) * 60
            : s < 86400 ? (s / 3600).rounded(.down) * 3600 : (s / 86400).rounded(.down) * 86400
        let formatter = DateComponentsFormatter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = locale
        formatter.calendar = calendar
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = unit
        formatter.maximumUnitCount = 1
        return formatter.string(from: rounded) ?? "now"
    }
}

// MARK: - Shelf

/// The shelf keeps copies of dropped text and images in its own cache folder; clearing the shelf
/// deletes those copies (the user's own files are only removed from the list).
public enum ShelfCache {
    /// True for a file Notch created in `cacheDir` (deleted when it leaves the shelf).
    public static func isCached(_ path: String, cacheDir: String) -> Bool {
        let dir = (cacheDir as NSString).standardizingPath
        return (path as NSString).standardizingPath.hasPrefix(dir + "/")
    }

    /// Clearing needs a confirmation only when it would delete something (a cached copy).
    public static func clearNeedsConfirmation(items: [String], cacheDir: String) -> Bool {
        items.contains { isCached($0, cacheDir: cacheDir) }
    }
}

// MARK: - Copy style

/// Apple's title-style capitalisation, used to check button and menu titles.
public enum TitleCase {
    /// Short words that stay lowercase inside a title (unless first or last).
    static let minorWords: Set<String> = ["a", "an", "and", "as", "at", "but", "by", "for", "from", "in", "into",
                                          "nor", "of", "on", "or", "the", "to", "up", "via", "with"]

    /// True when every word that should be capitalised is (numbers, symbols and "…" are ignored).
    public static func isTitleCase(_ title: String) -> Bool {
        let words = title.replacingOccurrences(of: "…", with: "")
            .split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
        for (index, word) in words.enumerated() {
            guard let first = word.first, first.isLetter else { continue }
            let isEdge = index == 0 || index == words.count - 1
            if !isEdge && minorWords.contains(word.lowercased()) { continue }
            if first.isLowercase { return false }
        }
        return true
    }
}
