import SwiftUI
import Testing

@testable import ArcUI

@MainActor
@Suite struct TicketNumberTests {
    @Test func staysOnOneLineInANarrowContainer() {
        let view = TicketNumber("ARC-273")
        let singleLine = ImageRenderer(content: view).cgImage?.height ?? 0
        let squeezed = ImageRenderer(content: view.frame(width: 10)).cgImage?.height ?? 0
        #expect(singleLine > 0)
        #expect(squeezed == singleLine)
    }
}
