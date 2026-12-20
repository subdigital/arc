import Foundation
import GRDB

/// A durable recovery record, independent of the current project or ticket row.
package struct TrackerSyncConflict: Encodable, Sendable {
    private static let summaryColumns =
        "id, entity_kind, entity_id, entity_reference, remote_revision, field_group, reason"

    private let localFields: [String: TrackerSyncFields.Value]?

    package let id: Int64
    package let entityKind: String
    package let entityId: String
    package let entityReference: String
    package let remoteRevision: String
    package let fieldGroup: String?
    package let reason: String

    private init(_ row: Row, fields: String? = nil) throws {
        id = row["id"]
        entityKind = row["entity_kind"]
        entityId = row["entity_id"]
        entityReference = row["entity_reference"]
        remoteRevision = row["remote_revision"]
        fieldGroup = row["field_group"]
        reason = row["reason"]
        localFields = try fields.map {
            try ArcJSON.makeDecoder().decode([String: TrackerSyncFields.Value].self, from: Data($0.utf8))
        }
    }

    package static func list(path: String = ArcDatabase.resolvePath()) throws -> [Self] {
        try read(path: path) { db in
            guard try db.tableExists("tracker_sync_conflict") else { return [] }
            return try Row.fetchAll(db, sql: "SELECT \(summaryColumns) FROM tracker_sync_conflict ORDER BY id DESC")
                .map { try Self($0) }
        }
    }

    package static func detail(id: Int64, path: String = ArcDatabase.resolvePath()) throws -> Self {
        try read(path: path) { db in
            guard try db.tableExists("tracker_sync_conflict"),
                let row = try Row.fetchOne(
                    db,
                    sql: """
                        SELECT \(summaryColumns), local_fields FROM tracker_sync_conflict WHERE id = ?
                        """, arguments: [id])
            else {
                throw ArcError.notFound("Sync conflict \(id) not found.")
            }
            return try Self(row, fields: row["local_fields"] as String)
        }
    }

    package func localFieldsJSON() throws -> String {
        guard let localFields else { throw ArcError(.internal, "Conflict detail was not loaded.") }
        return try ArcJSON.string(localFields, pretty: true)
    }

    private static func read<T>(path: String, _ body: (Database) throws -> T) throws -> T {
        guard FileManager.default.fileExists(atPath: path) else {
            throw ArcError.notFound("No Arc database found at \(path).")
        }
        do {
            var configuration = ArcDatabase.configuration()
            // Recovery must not create or migrate a tracker just to inspect its conflicts.
            configuration.readonly = true
            let queue = try DatabaseQueue(path: path, configuration: configuration)
            return try queue.read { db in
                guard try !ArcDatabase.makeMigrator().hasBeenSuperseded(db) else { throw ArcError.schemaTooNew() }
                return try body(db)
            }
        } catch {
            throw ArcError.wrapping(error)
        }
    }
}
