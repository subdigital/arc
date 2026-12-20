import CryptoKit
import Foundation
import GRDB

/// Immutable content identity within a tracker's private zone.
package struct TrackerSyncAsset: Equatable, Hashable, Sendable {
    package let digest: String
    package let size: Int

    package init?(digest: String, size: Int) {
        guard Self.isDigest(digest), size >= 0 else { return nil }
        self.digest = digest
        self.size = size
    }

    package init(data: Data) {
        digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        size = data.count
    }

    static func isDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    package func verifies(_ data: Data) -> Bool {
        data.count == size && Self(data: data) == self
    }
}

package protocol TrackerSyncAssetTransport: TrackerSyncTransport {
    /// Confirm or create the immutable asset without fetching existing bytes, including after a lost response.
    func confirmAsset(_ asset: TrackerSyncAsset, data: Data) async throws
    func downloadAsset(_ asset: TrackerSyncAsset) async throws -> Data?
}

/// Staged sources are kept on disk; only verified availability enters the synced metadata.
package struct TrackerSyncAttachments: Sendable {
    private let store: ArcStore

    package init(store: ArcStore) {
        self.store = store
    }

    func stagedFiles() async throws -> [Attachment] {
        try await store.read { db in
            try Attachment.fetchAll(
                db,
                sql: """
                    SELECT * FROM attachment WHERE kind = 'file' AND path IS NOT NULL AND asset_digest IS NULL
                      AND EXISTS (SELECT 1 FROM tracker_sync_baseline WHERE entity_kind = 'attachment'
                                  AND entity_id = attachment.id AND fields IS NOT NULL)
                    ORDER BY rowid
                    """)
        }
    }

    enum Confirmation {
        case confirmed, missingSource, superseded
    }

    func confirm(
        _ attachment: Attachment, using transport: any TrackerSyncAssetTransport, lease: TrackerSyncFence.Lease
    ) async throws -> Confirmation {
        guard let path = attachment.path, let data = try? AttachmentFiles.read(path, in: store.attachmentsDirectory)
        else { return .missingSource }
        let asset = TrackerSyncAsset(data: data)
        try await lease.checkAccount(using: transport)
        try await transport.confirmAsset(asset, data: data)
        try await lease.checkAccount(using: transport)
        return try await lease.write(to: store, committing: "asset-metadata-transaction") { db in
            guard try TrackerSyncExchangeStorage.boundScope(db) == transport.scope else { return .superseded }
            try db.execute(
                sql: """
                    UPDATE attachment SET asset_digest = ?, size = ?
                    WHERE id = ? AND kind = 'file' AND path = ? AND asset_digest IS NULL
                    """, arguments: [asset.digest, asset.size, attachment.id, path])
            return db.changesCount != 0 ? .confirmed : .superseded
        }
    }

    /// Resolve fresh metadata by UUID. Local data stays usable offline; remote data is verified before publication.
    @concurrent package func file(
        id: String, transport: (any TrackerSyncAssetTransport)? = nil, lease: TrackerSyncFence.Lease? = nil
    ) async throws -> URL {
        guard let attachment = try await store.read({ try Attachment.fetchOne($0, key: id) }), attachment.kind == .file
        else {
            throw ArcError.notFound("This attachment is no longer available.")
        }
        let directory = store.attachmentsDirectory
        let asset = attachment.asset
        for path in [attachment.path, attachment.cachedPath].compactMap({ $0 }) {
            guard let url = AttachmentFiles.regularFile(path, in: directory) else { continue }
            if let asset {
                guard let bytes = try? AttachmentFiles.read(path, in: directory), asset.verifies(bytes) else {
                    continue
                }
            } else if attachment.assetDigest != nil {
                continue
            }
            return url
        }
        let unavailable = ArcError.notFound("\(attachment.title) is unavailable on this Mac. Try again when online.")
        guard let transport, let asset, let cachedPath = attachment.cachedPath,
            try await store.trackerSyncScope() == transport.scope
        else { throw unavailable }
        let lease = lease ?? .independent()
        return try await lease.traceOperation("attachment-open") {
            let downloaded: Data?
            do {
                try await lease.checkAccount(using: transport)
                downloaded = try await transport.downloadAsset(asset)
                try await lease.checkAccount(using: transport)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw unavailable
            }
            guard let data = downloaded else { throw unavailable }
            guard asset.verifies(data) else {
                throw ArcError.conflict("\(attachment.title) failed its integrity check and was not saved.")
            }
            let tracePublication = lease.publicationTrace("asset-cache")
            let cachedFile = try await lease.write(to: store) { db in
                guard try TrackerSyncExchangeStorage.boundScope(db) == transport.scope,
                    let current = try Attachment.fetchOne(db, key: id), current.asset == asset,
                    current.cachedPath == cachedPath
                else { throw unavailable }
                return try lease.withValidLease {
                    let file = try AttachmentFiles.store(data, at: cachedPath, in: directory)
                    tracePublication?()
                    return file
                }
            }
            try lease.check()
            return cachedFile
        }
    }
}

extension Attachment {
    var asset: TrackerSyncAsset? {
        guard let assetDigest, let size else { return nil }
        return TrackerSyncAsset(digest: assetDigest, size: size)
    }
}

extension ArcStore {
    package func trackerSyncScope() async throws -> TrackerSyncScope? {
        try await read { try TrackerSyncExchangeStorage.boundScope($0) }
    }

    package func isTrackerSyncEnrolled() async throws -> Bool {
        try await read { db in
            try ArcDatabase.syncTrackerID(db) != nil
                && Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS (SELECT 1 FROM meta WHERE key = 'ticket_sync_preview_scope')
                        """) == false
        }
    }
}
