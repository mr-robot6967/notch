import AppKit
import UserNotifications

/// One macOS notification per new version found by the Updater's own checks (no extra polling).
/// Clicking it opens Settings › General, where the notes and Update Now are; it never installs.
final class UpdateNotifier: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = UpdateNotifier()
    static let notifiedKey = "notifiedUpdateVersion"
    private static let category = "notch.update"

    /// UNUserNotificationCenter needs a real app bundle (a bare `swift run` binary would crash).
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }

    func install() {
        guard let center else { return }
        center.delegate = self
        // Once that version (or a later one) is installed, its "is available" banner is stale.
        if let notified = UserDefaults.standard.string(forKey: Self.notifiedKey),
           let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !Updater.isNewer(notified, than: current) {
            center.removeDeliveredNotifications(withIdentifiers: ["notch.update.\(notified)"])
        }
    }

    func notifyIfNeeded(version: String) {
        guard let center else { return }
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: Self.notifiedKey) != version else { return }
        defaults.set(version, forKey: Self.notifiedKey)
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return } // denied: stay quiet; Settings and the menu still show it
            let content = UNMutableNotificationContent()
            content.title = "Notch \(version) is available"
            content.body = "See what's new and update in one click."
            content.sound = .default
            content.categoryIdentifier = Self.category
            let request = UNNotificationRequest(identifier: "notch.update.\(version)", content: content, trigger: nil)
            center.add(request) { _ in }
        }
    }

    private static let linkCategory = "notch.link.pairing"
    private static let linkID = "notch.link.pairing"

    /// Notch Link: a check number is waiting in Settings (the app never steals focus for it).
    func notifyLinkPairing(peerName: String) {
        guard let center else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "Pair with \(peerName)?"
            content.body = "Compare the number in Notch Settings with the other Mac."
            content.sound = .default
            content.categoryIdentifier = Self.linkCategory
            center.add(UNNotificationRequest(identifier: Self.linkID, content: content, trigger: nil)) { _ in }
        }
    }

    func removeLinkPairingNotice() {
        center?.removeDeliveredNotifications(withIdentifiers: [Self.linkID])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let category = response.notification.request.content.categoryIdentifier
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier, category == Self.category || category == Self.linkCategory {
            // Clicked by the user: opening Settings here is their choice.
            let page = category == Self.linkCategory ? "link" : "general"
            DispatchQueue.main.async {
                MainActor.assumeIsolated { AppActions.shared.openSettingsPage(page) }
            }
        }
        completionHandler()
    }
}
