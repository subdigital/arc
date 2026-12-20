import Foundation
import GRDB
import Markdown

/// Upgrades only destinations backed by an attachment on the ticket that owns the Markdown.
enum AttachmentMarkdownMigration {
    static func rewriteLegacyPaths(_ db: Database, ticketID: String, directory: URL) throws {
        let files = try Attachment.fetchAll(
            db, sql: "SELECT * FROM attachment WHERE ticket_id = ? AND kind = 'file'", arguments: [ticketID])
        let paths = Dictionary(grouping: files, by: \.path)
        let references = paths.compactMap { path, rows -> Reference? in
            guard let path, rows.count == 1, let row = rows.first, let stable = row.referenceURL,
                let location = AttachmentFiles.location(path, in: directory, allowingMissing: true)
            else { return nil }
            let parts = AttachmentFiles.components(path) ?? []
            let imported =
                row.externalId?.hasPrefix("linear:file:") == true && parts.count == 3 && parts.first == "linear"
                && row.url.map { FileDownloader.key(for: $0) == parts[1] } == true
            let relocatable = row.ownedPath != nil || imported
            return Reference(
                location: location, suffix: relocatable ? "/attachments/\(path)" : nil, stable: stable.absoluteString)
        }
        guard !references.isEmpty else { return }
        try rewriteTicket(db, ticketID: ticketID) { destination in
            guard let path = localPath(destination) else { return nil }
            let matching = references.filter { $0.matches(path) }
            return matching.count == 1 ? matching.first?.stable : nil
        }
    }

    static func rewriteLinearUploads(_ db: Database, ticketID: String) throws {
        let rows = try Attachment.fetchAll(
            db,
            sql: """
                SELECT * FROM attachment WHERE ticket_id = ? AND kind = 'file' AND external_id LIKE 'linear:file:%'
                """, arguments: [ticketID])
        let references = Dictionary(grouping: rows, by: \.url)
        guard !references.isEmpty else { return }
        try rewriteTicket(db, ticketID: ticketID) { destination in
            guard let matching = references[destination], matching.count == 1 else { return nil }
            return matching.first?.referenceURL?.absoluteString
        }
    }

    private static func rewriteTicket(_ db: Database, ticketID: String, destination: (String) -> String?) throws {
        if let ticket = try Ticket.fetchOne(db, key: ticketID) {
            let rewritten = rewrite(ticket.description, destination: destination)
            if rewritten != ticket.description {
                try db.execute(sql: "UPDATE ticket SET description = ? WHERE id = ?", arguments: [rewritten, ticketID])
            }
        }
        for comment in try Comment.fetchAll(db, sql: "SELECT * FROM comment WHERE ticket_id = ?", arguments: [ticketID])
        {
            let rewritten = rewrite(comment.body, destination: destination)
            if rewritten != comment.body {
                try db.execute(sql: "UPDATE comment SET body = ? WHERE id = ?", arguments: [rewritten, comment.id])
            }
        }
    }

    private struct Reference {
        let location: URL
        let suffix: String?
        let stable: String

        func matches(_ path: String) -> Bool {
            path == location.path || (suffix.map { path.hasSuffix($0) } == true)
        }
    }

    private static func rewrite(_ source: String, destination: (String) -> String?) -> String {
        guard source.contains("](") else { return source }
        var bytes = Array(source.utf8)
        var lineStarts = [0]
        for (index, byte) in bytes.enumerated() where byte == 10 { lineStarts.append(index + 1) }
        var replacements: [(Range<Int>, String)] = []
        func offset(_ location: SourceLocation) -> Int? {
            guard lineStarts.indices.contains(location.line - 1) else { return nil }
            let index = lineStarts[location.line - 1] + location.column - 1
            return (0...bytes.count).contains(index) ? index : nil
        }
        func visit(_ node: any Markup) {
            let link = (node as? Image)?.source ?? (node as? Link)?.destination
            if let link, let stable = destination(link), let range = node.range,
                let lower = offset(range.lowerBound), let upper = offset(range.upperBound), lower < upper
            {
                let markdown = String(decoding: bytes[lower..<upper], as: UTF8.self)
                // Replace the destination, not label text, code, or a substring in the title.
                let escaped = NSRegularExpression.escapedPattern(for: link)
                let pattern =
                    #"\]\(\s*(?:<("# + escaped + #")>|("# + escaped
                    + #"))(?=(?:\s+(?:"[\s\S]*"|'[\s\S]*'|\([\s\S]*\)))?\s*\)$)"#
                if let regex = try? NSRegularExpression(pattern: pattern),
                    let match = regex.firstMatch(in: markdown, range: NSRange(markdown.startIndex..., in: markdown))
                {
                    let location = match.range(at: 1).location == NSNotFound ? match.range(at: 2) : match.range(at: 1)
                    if let range = Range(location, in: markdown) {
                        let start = lower + markdown[..<range.lowerBound].utf8.count
                        replacements.append((start..<(start + markdown[range].utf8.count), stable))
                    }
                }
            }
            for child in node.children { visit(child) }
        }
        visit(Document(parsing: source, options: [.disableSmartOpts]))
        for (range, stable) in replacements.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            bytes.replaceSubrange(range, with: stable.utf8)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func localPath(_ destination: String) -> String? {
        if destination.hasPrefix("/") { return destination }
        guard let url = URL(string: destination), url.isFileURL,
            (url.host ?? "").isEmpty || url.host == "localhost", url.user == nil, url.password == nil,
            url.query == nil, url.fragment == nil, url.path.hasPrefix("/")
        else { return nil }
        return url.path
    }
}
