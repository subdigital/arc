import ArcMobile
import Fiddlesticks
import SwiftUI

@main
struct ArcMobileApp: App {
    // Four-finger tap (or ⌃⌥⌘F with a keyboard) files a report to the Arc project through Ficklebot.
    @State private var reporter = FiddlesticksReporter(
        configuration: FiddlesticksConfiguration(project: "arc", tracker: .arc(project: "Arc"))
    )

    // A ticket link opened from another app, such as Ficklebot's Activity tab.
    @State private var openedLink: URL?

    var body: some Scene {
        WindowGroup {
            ArcMobileRoot(openedLink: $openedLink)
                .fiddlesticks(reporter)
                // Ficklebot's Pair Another App opens arc://fiddlesticks/pair?…; ticket links go to the root.
                .onOpenURL { url in
                    if !reporter.handleOpenURL(url) { openedLink = url }
                }
        }
    }
}
