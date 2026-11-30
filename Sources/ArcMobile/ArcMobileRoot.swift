#if os(iOS)
import ArcSync
import ArcUI
import SwiftUI

/// The iOS app's root view. The Xcode project is a thin shell around it (design.md §3).
public struct ArcMobileRoot: View {
    @State private var launch = MobileLaunch()

    public init() {}

    public var body: some View {
        NavigationStack {
            switch launch.phase {
            case .starting:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.bgContent)
            case .unavailable(let reason):
                ContentUnavailableView("iCloud Unavailable", systemImage: "exclamationmark.icloud", description: Text(reason))
                    .background(Theme.bgContent)
            case .joining(let session):
                JoinView(session: session) { launch.openJoinedTracker() }
            case .ready(let app):
                TrackerHomeView(app: app).environment(app)
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .task { launch.start() }
    }
}

#Preview {
    ArcMobileRoot()
}
#endif
