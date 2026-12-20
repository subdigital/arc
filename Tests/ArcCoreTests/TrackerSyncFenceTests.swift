import Foundation
import GRDB
import Testing

@testable import ArcCore

@Suite struct TrackerSyncFenceTests {
    @Test func accountInvalidationDuringSQLiteTransactionRollsBackBeforeCommit() async throws {
        let path = temporaryDatabasePath()
        let store = try ArcStore(path: path)
        defer { try? FileManager.default.removeItem(at: URL(filePath: path).deletingLastPathComponent()) }
        let fence = TrackerSyncFence()
        let active = fence.lease()
        await #expect(throws: CancellationError.self) {
            try await active.write(to: store) { db in
                try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('fake_receipt', 'stale')")
                fence.invalidate()
            }
        }
        let replacementLease = fence.lease()
        try await replacementLease.write(to: store) { db in
            let existing = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'fake_receipt'")
            #expect(existing == nil)
            try db.execute(sql: "INSERT INTO meta (key, value) VALUES ('fake_receipt', 'current')")
        }
        let receipt = try await store.pool.read { db in
            try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'fake_receipt'")
        }
        #expect(receipt == "current")
    }
}
