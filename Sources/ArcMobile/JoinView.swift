#if os(iOS)
    import ArcSync
    import ArcUI
    import SwiftUI

    /// First launch: find the tracker in this iCloud account and download it. iOS never uploads.
    struct JoinView: View {
        let session: TrackerSyncSession
        let onJoined: () -> Void

        var body: some View {
            VStack(spacing: 20) {
                Image(systemName: "icloud.and.arrow.down")
                    .font(.system(size: 44))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
                Text("Join Your Tracker")
                    .font(Theme.titleFont)
                    .foregroundStyle(Theme.textPrimary)
                step
                    .frame(maxWidth: 360)
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.bgContent)
            .navigationTitle("Arc")
            .navigationBarTitleDisplayMode(.inline)
            .task(id: session.enrollmentOption == .productionSetup) {
                if session.enrollmentOption == .productionSetup, session.productionRoute == nil, !session.isSettingUp {
                    session.discoverProduction(for: .download)
                }
            }
            .onChange(of: session.dataSelection?.needsReopen == true) { _, ready in
                if ready { onJoined() }
            }
        }

        @ViewBuilder private var step: some View {
            if session.isSettingUp || session.progress != nil {
                ProgressView {
                    Text(session.progress?.label ?? session.detail)
                        .foregroundStyle(Theme.textSecondary)
                }
                .accessibilityIdentifier("joinProgress")
            } else if let route = session.productionRoute {
                switch route {
                case .download:
                    message(
                        "Arc found your tracker in this iCloud account. Joining downloads a full copy to this iPhone so it works offline."
                    )
                    Button("Join") { session.downloadProductionPeer() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                        .accessibilityIdentifier("join")
                case .upload:
                    message(
                        "There’s no Arc tracker in this iCloud account yet. Turn on iCloud Sync in Arc on your Mac, then check again."
                    )
                    checkAgain
                case .blocked(let reason):
                    message(reason)
                    checkAgain
                case .bound:
                    EmptyView()
                }
            } else {
                message(session.detail)
                if session.enrollmentOption == .productionSetup { checkAgain }
            }
        }

        private func message(_ text: String) -> some View {
            Text(text)
                .font(Theme.rowFont)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("joinMessage")
        }

        private var checkAgain: some View {
            Button("Check Again") { session.discoverProduction(for: .download) }
                .buttonStyle(.glass)
                .accessibilityIdentifier("checkAgain")
        }
    }
#endif
