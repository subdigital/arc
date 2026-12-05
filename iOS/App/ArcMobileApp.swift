import ArcMobile
import Fiddlesticks
import SwiftUI

@main
struct ArcMobileApp: App {
    // Four-finger tap (or ⌃⌥⌘F with a keyboard) files a report to the Arc project through Ficklebot.
    @State private var reporter = FiddlesticksReporter(
        configuration: FiddlesticksConfiguration(project: "arc", tracker: .arc(project: "Arc"))
    )

    var body: some Scene {
        WindowGroup {
            ArcMobileRoot()
                .fiddlesticks(reporter)
                // Ficklebot's Pair Another App opens arc://fiddlesticks/pair?…; nothing else arrives here yet.
                .onOpenURL { url in _ = reporter.handleOpenURL(url) }
        }
    }
}
