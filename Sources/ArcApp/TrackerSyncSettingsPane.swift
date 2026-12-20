import AppKit
import ArcSync
import ArcUI
import SwiftUI

struct TrackerSyncSettingsPane: View {
    @Environment(AppModel.self) private var app
    @State private var showingSetup = false

    var body: some View {
        Form {
            Section("iCloud Sync") {
                LabeledContent("Status", value: app.trackerSync?.status.rawValue ?? "Off")
                if let session = app.trackerSync {
                    if !session.isProduction {
                        LabeledContent("Environment", value: "Development · Disposable data only")
                        if let id = session.trackerID {
                            LabeledContent("Tracker", value: id.uuidString).textSelection(.enabled)
                        }
                    }
                    TrackerSyncActivityView(session: session)
                    enrollmentControls(for: session)
                    if session.isBound {
                        Button(session.isManuallyPaused ? "Resume Sync" : "Pause Sync") {
                            session.setPaused(!session.isManuallyPaused)
                        }
                        .disabled(session.isChangingPause)
                    }
                    if session.canRetry, !session.canEnroll, !session.isManuallyPaused {
                        Button("Retry Sync") { session.retry() }
                    }
                } else {
                    Text("iCloud Sync isn’t available in this launch. You can still use Arc data on this Mac.")
                        .foregroundStyle(.secondary)
                }
            }
            if let selection = app.trackerSync?.dataSelection {
                dataSelectionControls(selection)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(Theme.bgContent)
        .sheet(
            isPresented: $showingSetup,
            onDismiss: { app.trackerSync?.cancelProductionSetup() },
            content: {
                if let session = app.trackerSync { TrackerSyncSetupSheet(session: session) }
            }
        )
    }

    @ViewBuilder private func enrollmentControls(for session: TrackerSyncSession) -> some View {
        switch session.enrollmentOption {
        case .development:
            Text(
                "Seed on one Mac using synthetic data only. Join on another Mac with the same iCloud account and tracker UUID, using an empty disposable database."
            )
            .foregroundStyle(.secondary)
            HStack {
                Button("Seed Disposable Tracker") { session.enroll(as: .seed) }
                Button("Join Disposable Tracker") { session.enroll(as: .joiner) }
            }
        case .productionSetup:
            if session.dataSelection?.hasPeer != true {
                Button("Set Up iCloud Sync…") { showingSetup = true }
            }
        case nil:
            EmptyView()
        }
    }

    private func dataSelectionControls(_ selection: TrackerSyncDataSelection) -> some View {
        Section("Arc Data") {
            LabeledContent("Open Now", value: selection.current.title)
            if let warning = selection.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
                Button("Keep Using This Mac’s Arc Data") { selection.select(.local) }
            }
            if selection.needsReopen {
                let instruction =
                    selection.next == .iCloud
                    ? "Quit and reopen Arc to use your iCloud data. This Mac’s Arc data will stay as it is."
                    : "Quit and reopen Arc to use this Mac’s Arc data. Your separate iCloud data will stay as it is."
                Text(instruction).foregroundStyle(.secondary)
                HStack {
                    Button("Quit Arc") { NSApp.terminate(nil) }
                    Button("Keep Using \(selection.current.title)") { selection.select(selection.current) }
                }
            } else if selection.hasPeer {
                let other: TrackerSyncDataSelection.Source = selection.current == .local ? .iCloud : .local
                Text("You can choose which data Arc opens next time. Arc keeps both copies separate.")
                    .foregroundStyle(.secondary)
                Button("Use \(other.title) on Reopen") { selection.select(other) }
            }
        }
    }
}

private struct TrackerSyncSetupSheet: View {
    let session: TrackerSyncSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Up iCloud Sync").font(.headline)
            setupStep
            HStack {
                Spacer()
                Button(session.dataSelection?.needsReopen == true ? "Done" : "Cancel") {
                    session.cancelProductionSetup()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 460)
        .onChange(of: session.isBound) { _, bound in if bound { dismiss() } }
    }

    @ViewBuilder private var setupStep: some View {
        if session.dataSelection?.needsReopen == true {
            Text(
                "Quit and reopen Arc to start downloading your iCloud data. Your current Arc data won’t be replaced or combined with it."
            )
        } else if session.isSettingUp {
            TrackerSyncActivityView(session: session)
        } else if let confirmation = session.uploadConfirmation {
            Text(
                "Arc saved and checked a backup of this Mac’s Arc data and attached files. Nothing has been uploaded yet."
            )
            Text("Upload this Mac’s Arc data to your iCloud account and keep it in sync?")
            HStack {
                Button("Show Backup in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([confirmation.backup.directory])
                }
                Button("Confirm First Upload") { session.confirmProductionUpload() }
                    .buttonStyle(.borderedProminent)
            }
        } else if let route = session.productionRoute {
            switch route {
            case .upload:
                if session.setupChoice == .download {
                    Text(
                        "No finished copy of Arc data was found in your iCloud account. Start on the Mac that has the data you want to sync."
                    )
                    Button("Sync this Mac’s Arc data") { session.prepareProductionUpload() }
                } else {
                    Text(
                        "There’s no Arc data to get from iCloud yet. Arc will make and check a backup on this Mac before asking you to upload."
                    )
                    Button("Make Backup") { session.prepareProductionUpload() }
                }
            case .download:
                Text("Arc found a finished copy of your Arc data in this iCloud account.")
                if session.dataSelection != nil {
                    Text(
                        "Arc will download to a separate copy when you reopen it. It won’t replace or combine the data already on this Mac."
                    )
                    Button("Download and Use iCloud Data on Reopen") { session.downloadProductionPeer() }
                        .buttonStyle(.borderedProminent)
                } else {
                    Text("Open Arc normally to use this iCloud data separately.")
                }
            case .blocked(let reason):
                Text(reason)
                checkAgain
            case .bound:
                EmptyView()
            }
        } else if session.setupChoice != nil {
            TrackerSyncActivityView(session: session)
            checkAgain
        } else {
            Text(
                "Choose what you want to do. Arc will first check what’s in your iCloud account without moving any data."
            )
            Button("Sync this Mac’s Arc data") { session.discoverProduction(for: .upload) }
            if session.dataSelection != nil {
                Button("Get my Arc data from iCloud") { session.discoverProduction(for: .download) }
            }
        }
    }

    private var checkAgain: some View {
        Button("Check Again") {
            if let choice = session.setupChoice { session.discoverProduction(for: choice) }
        }
    }
}

private struct TrackerSyncActivityView: View {
    let session: TrackerSyncSession

    var body: some View {
        if let phase = session.progress {
            if case .working(.uploadingSeed(let acknowledged, let total)) = phase {
                let count = "\(acknowledged) of \(total) records uploaded"
                ProgressView(value: Double(acknowledged), total: Double(total)) {
                    Text(phase.label)
                } currentValueLabel: {
                    Text(count)
                }
                .accessibilityValue(Text(count))
            } else {
                HStack {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(phase.label)
                }
                .accessibilityElement(children: .combine)
            }
        } else {
            Text(session.detail).foregroundStyle(.secondary)
        }
    }
}
