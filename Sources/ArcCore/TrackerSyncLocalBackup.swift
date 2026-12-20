import CryptoKit
import Darwin
import Foundation
import GRDB

/// A point-in-time local recovery copy, not permission to upload or a claim about later edits.
package enum TrackerSyncLocalBackup {
    private static let databaseFilename = "arc.sqlite"
    private static let attachmentsDirectoryName = "attachments"

    package struct Receipt: Sendable {
        package let sourceDatabase: URL
        package let directory: URL
        package let attachmentFileCount: Int
        package let verifiedAt: Date
        fileprivate let sourceIdentity: FileStatus
        fileprivate let databaseIdentity: FileStatus
        fileprivate let fingerprint: SHA256.Digest
        fileprivate let tree: AttachmentTree

        package var database: URL { directory.appendingPathComponent(databaseFilename) }
        package var attachments: URL { directory.appendingPathComponent(attachmentsDirectoryName, isDirectory: true) }
    }

    @concurrent package static func create(for store: ArcStore) async throws -> Receipt {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: false)
        return try create(for: store, in: support.appendingPathComponent("Arc Backups", isDirectory: true))
    }

    static func create(for store: ArcStore, in backupRoot: URL, afterSnapshot: () throws -> Void = {}) throws -> Receipt
    {
        try Task.checkCancellation()
        let requested = URL(filePath: store.path).standardizedFileURL
        let sourceParent = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        let source = sourceParent.appendingPathComponent(requested.lastPathComponent)
        let identity = try status(at: source.path)
        guard identity.kind == S_IFREG, identity.links == 1 else {
            throw ArcError.invalidArgument("The backup source must be a regular, non-aliased SQLite database.")
        }
        let root = try prepareRoot(backupRoot, outside: sourceParent)
        let id = UUID().uuidString
        let pending = root.appendingPathComponent(".incomplete-\(id)", isDirectory: true)
        let final = root.appendingPathComponent("Arc Backup \(id)", isDirectory: true)
        try createDirectory(pending)
        var incomplete = pending
        do {
            var readOnly = Configuration()
            readOnly.readonly = true
            readOnly.busyMode = .timeout(5)
            let database = try DatabaseQueue(path: source.path, configuration: readOnly)
            let copy = pending.appendingPathComponent(databaseFilename)
            let attachments = pending.appendingPathComponent(attachmentsDirectoryName, isDirectory: true)
            try createDirectory(attachments)

            // Arc writers publish their physical bytes separately from their SQLite commits. Bracket
            // the online snapshot with two matching tree scans and one connection's data_version,
            // so a changed tree or an intervening commit requires a fresh attempt, not a receipt.
            let tree = try database.unsafeRead { db in
                let generation = try Int.fetchOne(db, sql: "PRAGMA data_version")
                let before = try scanAttachments(in: sourceParent, copyingTo: attachments)
                try copyDatabase(db, to: copy)
                try afterSnapshot()
                let after = try scanAttachments(in: sourceParent, copyingTo: nil)
                guard before == after, let generation, generation == (try Int.fetchOne(db, sql: "PRAGMA data_version")),
                    try status(at: source.path).isSameObject(as: identity)
                else {
                    throw ArcError.conflict("The tracker changed during backup. Try again.")
                }
                return before
            }
            try database.close()
            let fingerprint = try verifyDatabase(at: copy, tree: tree, configuration: readOnly)
            let databaseIdentity = try status(at: copy.path)
            let entries = try FileManager.default.contentsOfDirectory(atPath: pending.path)
            guard Set(entries) == [databaseFilename, attachmentsDirectoryName] else {
                throw ArcError(.internal, "The SQLite backup did not finalize as a standalone file.")
            }
            try synchronizeDirectory(pending)
            try Task.checkCancellation()
            guard renamex_np(pending.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
                throw filesystemError("publish the verified backup", path: final.path)
            }
            incomplete = final
            try synchronizeDirectory(root)
            return Receipt(
                sourceDatabase: source, directory: final, attachmentFileCount: tree.files.count, verifiedAt: Date(),
                sourceIdentity: identity, databaseIdentity: databaseIdentity, fingerprint: fingerprint, tree: tree)
        } catch {
            let backupError = error
            do { try FileManager.default.removeItem(at: incomplete) } catch {
                throw ArcError(
                    .internal,
                    "Backup failed (\(backupError)) and could not remove the incomplete copy at \(incomplete.path): \(error)"
                )
            }
            if backupError is CancellationError { throw backupError }
            throw ArcError.wrapping(backupError)
        }
    }

    private static func prepareRoot(_ requested: URL, outside sourceParent: URL) throws -> URL {
        let requested = requested.standardizedFileURL
        let parent = requested.deletingLastPathComponent().resolvingSymlinksInPath()
        let root = parent.appendingPathComponent(requested.lastPathComponent, isDirectory: true)
        let live = try status(at: sourceParent.path)
        var ancestor = parent
        while true {
            guard try !status(at: ancestor.path).isSameObject(as: live) else {
                throw ArcError.invalidArgument("Choose a backup location outside the live tracker directory.")
            }
            let next = ancestor.deletingLastPathComponent()
            if next.path == ancestor.path || ancestor.path == "/" { break }
            ancestor = next
        }
        if mkdir(root.path, 0o700) != 0, errno != EEXIST {
            throw filesystemError("create the private backup folder", path: root.path)
        }
        let info = try status(at: root.path)
        guard info.kind == S_IFDIR, info.owner == geteuid(), info.mode & 0o777 == 0o700,
            !info.isSameObject(as: live), try hasNoExtendedACL(at: root)
        else {
            throw ArcError.invalidArgument(
                "The backup folder must be a separate private directory owned by the current user.")
        }
        try synchronizeDirectory(parent)
        return root
    }

    private static func hasNoExtendedACL(at url: URL) throws -> Bool {
        // macOS ACLs can grant access beyond mode 0700 and propagate to children.
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT || errno == EOPNOTSUPP { return true }
            throw filesystemError("check permissions on the backup folder", path: url.path)
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) != 0 && errno == EINVAL
    }

    private static func createDirectory(_ url: URL) throws {
        guard mkdir(url.path, 0o700) == 0 else { throw filesystemError("create a backup directory", path: url.path) }
    }

    private static func synchronizeDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw filesystemError("open a directory to finalize the backup", path: url.path) }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw filesystemError("persist a backup directory", path: url.path) }
    }

    private static func createFile(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw filesystemError("create a backup file", path: url.path) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func copyDatabase(_ source: Database, to url: URL) throws {
        try createFile(url).close()
        let target = try DatabaseQueue(path: url.path)
        try target.writeWithoutTransaction { try source.backup(to: $0) }
        try target.close()

        // Reopen so SQLite reads the copied header instead of using the original empty DB's journal mode.
        let standalone = try DatabaseQueue(path: url.path)
        try standalone.writeWithoutTransaction { db in
            guard try String.fetchOne(db, sql: "PRAGMA journal_mode = DELETE") == "delete" else {
                throw ArcError(.internal, "Could not finalize a standalone SQLite backup.")
            }
        }
        try standalone.close()
        // Some SQLite VFSes leave the transient WAL index after switching modes. It holds no recovery data.
        let indexPath = url.path + "-shm"
        if unlink(indexPath) != 0, errno != ENOENT {
            throw filesystemError("remove a transient SQLite backup sidecar", path: indexPath)
        }
    }

    // Call inside the transaction that records the claim or freezes the seed, not before waiting for the writer.
    static func validate(_ receipt: Receipt, for store: ArcStore, in db: Database) throws -> [String: TrackerSyncAsset]
    {
        let source = URL(filePath: store.path).standardizedFileURL
        let expected = receipt.tree.files.mapValues(\.asset)
        guard source.path == receipt.sourceDatabase.path,
            try status(at: source.path).isSameObject(as: receipt.sourceIdentity),
            try status(at: receipt.database.path) == receipt.databaseIdentity,
            try fingerprint(db) == receipt.fingerprint
        else { throw staleReceipt() }
        for parent in [source.deletingLastPathComponent(), receipt.directory] {
            let tree = try scanAttachments(in: parent, copyingTo: nil)
            // The backup always includes an attachments directory, even when the live tree had none.
            guard parent != receipt.directory || tree.directories[""] != nil,
                tree.files.mapValues(\.asset) == expected,
                Set(tree.directories.keys).subtracting([""]) == Set(receipt.tree.directories.keys).subtracting([""])
            else {
                throw staleReceipt()
            }
        }
        return expected
    }

    private static func staleReceipt() -> ArcError {
        .conflict(
            "The verified backup no longer matches this tracker or is unavailable. Make a new backup and confirm again."
        )
    }

    private static func fingerprint(_ db: Database) throws -> SHA256.Digest {
        // Compare the SQLite data, not WAL or page layouts. The claim is the only intentional
        // local write between backup and binding, and is not itself tracker data.
        var hash = SHA256()
        func append(_ bytes: some ContiguousBytes) {
            bytes.withUnsafeBytes { buffer in
                withUnsafeBytes(of: UInt64(buffer.count).bigEndian) { hash.update(bufferPointer: $0) }
                hash.update(bufferPointer: buffer)
            }
        }
        let tables = try Row.fetchAll(
            db,
            sql: """
                SELECT name, sql FROM sqlite_schema WHERE type = 'table' ORDER BY name
                """)
        for table in tables {
            let name: String = table["name"]
            let schema: String = table["sql"]
            append(Data(schema.utf8))
            let columns = try db.columns(in: name).map { $0.name.quotedDatabaseIdentifier + " COLLATE BINARY" }
            let predicate = name == "meta" ? " WHERE key <> ?" : ""
            let arguments: StatementArguments = name == "meta" ? [TrackerSyncProductionStore.guidedClaimKey] : []
            let rows = try Row.fetchCursor(
                db,
                sql:
                    "SELECT * FROM \(name.quotedDatabaseIdentifier)\(predicate) ORDER BY \(columns.joined(separator: ", "))",
                arguments: arguments)
            while let row = try rows.next() {
                try Task.checkCancellation()
                for value in row.databaseValues {
                    let type: UInt8
                    let bytes: Data
                    switch value.storage {
                    case .null:
                        type = 0
                        bytes = Data()
                    case .int64(let integer):
                        type = 1
                        bytes = withUnsafeBytes(of: integer.bigEndian) { Data($0) }
                    case .double(let double):
                        type = 2
                        bytes = withUnsafeBytes(of: double.bitPattern.bigEndian) { Data($0) }
                    case .string(let string):
                        type = 3
                        bytes = Data(string.utf8)
                    case .blob(let data):
                        type = 4
                        bytes = data
                    }
                    hash.update(data: [type])
                    append(bytes)
                }
            }
            hash.update(data: [UInt8.max])
        }
        return hash.finalize()
    }

    private static func verifyDatabase(at url: URL, tree: AttachmentTree, configuration: Configuration) throws
        -> SHA256.Digest
    {
        let target = try DatabaseQueue(path: url.path, configuration: configuration)
        let fingerprint = try target.read { db in
            guard try String.fetchOne(db, sql: "PRAGMA journal_mode") == "delete",
                try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"],
                try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil
            else {
                throw ArcError(.internal, "The SQLite backup failed its integrity checks.")
            }
            let files = try Attachment.fetchCursor(db, sql: "SELECT * FROM attachment WHERE kind = 'file'")
            while let attachment = try files.next() {
                try Task.checkCancellation()
                guard let path = attachment.path, let asset = tree.files[path]?.asset,
                    attachment.size.map({ $0 == asset.size }) ?? true,
                    attachment.assetDigest.map({ $0 == asset.digest }) ?? true
                else {
                    throw ArcError.conflict(
                        "The backup could not verify the local bytes for '\(attachment.title)'. Restore the attachment and try again."
                    )
                }
            }
            return try Self.fingerprint(db)
        }
        try target.close()
        return fingerprint
    }

    fileprivate struct AttachmentTree: Equatable {
        struct File: Equatable {
            let status: FileStatus
            let asset: TrackerSyncAsset
        }

        // If the tree was absent, the sibling directory must not have changed between scans.
        var absentParent: FileStatus?
        var directories: [String: FileStatus] = [:]
        var files: [String: File] = [:]
    }

    private static func scanAttachments(in parent: URL, copyingTo destination: URL?) throws -> AttachmentTree {
        let parentDescriptor = open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parentDescriptor >= 0 else { throw filesystemError("open the tracker directory", path: parent.path) }
        defer { close(parentDescriptor) }
        let parentStatus = try status(of: parentDescriptor, path: parent.path)
        let root = openat(parentDescriptor, attachmentsDirectoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if root < 0, errno == ENOENT {
            if let destination { try synchronizeDirectory(destination) }
            return AttachmentTree(absentParent: parentStatus)
        }
        guard root >= 0 else { throw filesystemError("open the sibling attachments directory", path: parent.path) }
        defer { close(root) }
        var tree = AttachmentTree()
        try scanDirectory(root, path: "", copyingTo: destination, tree: &tree)
        guard try status(at: attachmentsDirectoryName, relativeTo: parentDescriptor) == tree.directories[""] else {
            throw changedAttachment(attachmentsDirectoryName)
        }
        return tree
    }

    private static func scanDirectory(
        _ descriptor: Int32, path: String, copyingTo destination: URL?,
        tree: inout AttachmentTree
    ) throws {
        let before = try status(of: descriptor, path: path)
        guard tree.directories.updateValue(before, forKey: path) == nil else { throw changedAttachment(path) }
        for name in try directoryNames(descriptor, path: path) {
            try Task.checkCancellation()
            let relative = path.isEmpty ? name : "\(path)/\(name)"
            let info = try status(at: name, relativeTo: descriptor)
            switch info.kind {
            case S_IFDIR:
                let child = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw filesystemError("open an attachment directory", path: relative) }
                defer { close(child) }
                let output = destination?.appendingPathComponent(name, isDirectory: true)
                if let output { try createDirectory(output) }
                try scanDirectory(child, path: relative, copyingTo: output, tree: &tree)
                guard tree.directories[relative] == info else { throw changedAttachment(relative) }
            case S_IFREG:
                let file = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw filesystemError("open an attachment", path: relative) }
                let input = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                defer { try? input.close() }
                guard try status(of: file, path: relative) == info else { throw changedAttachment(relative) }
                let output = destination?.appendingPathComponent(name)
                let asset = try copyAndHash(input, to: output)
                guard try status(of: file, path: relative) == info, asset.size == info.size,
                    tree.files.updateValue(.init(status: info, asset: asset), forKey: relative) == nil
                else {
                    throw changedAttachment(relative)
                }
            default:
                throw ArcError.conflict("The backup cannot include a symlink or special attachment file: \(relative).")
            }
            guard try status(at: name, relativeTo: descriptor) == info else { throw changedAttachment(relative) }
        }
        guard try status(of: descriptor, path: path) == before else { throw changedAttachment(path) }
        if let destination { try synchronizeDirectory(destination) }
    }

    private static func directoryNames(_ descriptor: Int32, path: String) throws -> [String] {
        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
        guard duplicate >= 0 else { throw filesystemError("read an attachment directory", path: path) }
        guard let directory = fdopendir(duplicate) else {
            let error = filesystemError("read an attachment directory", path: path)
            close(duplicate)
            throw error
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw filesystemError("list an attachment directory", path: path) }
                return names
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: length + 1) { String(validatingCString: $0) }
            }
            guard let name else {
                throw ArcError.conflict("The attachment tree contains a filename that is not valid UTF-8.")
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    private static func copyAndHash(_ input: FileHandle, to destination: URL?) throws -> TrackerSyncAsset {
        guard let destination else { return try hash(input) }
        let output = try createFile(destination)
        let original = try hash(input, copyingTo: output)
        try output.synchronize()
        try output.close()
        let copied = try FileHandle(forReadingFrom: destination)
        defer { try? copied.close() }
        guard try hash(copied) == original else {
            throw ArcError(.internal, "An attachment copy failed verification: \(destination.lastPathComponent).")
        }
        return original
    }

    private static func hash(_ input: FileHandle, copyingTo output: FileHandle? = nil) throws -> TrackerSyncAsset {
        var hasher = SHA256()
        var size = 0
        while let chunk = try input.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
            try output?.write(contentsOf: chunk)
            size += chunk.count
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard let asset = TrackerSyncAsset(digest: digest, size: size) else {
            throw ArcError(.internal, "Could not compute the attachment backup checksum.")
        }
        return asset
    }

    fileprivate struct FileStatus: Equatable {
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let owner: uid_t
        let links: nlink_t
        let size: off_t
        // ctime detects replacement or a change that restores the previous contents and mtime.
        let changed: Int
        let changedNanoseconds: Int
        let modified: Int
        let modifiedNanoseconds: Int

        var kind: mode_t { mode & S_IFMT }

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            owner = info.st_uid
            links = info.st_nlink
            size = info.st_size
            changed = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
            modified = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
        }

        func isSameObject(as other: Self) -> Bool { device == other.device && inode == other.inode }
    }

    private static func status(at path: String, relativeTo directory: Int32 = AT_FDCWD) throws -> FileStatus {
        var info = stat()
        guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw filesystemError("inspect a backup path", path: path)
        }
        return FileStatus(info)
    }

    private static func status(of descriptor: Int32, path: String) throws -> FileStatus {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw filesystemError("inspect an open file", path: path) }
        return FileStatus(info)
    }

    private static func changedAttachment(_ path: String) -> ArcError {
        .conflict("The attachments changed during backup at '\(path)'. Try again.")
    }

    private static func filesystemError(_ action: String, path: String) -> ArcError {
        let code = errno
        return ArcError(.internal, "Could not \(action) at '\(path)' (errno \(code)).")
    }
}
