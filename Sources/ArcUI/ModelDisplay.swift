import ArcCore
import Foundation
import SwiftUI

extension TicketStatus {
    /// The status's color, shared by its glyph and its menu symbol.
    package var color: Color {
        switch self {
        case .backlog, .todo, .canceled: Theme.textSecondary
        case .inProgress: Theme.yellow
        case .inReview: Theme.green
        case .done: Theme.accent
        }
    }

    /// SF Symbol approximations for places (menus) that cannot show the custom glyphs.
    package var menuSymbol: String {
        switch self {
        case .backlog: "circle.dashed"
        case .todo: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .inReview: "circle.inset.filled"
        case .done: "checkmark.circle.fill"
        case .canceled: "xmark.circle.fill"
        }
    }
}

extension TicketPriority {
    package var menuSymbol: String {
        switch self {
        case .urgent: "exclamationmark.square.fill"
        case .high: "cellularbars"
        case .medium: "cellularbars"
        case .low: "cellularbars"
        case .none: "minus"
        }
    }

    /// Display order in menus: None first, then Urgent → Low.
    package static let menuOrder: [TicketPriority] = [.none, .urgent, .high, .medium, .low]
}

extension Date {
    /// "Oct 19" style for list rows.
    package var shortDate: String { formatted(.dateTime.month(.abbreviated).day()) }
}

extension Array {
    package subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
