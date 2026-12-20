#if os(iOS)
    import ArcSync
    import ArcUI
    import SwiftUI

    /// Settings › Sync: state, details, pause and retry (task 4.4, first slice).
    struct SyncSettingsSheet: View {
        @Environment(AppModel.self) private var app
        @Environment(\.dismiss) private var dismiss

        var body: some View {
            NavigationStack {
                Form {
                    if let session = app.trackerSync {
                        Section("iCloud Sync") {
                            LabeledContent("Status") {
                                HStack(spacing: 6) {
                                    SyncStatusBadge(session: session)
                                    Text(session.status.displayName)
                                }
                            }
                            if let progress = session.progress {
                                Text(progress.label).foregroundStyle(Theme.textSecondary)
                            }
                            Text(session.detail)
                                .font(Theme.metaFont)
                                .foregroundStyle(Theme.textSecondary)
                                .accessibilityIdentifier("sync.detail")
                        }
                        if session.isBound {
                            Section {
                                Toggle(
                                    "Pause Sync",
                                    isOn: Binding(
                                        get: { session.isManuallyPaused },
                                        set: { session.setPaused($0) }
                                    )
                                )
                                .disabled(session.isChangingPause)
                                if session.canRetry {
                                    Button("Sync Now") { session.retry() }
                                }
                            } footer: {
                                Text("While paused, changes stay on this iPhone and upload when you resume.")
                            }
                        }
                    } else {
                        Text("iCloud sync isn’t available in this build.")
                    }
                    Section {
                        Text("To report a problem, tap the screen with four fingers.")
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .navigationTitle("Sync")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }

    extension TrackerSyncSession.Status {
        var displayName: String {
            switch self {
            case .active: "Up to Date"
            case .paused: "Paused"
            case .attention: "Needs Attention"
            case .off: "Off"
            }
        }
    }
#endif
