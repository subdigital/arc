import ArcCore
import Foundation

/// Orders quick-search results: ticket-number matches, then title matches, then description-only matches.
package enum TicketSearchRanking {
    package enum Match: Int, Comparable, Sendable {
        case identifier, title, description

        package static func < (lhs: Match, rhs: Match) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    package struct Result: Identifiable, Sendable {
        package var summary: TicketSummary
        package var match: Match
        /// A one-line excerpt around the match, for description-only matches.
        package var snippet: String?

        package var id: String { summary.id }
    }

    /// Ranks results; within a rank the incoming order (status, then manual order) is kept.
    package static func rank(_ summaries: [TicketSummary], for text: String) -> [Result] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let classified = summaries.enumerated().map { index, summary in
            (index: index, result: classify(summary, query: query))
        }
        return
            classified
            .sorted { lhs, rhs in
                lhs.result.match == rhs.result.match ? lhs.index < rhs.index : lhs.result.match < rhs.result.match
            }
            .map(\.result)
    }

    private static func classify(_ summary: TicketSummary, query: String) -> Result {
        let ticket = summary.ticket
        guard !query.isEmpty else { return Result(summary: summary, match: .title) }
        let identifier = ticket.identifier.lowercased()
        let lowered = query.lowercased()
        // "ARC-12", "arc-12" and a bare "12" all name ARC-12 exactly; ARC-120 is only a partial hit.
        if identifier == lowered || identifier.hasSuffix("-" + lowered) {
            return Result(summary: summary, match: .identifier)
        }
        if ticket.title.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
            return Result(summary: summary, match: .title)
        }
        if let snippet = snippet(of: ticket.description, around: query) {
            return Result(summary: summary, match: .description, snippet: snippet)
        }
        // Partial identifier hits (e.g. "12" in ARC-120) rank with titles.
        return Result(summary: summary, match: .title)
    }

    /// The text around the first match of `query`, on one line, trimmed to roughly `width` characters.
    package static func snippet(of text: String, around query: String, width: Int = 90) -> String? {
        guard let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let lead = max(0, (width - query.count) / 3)
        let start = text.index(range.lowerBound, offsetBy: -lead, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(start, offsetBy: width, limitedBy: text.endIndex) ?? text.endIndex
        let excerpt = text[start..<end]
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + excerpt + (end < text.endIndex ? "…" : "")
    }
}
