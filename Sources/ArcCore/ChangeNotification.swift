import Foundation

/// "The database changed" signal. On macOS it crosses processes: writers other than the app post it
/// after each successful write, and the app listens for it (see design.md §5). On iOS the app is the
/// only writer, so it is posted in-process.
public enum ArcChange {
    public static let notificationName = Notification.Name("com.ficklebits.arc.databaseDidChange")

    /// Set (to anything) to skip the notification, e.g. so test processes do not wake unrelated listeners.
    public static let suppressEnvironmentKey = "ARC_NO_NOTIFY"

    public static func post() {
        if ProcessInfo.processInfo.environment[suppressEnvironmentKey] != nil { return }
        #if os(macOS)
            DistributedNotificationCenter.default().postNotificationName(
                notificationName,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        #else
            NotificationCenter.default.post(name: notificationName, object: nil)
        #endif
    }
}
