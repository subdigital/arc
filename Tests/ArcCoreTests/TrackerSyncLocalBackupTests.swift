import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct TrackerSyncLocalBackupTests {
    @Test func includesCommittedWALAndCopiesTheFullAttachmentTree() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let store = fixture.store
        let project = try await store.createProject(name: "WAL fixture", ticketPrefix: "ARC")
        try await store.pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        let ticket = try await store.task("Only in the WAL", in: project)
        let payload = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0) })
        let file = try await store.addFile(ticketId: ticket.id, data: payload, filename: "Attachment.bin")
        let path = try #require(file.path)
        _ = try AttachmentFiles.store(Data(), at: "linear/cache/empty.bin", in: store.attachmentsDirectory)
        let emptyDirectory = store.attachmentsDirectory.appendingPathComponent("empty", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: false)

        // The raw main file alone does not contain the committed ticket or attachment.
        let bareFile = fixture.directory.appendingPathComponent("without-wal.sqlite")
        try FileManager.default.copyItem(at: URL(filePath: store.path), to: bareFile)
        let withoutWAL = try DatabaseQueue(path: bareFile.path)
        #expect(try await withoutWAL.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ticket") } == 0)
        try withoutWAL.close()

        let receipt = try fixture.backUp()
        #expect(receipt.sourceDatabase.path == store.path)
        #expect(receipt.attachmentFileCount == 2)
        let directoryEntries = try Set(FileManager.default.contentsOfDirectory(atPath: receipt.directory.path))
        let header = try Data(contentsOf: receipt.database, options: .mappedIfSafe)
        #expect(Array(header[18...19]) == [1, 1])
        #expect(directoryEntries == ["arc.sqlite", "attachments"])
        #expect(try Fixture.ticketTitles(in: receipt.database) == [ticket.title])
        #expect(
            try Fixture.readDatabase(receipt.database) { try String.fetchOne($0, sql: "SELECT path FROM attachment") }
                == path)
        #expect(try Data(contentsOf: receipt.attachments.appendingPathComponent(path)) == payload)
        #expect(try Data(contentsOf: receipt.attachments.appendingPathComponent("linear/cache/empty.bin")).isEmpty)
        #expect(
            try FileManager.default.contentsOfDirectory(
                atPath: receipt.attachments.appendingPathComponent("empty").path
            ).isEmpty)
        #expect(try Fixture.permissions(of: receipt.attachments.appendingPathComponent(path)) == 0o600)
        let original = try #require(store.fileURL(for: file))
        try Data([0]).write(to: original)
        #expect(try Data(contentsOf: receipt.attachments.appendingPathComponent(path)) == payload)
    }

    @Test func linkOnlyStoreBacksUpIntoDistinctPrivateDirectories() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let project = try await fixture.store.createProject(name: "Links", ticketPrefix: "ARC")
        let ticket = try await fixture.store.task("Link only", in: project)
        try await fixture.store.addLink(ticketId: ticket.id, title: nil, url: "https://example.invalid")
        #expect(!FileManager.default.fileExists(atPath: fixture.store.attachmentsDirectory.path))

        let first = try fixture.backUp()
        let second = try fixture.backUp()
        #expect(first.directory != second.directory)
        #expect(first.directory.deletingLastPathComponent().path == fixture.backupRoot.path)
        #expect(first.attachmentFileCount == 0 && second.attachmentFileCount == 0)
        #expect(try Fixture.permissions(of: fixture.backupRoot) == 0o700)
        #expect(try Fixture.permissions(of: first.directory) == 0o700)
        #expect(try Fixture.permissions(of: second.directory) == 0o700)
        #expect(try Fixture.permissions(of: first.database) == 0o600)
        #expect(try Fixture.permissions(of: first.attachments) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: first.attachments.path).isEmpty)
    }

    enum AttachmentDamage: CaseIterable {
        case missing, differentSize, differentDigest
    }

    @Test(arguments: AttachmentDamage.allCases)
    func invalidAttachmentFailsWithoutPublishing(damage: AttachmentDamage) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try await fixture.addAttachment()
        switch damage {
        case .missing: try FileManager.default.removeItem(at: file)
        case .differentSize: try Data([0]).write(to: file)
        case .differentDigest:
            let asset = TrackerSyncAsset(data: Data([0, 1]))
            try await fixture.store.pool.write { db in
                try db.execute(sql: "UPDATE attachment SET asset_digest = ?", arguments: [asset.digest])
            }
            try Data([1, 0]).write(to: file)
        }

        #expect(
            throws: ArcError.conflict(
                "The backup could not verify the local bytes for 'File.bin'. Restore the attachment and try again.")
        ) {
            try fixture.backUp()
        }
        try fixture.expectNothingPublished()
    }

    @Test func cancellationDiscardsTheIncompleteCopy() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(throws: CancellationError.self) {
            try fixture.backUp { throw CancellationError() }
        }
        try fixture.expectNothingPublished()
    }

    @Test func sameSizeContentChangeDuringSnapshotRequiresNewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try await fixture.addAttachment()
        let changed = Data([1, 0])
        #expect(throws: ArcError.conflict("The tracker changed during backup. Try again.")) {
            try fixture.backUp { try changed.write(to: file) }
        }
        try fixture.expectNothingPublished()

        let receipt = try fixture.backUp()
        let relative = file.deletingLastPathComponent().lastPathComponent + "/" + file.lastPathComponent
        #expect(try Data(contentsOf: receipt.attachments.appendingPathComponent(relative)) == changed)
    }

    @Test func attachmentTreeAddWithoutDatabaseCommitRequiresNewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        _ = try await fixture.addAttachment()
        #expect(throws: ArcError.conflict("The tracker changed during backup. Try again.")) {
            try fixture.backUp {
                _ = try AttachmentFiles.store(Data([3]), at: "linear/new.bin", in: fixture.store.attachmentsDirectory)
            }
        }
        try fixture.expectNothingPublished()
    }

    @Test func databaseCommitFromSeparateConnectionRequiresNewAttempt() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let project = try await fixture.store.createProject(name: "Concurrent fixture", ticketPrefix: "ARC")
        _ = try await fixture.store.task("Original title", in: project)
        let otherConnection = try DatabaseQueue(path: fixture.store.path)
        defer { try? otherConnection.close() }
        #expect(throws: ArcError.conflict("The tracker changed during backup. Try again.")) {
            try fixture.backUp {
                try otherConnection.write { try $0.execute(sql: "UPDATE ticket SET title = 'New title'") }
            }
        }
        try fixture.expectNothingPublished()
        let receipt = try fixture.backUp()
        #expect(try Fixture.ticketTitles(in: receipt.database) == ["New title"])
    }

    @Test func symlinkInAttachmentTreeFailsWithoutCopyingItsTarget() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let file = try await fixture.addAttachment()
        let external = fixture.directory.appendingPathComponent("external.bin")
        try Data([9, 9]).write(to: external)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external)
        #expect(throws: ArcError.self) { try fixture.backUp() }
        try fixture.expectNothingPublished()
        #expect(try Data(contentsOf: external) == Data([9, 9]))
    }

    @Test func rejectsLiveDirectoryAliasAndInvalidDestinations() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let live = URL(filePath: fixture.store.path).deletingLastPathComponent()
        let alias = fixture.directory.appendingPathComponent("live alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: live)
        let inside = alias.appendingPathComponent("unsafe")
        #expect(throws: ArcError.self) { try TrackerSyncLocalBackup.create(for: fixture.store, in: inside) }
        #expect(!FileManager.default.fileExists(atPath: inside.path))
        #expect(throws: ArcError.self) { try TrackerSyncLocalBackup.create(for: fixture.store, in: alias) }
        #expect(throws: ArcError.self) { try TrackerSyncLocalBackup.create(for: fixture.store, in: live) }

        try Data([7]).write(to: fixture.backupRoot)
        #expect(throws: ArcError.self) { try fixture.backUp() }
        #expect(try Data(contentsOf: fixture.backupRoot) == Data([7]))
        try FileManager.default.removeItem(at: fixture.backupRoot)
        try FileManager.default.createDirectory(
            at: fixture.backupRoot, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o755])
        #expect(throws: ArcError.self) { try fixture.backUp() }
        try fixture.expectNothingPublished()
    }

    @Test func foreignKeyFailureDoesNotPublishAnSQLiteCopy() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let project = try await fixture.store.createProject(name: "Broken fixture", ticketPrefix: "ARC")
        _ = try await fixture.store.task("Broken reference", in: project)
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let writer = try DatabaseQueue(path: fixture.store.path, configuration: configuration)
        try await writer.write { try $0.execute(sql: "UPDATE ticket SET project_id = 'missing'") }
        try writer.close()

        #expect(throws: ArcError(.internal, "The SQLite backup failed its integrity checks.")) { try fixture.backUp() }
        try fixture.expectNothingPublished()
    }

    private struct Fixture {
        let directory: URL
        let store: ArcStore
        var backupRoot: URL { directory.appendingPathComponent("Backups", isDirectory: true) }

        init() throws {
            directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("arc-backup-tests-\(UUID().uuidString)", isDirectory: true)
            store = try ArcStore(path: directory.appendingPathComponent("live/arc.sqlite").path)
        }

        func remove() {
            try? store.pool.close()
            try? FileManager.default.removeItem(at: directory)
        }

        func addAttachment() async throws -> URL {
            let project = try await store.createProject(name: "Files", ticketPrefix: "ARC")
            let ticket = try await store.task("Ticket with file", in: project)
            let file = try await store.addFile(ticketId: ticket.id, data: Data([0, 1]), filename: "File.bin")
            return try #require(store.fileURL(for: file))
        }

        func backUp(afterSnapshot: () throws -> Void = {}) throws -> TrackerSyncLocalBackup.Receipt {
            try TrackerSyncLocalBackup.create(for: store, in: backupRoot, afterSnapshot: afterSnapshot)
        }

        func expectNothingPublished() throws {
            #expect(try FileManager.default.contentsOfDirectory(atPath: backupRoot.path).isEmpty)
        }

        static func permissions(of url: URL) throws -> Int? {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }

        static func ticketTitles(in url: URL) throws -> [String] {
            try readDatabase(url) { try String.fetchAll($0, sql: "SELECT title FROM ticket ORDER BY title") }
        }

        static func readDatabase<T>(_ url: URL, _ body: (Database) throws -> T) throws -> T {
            var configuration = Configuration()
            configuration.readonly = true
            let database = try DatabaseQueue(path: url.path, configuration: configuration)
            let result = try database.read(body)
            try database.close()
            return result
        }
    }
}
