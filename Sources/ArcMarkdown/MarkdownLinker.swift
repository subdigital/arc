import Foundation

/// The live ticket identities and display keys available to the Markdown renderer.
public struct MarkdownTicketIndex: Sendable {
    let idsByIdentifier: [String: String]
    let identifiersByID: [String: String]

    public init(idsByIdentifier: [String: String] = [:], identifiersByID: [String: String]? = nil) {
        self.idsByIdentifier = idsByIdentifier
        self.identifiersByID =
            identifiersByID ?? Dictionary(uniqueKeysWithValues: idsByIdentifier.map { ($0.value, $0.key) })
    }
}

/// Resolves internal Markdown destinations and autolinks portable ticket references and bare URLs.
public enum MarkdownLinker {
    public enum TicketDestination: Equatable, Sendable {
        case id(String)
        case reference(String)
    }

    private static let ticketScheme = "arc"
    private static let ticketHost = "ticket"
    private static let ticketPattern = try! NSRegularExpression(pattern: #"\b[A-Za-z][A-Za-z0-9]*-[0-9]+\b"#)
    private static let urlPattern = try! NSRegularExpression(
        pattern: #"https?://[^\s<>]+"#, options: [.caseInsensitive])

    public static func isTicketURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == ticketScheme && url.host?.lowercased() == ticketHost
    }

    /// Older key-based and numeric links still open, except TEMP keys whose origin cannot be known.
    public static func ticketDestination(from url: URL) -> TicketDestination? {
        guard isTicketURL(url) else { return nil }
        let components = url.pathComponents
        if components.count == 3, components[1] == "id", UUID(uuidString: components[2]) != nil {
            return .id(components[2])
        }
        guard components.count == 2 else { return nil }
        let identifier = components[1].uppercased()
        if let number = Int(identifier), number > 0 { return .reference("ARC-\(number)") }
        guard !isTemporary(identifier),
            ticketPattern.firstMatch(in: identifier, range: NSRange(identifier.startIndex..., in: identifier))?.range
                .length == identifier.utf16.count
        else { return nil }
        return .reference(identifier)
    }

    /// A neutral fallback label keeps device-local TEMP aliases out of the copied Markdown.
    public static func ticketMarkdownLink(id: String) -> String? {
        ticketURL(id: id).map { "[Ticket](\($0.absoluteString))" }
    }

    private static func ticketURL(id: String) -> URL? {
        guard UUID(uuidString: id) != nil else { return nil }
        return URL(string: "\(ticketScheme)://\(ticketHost)/id/\(id)")
    }

    private static func isTemporary(_ identifier: String) -> Bool { identifier.hasPrefix("TEMP-") }

    public static func link(_ blocks: [MarkdownBlock], tickets: MarkdownTicketIndex, detectURLs: Bool = true)
        -> [MarkdownBlock]
    {
        blocks.map { link($0, tickets, detectURLs) }
    }

    private static func link(_ text: AttributedString, tickets: MarkdownTicketIndex, detectURLs: Bool)
        -> AttributedString
    {
        var result = AttributedString()
        for (url, range) in text.runs[\.link] {
            var piece = AttributedString(text[range])
            if let url, isTicketURL(url) {
                switch ticketDestination(from: url) {
                case .id(let id):
                    if let identifier = tickets.identifiersByID[id] {
                        piece = AttributedString(identifier)
                        piece.link = url
                    }
                case .reference:
                    break
                case nil:
                    piece.link = nil
                }
            } else if url == nil {
                piece = autoLink(piece, tickets: tickets, detectURLs: detectURLs)
            }
            result.append(piece)
        }
        return result
    }

    private static func autoLink(_ text: AttributedString, tickets: MarkdownTicketIndex, detectURLs: Bool)
        -> AttributedString
    {
        var result = text
        for run in text.runs {
            guard !(run.inlinePresentationIntent ?? []).contains(.code) else { continue }
            let plain = String(text[run.range].characters)
            var matches: [(range: NSRange, url: URL)] = []

            if detectURLs {
                for match in urlPattern.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                    let trimmed = trimmedURLRange(match.range, in: plain)
                    if let url = URL(string: (plain as NSString).substring(with: trimmed)) {
                        matches.append((trimmed, url))
                    }
                }
            }
            for match in ticketPattern.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                let identifier = (plain as NSString).substring(with: match.range).uppercased()
                guard !isTemporary(identifier), let id = tickets.idsByIdentifier[identifier],
                    !matches.contains(where: { NSIntersectionRange($0.range, match.range).length > 0 })
                else { continue }
                // Preserve render-time links for old records without a UUID.
                if let url = ticketURL(id: id) ?? URL(string: "\(ticketScheme)://\(ticketHost)/\(identifier)") {
                    matches.append((match.range, url))
                }
            }

            for (nsRange, url) in matches {
                guard let range = Range(nsRange, in: plain) else { continue }
                let lower = result.index(
                    run.range.lowerBound,
                    offsetByCharacters: plain.distance(from: plain.startIndex, to: range.lowerBound))
                let upper = result.index(
                    lower, offsetByCharacters: plain.distance(from: range.lowerBound, to: range.upperBound))
                result[lower..<upper].link = url
            }
        }
        return result
    }

    /// Drops trailing punctuation (and an unmatched `)`) that belongs to the sentence, not the URL.
    private static func trimmedURLRange(_ range: NSRange, in text: String) -> NSRange {
        let string = text as NSString
        var length = range.length
        while length > 0 {
            let last = string.character(at: range.location + length - 1)
            guard let scalar = Unicode.Scalar(last) else { break }
            let character = Character(scalar)
            if ".,;:!?'\"".contains(character) {
                length -= 1
            } else if character == ")" {
                let candidate = string.substring(with: NSRange(location: range.location, length: length))
                if candidate.filter({ $0 == "(" }).count < candidate.filter({ $0 == ")" }).count {
                    length -= 1
                } else {
                    break
                }
            } else {
                break
            }
        }
        return NSRange(location: range.location, length: length)
    }

    private static func link(_ block: MarkdownBlock, _ tickets: MarkdownTicketIndex, _ detectURLs: Bool)
        -> MarkdownBlock
    {
        switch block {
        case .heading(let level, let text):
            return .heading(level: level, text: link(text, tickets: tickets, detectURLs: detectURLs))
        case .paragraph(let text):
            return .paragraph(link(text, tickets: tickets, detectURLs: detectURLs))
        case .list(var list):
            list.items = list.items.map { item in
                var item = item
                item.blocks = link(item.blocks, tickets: tickets, detectURLs: detectURLs)
                return item
            }
            return .list(list)
        case .table(var table):
            table.header = table.header.map { link($0, tickets: tickets, detectURLs: detectURLs) }
            table.rows = table.rows.map { $0.map { link($0, tickets: tickets, detectURLs: detectURLs) } }
            return .table(table)
        case .quote(let blocks):
            return .quote(link(blocks, tickets: tickets, detectURLs: detectURLs))
        case .code, .rule, .image, .html:
            return block
        }
    }
}
