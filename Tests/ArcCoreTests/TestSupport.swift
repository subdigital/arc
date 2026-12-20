import Foundation
import GRDB

@testable import ArcCore

func temporaryDatabasePath() -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("arc-tests-\(UUID().uuidString)")
        .appendingPathComponent("arc.sqlite")
        .path
}

func makeStore(now: @escaping @Sendable () -> Date = { Date() }) throws -> ArcStore {
    try ArcStore(path: temporaryDatabasePath(), now: now)
}

/// A clock the tests can advance.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) { current = start }

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval = 60) { lock.withLock { current = current.addingTimeInterval(seconds) } }
    var callback: @Sendable () -> Date { { [self] in now } }
}

extension ArcStore {
    func setSyncTrackerIDForTesting(_ id: UUID = UUID()) async throws {
        try await pool.write { db in
            try db.execute(
                sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [id.uuidString])
        }
    }

    @discardableResult
    func task(_ title: String, in project: Project, status: TicketStatus = .todo, parent: Ticket? = nil) async throws
        -> Ticket
    {
        try await createTicket(NewTicket(title: title, projectId: project.id, parentId: parent?.id, status: status))
    }

    /// A child of `parent`, in the parent's project.
    @discardableResult
    func child(_ title: String, of parent: Ticket) async throws -> Ticket {
        try await createTicket(NewTicket(title: title, parentId: parent.id))
    }

    func order(of status: TicketStatus) async throws -> [Int] {
        try await tickets(matching: TicketQuery(statuses: [status])).map(\.ticket.number)
    }
}
