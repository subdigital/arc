import Foundation
import Testing

@testable import ArcMarkdown

@Suite struct MarkdownLinkerTests {
    private let ticketID = "12345678-1234-1234-1234-123456789ABC"

    private func ticketURL(_ id: String) -> URL { URL(string: "arc://ticket/id/\(id)")! }

    private func links(_ blocks: [MarkdownBlock]) -> [(String, URL)] {
        var found: [(String, URL)] = []
        func visit(_ blocks: [MarkdownBlock]) {
            for block in blocks {
                switch block {
                case .paragraph(let text), .heading(_, let text): found += linkRuns(text)
                case .list(let list):
                    for item in list.items {
                        visit(item.blocks)
                    }
                case .quote(let inner): visit(inner)
                case .table(let table):
                    for cell in table.header + table.rows.flatMap({ $0 }) {
                        found += linkRuns(cell)
                    }
                default: break
                }
            }
        }
        visit(blocks)
        return found
    }

    private func linkRuns(_ text: AttributedString) -> [(String, URL)] {
        text.runs.compactMap { run in run.link.map { (String(text[run.range].characters), $0) } }
    }

    private func linked(_ source: String, known: Set<Int>, urls: Bool = true) -> [(String, URL)] {
        linked(source, identifiers: Set(known.map { "ARC-\($0)" }), urls: urls)
    }

    private func linked(_ source: String, identifiers: Set<String>, urls: Bool = true) -> [(String, URL)] {
        let index = MarkdownTicketIndex(
            idsByIdentifier: Dictionary(uniqueKeysWithValues: identifiers.map { ($0, UUID().uuidString) }))
        return links(MarkdownLinker.link(MarkdownParser.parse(source), tickets: index, detectURLs: urls))
    }

    @Test func importedPrefixesAreLinkedToo() {
        let result = linked("Duplicate of fic-123, not FIC-9 or ARC-1.", identifiers: ["FIC-123", "ARC-1"])
        #expect(result.map(\.0) == ["fic-123", "ARC-1"])
        #expect(
            result.allSatisfy { if case .id = MarkdownLinker.ticketDestination(from: $0.1) { true } else { false } })
    }

    @Test func legacyTicketURLsStillNavigate() {
        let result = linked("[Imported](arc://ticket/fic-7) and [local](arc://ticket/7)", known: [])
        #expect(
            result.map { MarkdownLinker.ticketDestination(from: $0.1) } == [.reference("FIC-7"), .reference("ARC-7")])
        #expect(MarkdownLinker.ticketDestination(from: URL(string: "https://example.com/FIC-1")!) == nil)
    }

    @Test func knownTicketIsLinkedByUUID() {
        let source = "Blocked by ARC-12 until Friday"
        let index = MarkdownTicketIndex(idsByIdentifier: ["ARC-12": ticketID])
        let result = links(MarkdownLinker.link(MarkdownParser.parse(source), tickets: index))
        #expect(result.count == 1)
        #expect(result.first?.0 == "ARC-12")
        #expect(result.first?.1 == ticketURL(ticketID))
        #expect(MarkdownLinker.ticketDestination(from: ticketURL(ticketID)) == .id(ticketID))
    }

    @Test func uuidLinkDisplaysCurrentReferenceWithoutChangingDestination() throws {
        let source = try #require(MarkdownLinker.ticketMarkdownLink(id: ticketID))
        #expect(!source.contains("TEMP-"))
        for identifier in ["TEMP-1", "ARC-42"] {
            let index = MarkdownTicketIndex(idsByIdentifier: [identifier: ticketID])
            let result = links(MarkdownLinker.link(MarkdownParser.parse("See \(source) for details"), tickets: index))
            #expect(result.map(\.0) == [identifier])
            #expect(result.map(\.1) == [ticketURL(ticketID)])
        }
    }

    @Test func rawAndLegacyTemporaryReferencesStayPlainOnEveryDevice() {
        let source = "temp-1 and [TEMP-1](arc://ticket/Temp-1) and [ARC-7](arc://ticket/TEMP-1)"
        let index = MarkdownTicketIndex(idsByIdentifier: ["TEMP-1": ticketID, "ARC-7": UUID().uuidString])
        #expect(links(MarkdownLinker.link(MarkdownParser.parse(source), tickets: index)).isEmpty)
        #expect(MarkdownLinker.ticketDestination(from: URL(string: "arc://ticket/temp-1")!) == nil)
    }

    @Test func caseInsensitiveAndMultiple() {
        let result = linked("arc-3, Arc-4 and ARC-5.", known: [3, 4, 5])
        #expect(result.map(\.0) == ["arc-3", "Arc-4", "ARC-5"])
    }

    @Test func unknownTicketStaysPlain() {
        #expect(linked("See ARC-99", known: [12]).isEmpty)
    }

    @Test func notLinkedInsideCode() {
        #expect(linked("Use `ARC-12` here", known: [12]).isEmpty)
        #expect(linked("```\nARC-12\n```", known: [12]).isEmpty)
        #expect(linked("    ARC-12 indented code", known: [12]).isEmpty)
    }

    @Test func partialMatchesAreIgnored() {
        #expect(linked("XARC-12 and ARC-12x and ARC-", known: [12]).isEmpty)
    }

    @Test func linkedInListsQuotesTablesAndHeadings() {
        let source = "# About ARC-1\n\n- item ARC-1\n\n> quote ARC-1\n\n| h |\n| - |\n| ARC-1 |"
        #expect(linked(source, known: [1]).count == 4)
    }

    @Test func existingLinksAreLeftAlone() {
        let result = linked("[see ARC-12](https://example.com/x) and ARC-12", known: [12])
        #expect(result.count == 2)
        #expect(result[0].1 == URL(string: "https://example.com/x"))
        guard case .id = MarkdownLinker.ticketDestination(from: result[1].1) else {
            Issue.record("Expected a UUID-backed ticket link")
            return
        }
    }

    @Test func bareURLsBecomeLinksWithoutTrailingPunctuation() {
        let result = linked(
            "Visit https://example.com/path?q=1. Also (https://example.com/a_(b)) and http://x.org, ok", known: [])
        #expect(result.map(\.0) == ["https://example.com/path?q=1", "https://example.com/a_(b)", "http://x.org"])
        #expect(linked("see https://example.com", known: [], urls: false).isEmpty)
    }

    @Test func urlContainingTicketIdIsOneLink() {
        let result = linked("https://example.com/ARC-12", known: [12])
        #expect(result.count == 1)
        #expect(result[0].1 == URL(string: "https://example.com/ARC-12"))
    }
}
