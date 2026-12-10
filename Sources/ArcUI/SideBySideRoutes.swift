/// Splits a navigation path for the side-by-side layout (an unfolded iPhone Duo, or an iPad): the list
/// column shows the routes before the first ticket, and the ticket column shows that ticket and what it pushed.
/// Both columns read and write the one path, so folding or unfolding keeps the same place.
extension [Route] {
    private var firstTicketIndex: Int? {
        firstIndex { if case .ticket = $0 { true } else { false } }
    }

    /// The list column's stack: sidebar scope pages such as sub-ticket lists.
    package var listRoutes: [Route] { Array(prefix(firstTicketIndex ?? count)) }

    /// The ticket column's stack, starting at the open ticket. Empty when no ticket is open.
    package var ticketRoutes: [Route] { Array(suffix(from: firstTicketIndex ?? count)) }

    /// The path after the list column changed its stack. Opening a ticket from the list replaces the
    /// open one; popping or pushing a list page closes it. An unchanged stack keeps the open ticket.
    package func replacingListRoutes(with routes: [Route]) -> [Route] {
        routes == listRoutes ? self : routes
    }

    /// The path after the ticket column changed what it pushed above the open ticket.
    package func replacingTicketStack(with routes: [Route]) -> [Route] {
        guard let index = firstTicketIndex else { return self }
        return Array(self[...index]) + routes
    }
}
