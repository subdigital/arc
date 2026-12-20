#if os(iOS)
    import ArcSync
    import ArcUI
    import SwiftUI

    /// Toolbar indicator for the sync session (task 4.4 adds the full Sync screen).
    struct SyncStatusBadge: View {
        let session: TrackerSyncSession

        var body: some View {
            Group {
                if session.progress != nil {
                    ProgressView()
                } else {
                    Image(systemName: symbol).foregroundStyle(color)
                }
            }
            .accessibilityLabel(Text("Sync: \(session.status.rawValue)"))
            .accessibilityHint(Text(session.detail))
            .accessibilityIdentifier("syncStatus")
        }

        private var symbol: String {
            switch session.status {
            case .active: "checkmark.icloud"
            case .paused: "icloud.slash"
            case .attention: "exclamationmark.icloud"
            case .off: "icloud"
            }
        }

        private var color: Color {
            switch session.status {
            case .active: Theme.textSecondary
            case .paused: Theme.textTertiary
            case .attention: Theme.urgent
            case .off: Theme.textTertiary
            }
        }
    }
#endif
