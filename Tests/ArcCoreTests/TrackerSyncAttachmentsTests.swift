import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct TrackerSyncAttachmentsTests {
    @Test(arguments: [false, true])
    func offlineFileStagesAcrossRestartAndOpensOnTheOtherStore(afterCommit: Bool) async throws {
        let (source, receiver, cloud) = try await makePair()
        let project = try await source.createProject(name: "Files", ticketPrefix: "ARC")
        let ticket = try await source.task("Offline image", in: project)
        let bytes = Data([0x01, 0x23, 0x45, 0x67])
        let file = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "Original image.png")
        let reference = try #require(file.referenceURL)
        let description = "![Original image](\(reference.absoluteString))"
        try await source.updateTicket(id: ticket.id, TicketPatch(description: description))
        #expect(Attachment.referenceID(from: reference) == file.id)
        let staged = try await TrackerSyncAttachments(store: source).file(id: file.id)
        #expect(try Data(contentsOf: staged) == bytes)
        #expect(await cloud.assetConfirmations == 0)
        #expect(await cloud.saved.isEmpty)

        await cloud.failNextAssetUpload(afterCommit: afterCommit)
        await #expect(throws: TrackerSyncTransportError.retryable()) { try await sync(source, using: cloud) }
        try await sync(receiver, using: cloud)
        #expect(try await receiver.ticket(id: ticket.id).description == description)
        let unavailable = try #require(try await receiver.attachments(ticketId: ticket.id).first)
        #expect(unavailable.id == file.id && unavailable.title == "Original image.png" && unavailable.isImage)
        #expect(unavailable.assetDigest == nil && unavailable.path == nil)
        await #expect(
            throws: ArcError.notFound("Original image.png is unavailable on this Mac. Try again when online.")
        ) {
            try await TrackerSyncAttachments(store: receiver).file(id: file.id, transport: cloud)
        }
        #expect(await cloud.assetDownloads == 0)

        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        #expect(try await TrackerSyncAttachments(store: reopened).file(id: file.id) == staged)
        try await sync(reopened, using: cloud)
        try await sync(receiver, using: cloud)
        let confirmed = try #require(try await receiver.attachments(ticketId: ticket.id).first)
        #expect(confirmed.asset == TrackerSyncAsset(data: bytes))
        #expect(confirmed.path == nil)
        #expect(await cloud.assetCreates == 1)
        #expect(await cloud.assetConfirmations == 2)
        #expect(await cloud.assetDownloads == 0)
        #expect(!FileManager.default.fileExists(atPath: receiver.attachmentsDirectory.path))
        let receiverFiles = TrackerSyncAttachments(store: receiver)
        await #expect(
            throws: ArcError.notFound("Original image.png is unavailable on this Mac. Try again when online.")
        ) {
            try await receiverFiles.file(id: file.id)
        }
        let wrongScope = TrackerSyncScope(
            trackerID: cloud.scope.trackerID, container: cloud.scope.container,
            environment: cloud.scope.environment, account: "other account")
        let wrongCloud = FakeTrackerSyncTransport(scope: wrongScope)
        await #expect(throws: ArcError.self) { try await receiverFiles.file(id: file.id, transport: wrongCloud) }
        #expect(await wrongCloud.assetDownloads == 0)
        let downloaded = try await receiverFiles.file(id: file.id, transport: cloud)
        #expect(downloaded != staged && downloaded.lastPathComponent == "Original image.png")
        #expect(try Data(contentsOf: downloaded) == bytes)
        #expect(await cloud.assetDownloads == 1)
        try receiver.pool.close()
        let restartedReceiver = try ArcStore(path: receiver.path)
        #expect(try await TrackerSyncAttachments(store: restartedReceiver).file(id: file.id) == downloaded)
    }

    @Test func missingStagedBytesDoNotBlockMetadataAndRestoredBytesRetry() async throws {
        let (source, receiver, cloud) = try await makePair()
        let project = try await source.createProject(name: "Files", ticketPrefix: "ARC")
        let ticket = try await source.task("Source missing", in: project)
        let bytes = Data([0, 3])
        let file = try await source.addFile(
            ticketId: ticket.id, data: bytes, filename: "lost.txt", sourceURL: "https://example.invalid/file")
        let original = try #require(source.fileURL(for: file))
        try FileManager.default.removeItem(at: original)
        let missing = ArcError.conflict(
            "Tracker sync needs attention: Attachment lost.txt has no readable local bytes; upload remains pending.")
        await #expect(throws: missing) { try await sync(source, using: cloud) }
        try await sync(receiver, using: cloud)
        #expect(try await receiver.attachments(ticketId: ticket.id).first?.title == "lost.txt")
        #expect(await cloud.assetConfirmations == 0)
        let assets = TrackerSyncAttachments(store: receiver)
        await #expect(throws: ArcError.notFound("lost.txt is unavailable on this Mac. Try again when online.")) {
            try await assets.file(id: file.id, transport: cloud)
        }
        #expect(await cloud.assetDownloads == 0)

        try source.pool.close()
        let reopened = try ArcStore(path: source.path)
        await #expect(throws: missing) { try await sync(reopened, using: cloud) }
        try bytes.write(to: original)
        try await sync(reopened, using: cloud)
        try await sync(receiver, using: cloud)
        let asset = TrackerSyncAsset(data: bytes)
        await cloud.setAssetBytes(nil, for: asset)
        await #expect(throws: ArcError.notFound("lost.txt is unavailable on this Mac. Try again when online.")) {
            try await assets.file(id: file.id, transport: cloud)
        }
        await cloud.setAssetBytes(Data([0, 4]), for: asset)
        await #expect(throws: ArcError.conflict("lost.txt failed its integrity check and was not saved.")) {
            try await assets.file(id: file.id, transport: cloud)
        }
        #expect(!FileManager.default.fileExists(atPath: receiver.attachmentsDirectory.path))
        await cloud.setAssetBytes(bytes, for: asset)
        let verified = try await assets.file(id: file.id, transport: cloud)
        #expect(try Data(contentsOf: verified) == bytes)
        try Data([4, 0]).write(to: verified)
        #expect(try await assets.file(id: file.id, transport: cloud) == verified)
        #expect(try Data(contentsOf: verified) == bytes)
    }

    @Test func attachmentRemovalAndTicketCascadeTombstoneWithoutPurgingSharedAsset() async throws {
        let (source, receiver, cloud) = try await makePair()
        let project = try await source.createProject(name: "Files", ticketPrefix: "ARC")
        let ticket = try await source.task("Delete attachments", in: project)
        let bytes = Data([8, 6])
        let first = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "first.txt")
        let second = try await source.addFile(ticketId: ticket.id, data: bytes, filename: "second.txt")
        let third = try await source.addFile(
            ticketId: ticket.id, data: Data([2]), filename: "deleted before upload.txt")
        try await source.removeAttachment(id: third.id)
        try await sync(source, using: cloud)
        try await sync(receiver, using: cloud)
        #expect(await cloud.assetCreates == 1)
        #expect(Set(try await receiver.attachments(ticketId: ticket.id).map(\.id)) == Set([first.id, second.id]))
        let firstKey = TrackerSyncStorage.Key(kind: .attachment, id: first.id)
        let old = try #require(await cloud.storedRecord(for: firstKey))
        let sourceURL = try #require(source.fileURL(for: first))
        try await source.removeAttachment(id: first.id)
        #expect(!FileManager.default.fileExists(atPath: sourceURL.path))
        try await sync(source, using: cloud)
        await cloud.replayInFeed(old)
        try await sync(receiver, using: cloud)
        await #expect(throws: ArcError.notFound("This attachment is no longer available.")) {
            try await TrackerSyncAttachments(store: receiver).file(id: first.id, transport: cloud)
        }
        let remaining = try await TrackerSyncAttachments(store: receiver).file(id: second.id, transport: cloud)
        #expect(try Data(contentsOf: remaining) == bytes)
        try await source.deleteTicket(id: ticket.id)
        try await sync(source, using: cloud)
        try await sync(receiver, using: cloud)
        #expect(try await receiver.attachments(ticketId: ticket.id).isEmpty)
        #expect(await cloud.storedRecord(for: firstKey)?.body.fields == nil)
        #expect(await cloud.storedRecord(for: .init(kind: .attachment, id: second.id))?.body.fields == nil)
    }

    @Test func migrationOnlyRewritesTicketOwnedInlineDestinationsAndNeverReadsOutsideTheStore() async throws {
        let path = temporaryDatabasePath()
        try FileManager.default.createDirectory(
            at: URL(filePath: path).deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = try DatabaseQueue(path: path, configuration: ArcDatabase.configuration())
        try ArcDatabase.makeMigrator().migrate(legacy, upTo: "v13")
        let ticketID = UUID().uuidString
        let otherTicket = UUID().uuidString
        let assetID = UUID().uuidString
        let missingID = UUID().uuidString
        let symlinkID = UUID().uuidString
        let importedID = UUID().uuidString
        let projectID = UUID().uuidString
        let commentID = UUID().uuidString
        let relative = "\(ticketID)/\(assetID.prefix(8))-test image.png"
        let missingRelative = "\(ticketID)/\(missingID.prefix(8))-missing.png"
        let symlinkRelative = "\(ticketID)/\(symlinkID.prefix(8))-private.png"
        let directory = ArcStore.attachmentsDirectory(for: path)
        let bytes = Data([1, 2, 3])
        let file = try AttachmentFiles.store(bytes, at: relative, in: directory)
        let importedSource = "https://uploads.linear.app/fixture/share.png?signature=synthetic"
        let importedPath = "linear/\(FileDownloader.key(for: importedSource))/share.png"
        let imported = try AttachmentFiles.store(bytes, at: importedPath, in: directory)
        let originalImportPath = URL(filePath: "/Former Mac/Arc/attachments/\(importedPath)").absoluteString
        let original = URL(filePath: "/Former Mac/Arc/attachments/\(relative)").absoluteString
        let missing = directory.appendingPathComponent(missingRelative).absoluteString
        let symlinkURL = directory.appendingPathComponent(symlinkRelative)
        let unrelated = directory.deletingLastPathComponent().appendingPathComponent("not-an-attachment.png")
        try Data([0]).write(to: unrelated)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: unrelated)
        let ordered = "É: ![test](\(original)) and [download](<\(file.absoluteString)> \"original title\")"
        let description = """
            \(ordered)

            ![missing](\(missing))
            ![imported](\(originalImportPath))
            ![not managed](\(unrelated.absoluteString))
            ![symlink](\(symlinkURL.absoluteString))
            `![code](\(original))`
            """
        try await legacy.write { db in
            try db.execute(
                sql:
                    "INSERT INTO project (id, name, name_key, color, created_at, updated_at) VALUES (?, 'Migration', 'migration', '#112233', 1, 1)",
                arguments: [projectID])
            for (id, number, markdown) in [(ticketID, 1, description), (otherTicket, 2, "![foreign](\(original))")] {
                try db.execute(
                    sql: """
                        INSERT INTO ticket (id, prefix, number, project_id, title, description, status, priority, sort_key, created_at, updated_at)
                        VALUES (?, 'ARC', ?, ?, 'Legacy', ?, 'todo', 0, 0, 1, 1)
                        """, arguments: [id, number, projectID, markdown])
            }
            try db.execute(
                sql: "INSERT INTO comment (id, ticket_id, body, author, created_at) VALUES (?, ?, ?, 'user', 1)",
                arguments: [commentID, ticketID, "[File](\(original))"])
            for (id, path) in [(assetID, relative), (missingID, missingRelative), (symlinkID, symlinkRelative)] {
                try db.execute(
                    sql: """
                        INSERT INTO attachment (id, ticket_id, kind, title, path, mime_type, created_at)
                        VALUES (?, ?, 'file', 'Legacy file', ?, 'image/png', 1)
                        """, arguments: [id, ticketID, path])
            }
            try db.execute(
                sql: """
                    INSERT INTO attachment (id, ticket_id, kind, title, url, path, mime_type, external_id, created_at)
                    VALUES (?, ?, 'file', 'Shared Linear file', ?, ?, 'image/png', 'linear:file:fixture:share', 1)
                    """, arguments: [importedID, ticketID, importedSource, importedPath])
        }
        try legacy.close()
        let migrated = try ArcStore(path: path)
        let stable = "arc://attachment/\(assetID)"
        let expected = description.replacingOccurrences(
            of: ordered, with: "É: ![test](\(stable)) and [download](<\(stable)> \"original title\")"
        )
        .replacingOccurrences(of: missing, with: "arc://attachment/\(missingID)")
        .replacingOccurrences(of: originalImportPath, with: "arc://attachment/\(importedID)")
        let detail = try await migrated.ticketDetail(id: ticketID)
        #expect(detail.ticket.description == expected)
        #expect(detail.comments.first?.body == "[File](\(stable))")
        #expect(try await migrated.ticket(id: otherTicket).description == "![foreign](\(original))")
        #expect(try await TrackerSyncAttachments(store: migrated).file(id: assetID) == file)
        #expect(try await TrackerSyncAttachments(store: migrated).file(id: importedID) == imported)
        await #expect(throws: ArcError.self) { try await TrackerSyncAttachments(store: migrated).file(id: symlinkID) }
        await #expect(throws: ArcError.self) { try await TrackerSyncAttachments(store: migrated).file(id: missingID) }
    }

    private func makePair() async throws -> (ArcStore, ArcStore, FakeTrackerSyncTransport) {
        let scope = TrackerSyncScope(trackerID: UUID(), container: "fake", environment: "Development", account: "test")
        let source = try makeStore()
        let receiver = try makeStore()
        try await source.setSyncTrackerIDForTesting(scope.trackerID)
        try await receiver.setSyncTrackerIDForTesting(scope.trackerID)
        return (source, receiver, FakeTrackerSyncTransport(scope: scope))
    }

    private func sync(_ store: ArcStore, using cloud: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true).syncOnce()
    }
}
