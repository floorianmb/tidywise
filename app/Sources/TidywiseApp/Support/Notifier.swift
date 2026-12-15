import AppKit
import UserNotifications

/// Says so when Tidywise moved files on its own – with the two answers that matter right in the notification:
/// show me where it went, or put it back. Off unless the person turns it on (Settings › General).
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    private weak var state: AppState?
    private static let category = "tidywise.moved"
    private static let categoryMany = "tidywise.moved.many"
    private static let showAction = "show"
    private static let undoAction = "undo"

    /// Notifications need an app bundle – a bare program (tests, `swift run`) has no notification center.
    var available: Bool { Bundle.main.bundleIdentifier != nil && Snapshot.directory == nil }

    func attach(_ state: AppState) {
        guard available, self.state == nil else { return }
        self.state = state
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let show = UNNotificationAction(identifier: Self.showAction, title: "Show in Finder", options: [.foreground])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [
                show, UNNotificationAction(identifier: Self.undoAction, title: "Put back", options: []),
            ], intentIdentifiers: []),
            // Several files in one notification: the button must say that it takes all of them back.
            UNNotificationCategory(identifier: Self.categoryMany, actions: [
                show, UNNotificationAction(identifier: Self.undoAction, title: "Put all back", options: []),
            ], intentIdentifiers: []),
        ])
    }

    /// Asks macOS for permission – the system shows its own dialog the first time. false = not allowed.
    func requestPermission() async -> Bool {
        guard available else { return false }
        return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) ?? false
    }

    func announce(_ files: [FileItem], config: TidywiseConfig) {
        guard available, let first = files.first else { return }
        func topic(_ f: FileItem) -> String { f.isInInbox ? "Inbox" : config.topicName(f.topic) }
        let content = UNMutableNotificationContent()
        if files.count == 1 {
            content.title = "Sorted into \(topic(first))"
            content.body = "\(first.name) – it was in \(first.originName)."
        } else {
            content.title = "\(files.count) files sorted"
            var lines = files.prefix(3).map { "\($0.name) → \(topic($0))" }
            if files.count > 3 { lines.append("and \(files.count - 3) more") }
            content.body = lines.joined(separator: "\n")
        }
        content.categoryIdentifier = files.count == 1 ? Self.category : Self.categoryMany
        content.userInfo = ["files": files.map(\.id)]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    // Show it even while Tidywise itself is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let ids = response.notification.request.content.userInfo["files"] as? [Int] ?? []
        let action = response.actionIdentifier
        await MainActor.run { self.handle(action, ids: ids) }
    }

    private func handle(_ action: String, ids: [Int]) {
        guard let state else { return }
        let files = state.moved.filter { ids.contains($0.id) }
        guard !files.isEmpty else { return }
        if action == Self.undoAction {
            if let busy = state.runningCommand {  // one command at a time – say so instead of doing nothing
                state.result = CommandResult(title: "Put back", output: "Tidywise is still busy (\(busy)). Put the file back from the menu in a moment.", failed: true)
                return
            }
            state.markSeen(Set(ids))
            state.undo(files)
        } else if action == Self.showAction || action == UNNotificationDefaultActionIdentifier {
            state.markSeen(Set(ids))
            NSWorkspace.shared.activateFileViewerSelecting(files.map(\.currentURL))
        }
    }
}
