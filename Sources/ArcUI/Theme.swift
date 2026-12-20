import ArcCore
import ArcMarkdown
import SwiftUI

#if os(iOS)
    import UIKit
#endif

extension Color {
    package init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }

    /// Parses `#RRGGBB`; falls back to the accent color for anything else.
    package init(hexString: String) {
        let digits = hexString.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        self.init(hex: UInt32(digits, radix: 16) ?? 0x5E6AD2)
    }
}

/// Color and font tokens (design.md §7). Everything visual goes through here.
package enum Theme {
    package static let bgSidebar = Color(hex: 0x0E0E10)
    package static let bgContent = Color(hex: 0x121214)
    package static let bgElevated = Color(hex: 0x1A1A1E)
    package static let bgHover = Color(hex: 0x1F1F24)
    package static let bgSelected = Color(hex: 0x26262C)
    package static let border = Color(hex: 0x26262B)
    package static let textPrimary = Color(hex: 0xE6E6EA)
    package static let textSecondary = Color(hex: 0x8A8F98)
    package static let textTertiary = Color(hex: 0x5C6068)
    package static let accent = Color(hex: 0x5E6AD2)
    package static let yellow = Color(hex: 0xF2C94C)
    package static let green = Color(hex: 0x4CB782)
    package static let urgent = Color(hex: 0xF2994A)

    #if os(macOS)
        // Dense desktop sizes (app-appearance: Dense typography).
        package static let rowFont = Font.system(size: 13)
        package static let metaFont = Font.system(size: 12)
        package static let headerFont = Font.system(size: 12, weight: .medium)
        package static let titleFont = Font.system(size: 22, weight: .semibold)

        package static let rowHeight: CGFloat = 32
    #else
        // Dynamic Type styles, so text follows the user's size setting (ios-appearance).
        package static let rowFont = Font.body
        package static let metaFont = Font.subheadline
        package static let headerFont = Font.footnote.weight(.semibold)
        package static let titleFont = Font.title2.weight(.semibold)

        /// The smallest touch target iOS allows for a row.
        package static let rowHeight: CGFloat = 44
    #endif

    package static var markdownStyle: MarkdownStyle {
        var style = MarkdownStyle()
        style.text = textPrimary
        style.secondaryText = textSecondary
        style.accent = accent
        style.border = border
        style.codeBackground = bgElevated
        #if os(iOS)
            let metrics = UIFontMetrics(forTextStyle: .body)
            style.bodySize = metrics.scaledValue(for: 17)
            style.codeSize = metrics.scaledValue(for: 15)
            style.headingSizes = [28, 22, 20, 18, 17, 17].map { metrics.scaledValue(for: $0) }
            style.blockSpacing = 12
        #endif
        return style
    }

    /// Palette for highlighted code on `bgElevated`.
    package static var syntaxPalette: SyntaxPalette { SyntaxPalette() }
}

extension TicketStatus {
    /// List order (Linear-style): active work first.
    package static let listOrder: [TicketStatus] = [.inProgress, .inReview, .todo, .backlog, .done, .canceled]

    /// Board columns, in workflow order.
    package static let boardOrder: [TicketStatus] = [.backlog, .todo, .inProgress, .inReview, .done, .canceled]
}
