import Foundation
import GRDB
import UniformTypeIdentifiers

extension ArcStore {
    /// Attached files live in a folder next to the database, one subfolder per ticket.
    public var attachmentsDirectory: URL {
        Self.attachmentsDirectory(for: path)
    }

    static func attachmentsDirectory(for path: String) -> URL {
        URL(fileURLWithPath: path).deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent("attachments", isDirectory: true)
    }

    public func fileURL(for attachment: Attachment) -> URL? {
        guard attachment.kind == .file else { return nil }
        for path in [attachment.path, attachment.cachedPath].compactMap({ $0 }) {
            if let url = AttachmentFiles.regularFile(path, in: attachmentsDirectory) { return url }
        }
        return nil
    }

    public func attachments(ticketId: String) async throws -> [Attachment] {
        try await read { db in
            try Attachment.fetchAll(
                db, sql: "SELECT * FROM attachment WHERE ticket_id = ? ORDER BY created_at, rowid",
                arguments: [ticketId])
        }
    }

    @discardableResult
    public func addLink(ticketId: String, title: String?, url: String) async throws -> Attachment {
        let timestamp = now()
        return try await write { db in
            _ = try Self.requireTicket(db, id: ticketId)
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = URL(string: trimmed), parsed.scheme != nil else {
                throw ArcError.invalidArgument("'\(url)' is not a valid URL.")
            }
            let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let attachment = Attachment(
                id: UUID().uuidString, ticketId: ticketId, kind: .link,
                title: (name?.isEmpty == false ? name : nil) ?? parsed.host ?? trimmed, url: trimmed,
                path: nil, mimeType: nil, size: nil, externalId: nil, createdAt: timestamp
            )
            try attachment.insert(db)
            return attachment
        }
    }

    /// Copies `file` into the attachments folder and records it on the ticket.
    @discardableResult
    public func addFile(ticketId: String, file: URL, title: String? = nil, sourceURL: String? = nil) async throws
        -> Attachment
    {
        let ticket = try await self.ticket(id: ticketId)
        let data = try Data(contentsOf: file)
        return try await addFile(
            ticketId: ticket.id, data: data, filename: file.lastPathComponent, title: title, sourceURL: sourceURL)
    }

    @discardableResult
    public func addFile(ticketId: String, data: Data, filename: String, title: String? = nil, sourceURL: String? = nil)
        async throws -> Attachment
    {
        let safeName = Self.safeFilename(filename)
        let id = UUID().uuidString
        let relative = "\(ticketId)/\(id)-\(safeName)"
        let mime = UTType(filenameExtension: (safeName as NSString).pathExtension)?.preferredMIMEType
        let timestamp = now()
        let directory = attachmentsDirectory
        let attachment = Attachment(
            id: id, ticketId: ticketId, kind: .file, title: title ?? filename, url: sourceURL,
            path: relative, mimeType: mime, size: data.count, externalId: nil, createdAt: timestamp, filename: safeName
        )
        do {
            return try await write { db in
                _ = try Self.requireTicket(db, id: ticketId)
                do {
                    try AttachmentFiles.store(data, at: relative, in: directory)
                } catch {
                    throw ArcError.invalidArgument("Could not store the file: \(error.localizedDescription)")
                }
                try attachment.insert(db)
                return attachment
            }
        } catch {
            if let file = AttachmentFiles.regularFile(relative, in: directory) {
                try? FileManager.default.removeItem(at: file)
            }
            throw error
        }
    }

    public func removeAttachment(id: String) async throws {
        let removed: Attachment? = try await write { db in
            let found = try Attachment.fetchOne(db, sql: "SELECT * FROM attachment WHERE id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM attachment WHERE id = ?", arguments: [id])
            return found
        }
        if let removed { try await removeLocalAttachmentFiles([removed]) }
    }

    func removeLocalAttachmentFiles(_ attachments: [Attachment]) async throws {
        guard !attachments.isEmpty else { return }
        let directory = attachmentsDirectory
        try await write { db in
            for attachment in attachments where attachment.kind == .file {
                let paths = [attachment.ownedPath, attachment.cachedPath].compactMap { $0 }
                for path in paths {
                    // An attachment removed after the snapshot still needs its bytes for the seed.
                    guard
                        try Bool.fetchOne(
                            db,
                            sql: """
                                SELECT EXISTS (SELECT 1 FROM attachment WHERE path = ? OR id = ?)
                                    OR EXISTS (SELECT 1 FROM tracker_sync_seed_snapshot WHERE source_path = ?)
                                """, arguments: [path, attachment.id, path]) == false,
                        let file = AttachmentFiles.regularFile(path, in: directory)
                    else { continue }
                    try? FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    static func safeFilename(_ name: String) -> String {
        let base = (name as NSString).lastPathComponent
        let cleaned = base.map { $0.isLetter || $0.isNumber || ".-_ ()".contains($0) ? $0 : "_" }
        let result = String(cleaned).trimmingCharacters(in: .whitespaces)
        return ["", ".", ".."].contains(result) ? "file" : result
    }
}
