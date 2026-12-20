#if os(iOS)
    import ArcMarkdown
    import ArcSync
    import ArcUI
    import SwiftUI

    /// The iOS app's root view. The Xcode project is a thin shell around it (design.md §3).
    public struct ArcMobileRoot: View {
        @State private var launch = MobileLaunch()
        /// A link opened from outside the app. A ticket link opens that ticket once
        /// the tracker is ready; anything else is dropped.
        @Binding private var openedLink: URL?

        public init(openedLink: Binding<URL?> = .constant(nil)) {
            _openedLink = openedLink
        }

        public var body: some View {
            Group {
                switch launch.phase {
                case .starting:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.bgContent)
                case .unavailable(let reason):
                    ContentUnavailableView(
                        "iCloud Unavailable", systemImage: "exclamationmark.icloud", description: Text(reason)
                    )
                    .background(Theme.bgContent)
                case .joining(let session):
                    NavigationStack {
                        JoinView(session: session) { launch.openJoinedTracker() }
                    }
                case .ready(let app):
                    MobileShell(app: app)
                        .task(id: openedLink) { await openLink(in: app) }
                }
            }
            .tint(Theme.accent)
            .preferredColorScheme(.dark)
            .task { launch.start() }
        }

        private func openLink(in app: AppModel) async {
            guard let url = openedLink else { return }
            openedLink = nil
            guard let destination = MarkdownLinker.ticketDestination(from: url) else { return }
            await app.open(ticketLink: destination)
        }
    }

    #Preview {
        ArcMobileRoot()
    }
#endif
