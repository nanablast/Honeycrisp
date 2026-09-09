import AppKit
import UserNotifications
import OSLog

@MainActor final class CompletionNotifications: NSObject, UNUserNotificationCenterDelegate {
    nonisolated private static let category = "conversion-complete"
    nonisolated private static let revealAction = "show-in-finder"
    private let center = UNUserNotificationCenter.current()
    private let logger = Logger(subsystem: "com.yokai.Honeycrisp", category: "Notifications")

    func start() {
        center.delegate = self
        let reveal = UNNotificationAction(identifier: Self.revealAction, title: "Show in Finder", options: [.foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.category, actions: [reveal], intentIdentifiers: [])])
    }

    func send(_ record: RecentConversion) async {
        guard !record.outputs.isEmpty else { return }
        do {
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                guard try await center.requestAuthorization(options: [.alert]) else { return }
            } else if settings.authorizationStatus != .authorized && settings.authorizationStatus != .provisional {
                // Recent results remain in the menu bar when notifications are off.
                return
            }
            let content = Self.content(for: record)
            try await center.add(UNNotificationRequest(identifier: record.id.uuidString, content: content, trigger: nil))
        } catch {
            logger.error("Could not post completion notification: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func content(for record: RecentConversion) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Conversion complete"
        content.body = record.outputs.count == 1 ? "Saved \(record.outputs[0].lastPathComponent)." : "Saved \(record.outputs.count) files from \(record.sourceName)."
        content.categoryIdentifier = category
        content.threadIdentifier = "honeycrisp-conversions"
        content.userInfo = ["outputPaths": record.outputs.map(\.path)]
        // No sound, badge, app activation, or custom success window.
        return content
    }

    func openSettings() async {
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert])
        } else if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier || response.actionIdentifier == Self.revealAction {
            let paths = response.notification.request.content.userInfo["outputPaths"] as? [String] ?? []
            let urls = paths.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            Task { @MainActor in
                if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
        }
        completionHandler()
    }
}
