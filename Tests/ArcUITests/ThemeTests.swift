import ArcMarkdown
import SwiftUI
import Testing

@testable import ArcUI

@Suite struct ThemeTests {
    @Test func markdownStyleUsesTheSharedColorTokens() {
        let style = Theme.markdownStyle
        #expect(style.text == Theme.textPrimary)
        #expect(style.secondaryText == Theme.textSecondary)
        #expect(style.accent == Theme.accent)
        #expect(style.border == Theme.border)
        #expect(style.codeBackground == Theme.bgElevated)
    }

    @Test func rowsMeetThePlatformMinimumHeight() {
        #if os(macOS)
            #expect(Theme.rowHeight == 32)
        #else
            #expect(Theme.rowHeight >= 44)
        #endif
    }
}
