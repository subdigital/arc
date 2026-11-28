import SwiftUI

struct TrackerSyncSettingsPane: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        Form {
            Section("iCloud Sync") {
                Text("Keep your Arc projects and tickets in sync across your Macs.")
                    .foregroundStyle(.secondary)
                LabeledContent("Status", value: app.trackerSync?.status.rawValue ?? "Off")
                if let session = app.trackerSync {
                    LabeledContent("Environment", value: "Development · Disposable data only")
                    LabeledContent("Tracker", value: session.trackerID.uuidString)
                        .textSelection(.enabled)
                    Text(session.detail)
                        .foregroundStyle(.secondary)
                    if session.canEnroll {
                        Text("Seed on one Mac using synthetic data only. Join on another Mac with the same iCloud account and tracker UUID, using an empty disposable database.")
                            .foregroundStyle(.secondary)
                        HStack {
                            Button("Seed Disposable Tracker") { session.enroll(as: .seed) }
                            Button("Join Disposable Tracker") { session.enroll(as: .joiner) }
                        }
                    }
                    if session.isBound {
                        Button(session.isManuallyPaused ? "Resume Sync" : "Pause Sync") {
                            session.setPaused(!session.isManuallyPaused)
                        }
                        .disabled(session.isChangingPause)
                    }
                    if session.canRetry, !session.canEnroll, !session.isManuallyPaused {
                        Button("Retry") { session.retry() }
                    }
                } else {
                    Text("Sync is not enabled for this database. Only explicitly launched, signed Development builds can opt in a disposable tracker. Production and real-data enrollment are unavailable.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.bgContent)
    }
}
