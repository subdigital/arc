import Foundation
import GRDB
import Testing

@testable import ArcCore

/// Synced databases number tickets from blocks of 50 reserved per prefix, so a create returns its final key even
/// offline, and a move can renumber a ticket without a global counter.
@Suite(.timeLimit(.minutes(1))) struct SyncedTicketNumberTests {
    private let scope = TrackerSyncScope(
        trackerID: UUID(), container: "fixture", environment: "Development", account: "fixture")

    @Test func aCreateWithoutNumbersIssuesTempAndTheWorkerPromotesItFromAFreshBlock() async throws {
        let (store, _, cloud) = try await replicas()
        let gifty = try await store.createProject(name: "Gifty")
        let first = try await store.task("First", in: gifty)
        #expect(first.prefix == "TEMP")  // no sync worker is running, so there is nobody to wait for
        try await sync(store, cloud)

        let promoted = try await store.ticket(id: first.id)
        #expect(promoted.identifier == "GIFT-1")
        #expect(try await store.resolveTicket(first.identifier).id == first.id)  // the TEMP key still resolves
        let advances = await cloud.prefixAdvances
        #expect(advances.map(\.prefix) == ["GIFT"] && advances.map(\.highWater) == [50])
        let record = try #require(await cloud.storedRecord(for: .init(kind: .ticket, id: first.id)))
        #expect(record.body.fields?.contains(#""prefix":"GIFT""#) == true && record.body.fields?.contains("TEMP") == false)

        // The block now serves creates directly, with no worker involved.
        let second = try await store.task("Second", in: gifty)
        #expect(second.identifier == "GIFT-2")
    }

    @Test func aBlockIsTopedUpWhenFewerThanTenNumbersRemain() async throws {
        let (store, _, cloud) = try await replicas()
        let gifty = try await store.createProject(name: "Gifty")
        try await store.prepareTicketNumbers(projectId: gifty.id)
        try await sync(store, cloud)
        #expect(try await store.read { try ArcStore.remainingNumbers($0, prefix: "GIFT") } == 50)

        for _ in 0..<40 { _ = try await store.task("Filler", in: gifty) }
        #expect(try await store.read { try ArcStore.remainingNumbers($0, prefix: "GIFT") } == 10)
        #expect(try await store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ticket_number_request") } == 0)
        let last = try await store.task("Trigger", in: gifty)
        #expect(last.identifier == "GIFT-41")
        #expect(try await store.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ticket_number_request") } == 1)

        try await sync(store, cloud)
        #expect(try await store.read { try ArcStore.remainingNumbers($0, prefix: "GIFT") } == 59)
        #expect(await cloud.prefixAdvances.map(\.highWater) == [50, 100])
    }

    @Test func twoDevicesReserveDisjointBlocksAndSyncTheProjectPrefix() async throws {
        let (a, b, cloud) = try await replicas()
        let project = try await a.createProject(name: "Gifty", ticketPrefix: "GFT")
        try await sync(a, cloud)
        try await sync(b, cloud)
        #expect(try await b.ticketPrefix(projectId: project.id) == "GFT")

        try await a.prepareTicketNumbers(projectId: project.id)
        try await sync(a, cloud)
        try await b.prepareTicketNumbers(projectId: project.id)
        try await sync(b, cloud)

        var keys: [String] = []
        for index in 0..<3 {
            keys.append(try await a.task("A\(index)", in: project).identifier)
            keys.append(try await b.task("B\(index)", in: project).identifier)
        }
        try await sync(a, cloud)
        try await sync(b, cloud)
        try await sync(a, cloud)
        #expect(Set(keys).count == 6)
        #expect(keys == ["GFT-1", "GFT-51", "GFT-2", "GFT-52", "GFT-3", "GFT-53"])
        #expect(try await a.ticketIdentifiers() == b.ticketIdentifiers())
    }

    @Test func changingAPrefixSyncsToOtherDevicesAndOnlyAffectsNewTickets() async throws {
        let (a, b, cloud) = try await replicas()
        let project = try await a.createProject(name: "Gifty")
        try await a.prepareTicketNumbers(projectId: project.id)
        try await sync(a, cloud)
        let before = try await a.task("Before", in: project)
        try await a.setTicketPrefix(projectId: project.id, prefix: "PRZ")
        try await a.prepareTicketNumbers(projectId: project.id)
        try await sync(a, cloud)
        try await sync(b, cloud)
        #expect(try await b.ticketPrefix(projectId: project.id) == "PRZ")
        #expect(try await b.ticket(id: before.id).identifier == "GIFT-1")
    }

    @Test func movingRenumbersFromTheDestinationBlockAndTheOldKeyStillResolvesOnBothDevices() async throws {
        let (a, b, cloud) = try await replicas()
        let arc = try await a.createProject(name: "Arc")
        let gifty = try await a.createProject(name: "Gifty")
        try await a.prepareTicketNumbers(projectId: arc.id)
        try await sync(a, cloud)
        let ticket = try await a.task("Moves", in: arc)
        #expect(ticket.identifier == "ARC-1")
        try await sync(a, cloud)
        try await sync(b, cloud)

        // No GIFT numbers are reserved yet: the move is blocked and a block is requested.
        await #expect(throws: ArcError.self) { try await a.previewRenumber(ticketId: ticket.id, toProject: gifty.id) }
        await #expect(throws: ArcError.self) {
            try await a.updateTicket(id: ticket.id, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        }
        #expect(try await a.ticket(id: ticket.id).identifier == "ARC-1")
        try await sync(a, cloud)

        #expect(try await a.previewRenumber(ticketId: ticket.id, toProject: gifty.id) == "GIFT-1")
        let moved = try await a.updateTicket(id: ticket.id, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        #expect(moved.identifier == "GIFT-1")
        try await sync(a, cloud)
        try await sync(b, cloud)

        let issues = try await b.read {
            try Optional<String>.fetchAll($0, sql: "SELECT apply_issue FROM tracker_sync_inbox")
        }
        let remote = try await b.ticket(id: ticket.id)
        #expect(remote.identifier == "GIFT-1" && remote.projectId == gifty.id, "\(issues)")
        #expect(try await b.resolveTicket("ARC-1").id == ticket.id)
        #expect(try await a.resolveTicket("ARC-1").id == ticket.id)
        #expect(try await b.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
    }

    @Test func offlineMovesToDifferentProjectsKeepTheWinningProjectsKeyAndAliasTheLosingKey() async throws {
        let (a, b, cloud) = try await replicas()
        let arc = try await a.createProject(name: "Arc")
        let gifty = try await a.createProject(name: "Gifty")
        let zeta = try await a.createProject(name: "Zeta")
        for project in [arc, gifty, zeta] { try await a.prepareTicketNumbers(projectId: project.id) }
        try await sync(a, cloud)
        let ticket = try await a.task("Contested", in: arc)
        try await sync(a, cloud)
        try await sync(b, cloud)
        for project in [gifty, zeta] { try await b.prepareTicketNumbers(projectId: project.id) }
        try await sync(b, cloud)

        // Both devices go offline and move the same ticket to different projects.
        let movedByA = try await a.updateTicket(
            id: ticket.id, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        let movedByB = try await b.updateTicket(
            id: ticket.id, TicketPatch(projectId: zeta.id, renumberOnMove: true))
        #expect(movedByA.identifier == "GIFT-1" && movedByB.identifier == "ZETA-51")
        #expect(try await a.resolveTicket("ARC-1").id == b.resolveTicket("ARC-1").id)

        try await sync(a, cloud)  // a's move reaches the cloud first
        try await sync(b, cloud)
        try await sync(a, cloud)

        for store in [a, b] {
            let converged = try await store.ticket(id: ticket.id)
            // The key travels with the project field as one unit: the winning project's key wins.
            #expect(converged.projectId == gifty.id && converged.identifier == "GIFT-1")
            #expect(try await store.resolveTicket("ARC-1").id == ticket.id)
            #expect(try await store.read { try TrackerSyncStorage.pendingChanges($0).isEmpty })
        }
        // The losing key resolves on every device, including the one that never issued it.
        for store in [a, b] {
            #expect(try await store.resolveTicket("ZETA-51").id == ticket.id)
            #expect(try await store.resolveTicket("ZETA-51").identifier == "GIFT-1")
        }
    }

    @Test func aLocalMoveThatLosesToAnUnrelatedRemoteEditStillMatchesItsProjectsKey() async throws {
        let (a, b, cloud) = try await replicas()
        let arc = try await a.createProject(name: "Arc")
        let gifty = try await a.createProject(name: "Gifty")
        let parent = try await { () async throws -> Ticket in
            try await a.prepareTicketNumbers(projectId: arc.id)
            try await a.prepareTicketNumbers(projectId: gifty.id)
            try await sync(a, cloud)
            return try await a.task("Parent", in: arc)
        }()
        let child = try await a.task("Child", in: arc)
        try await sync(a, cloud)
        try await sync(b, cloud)
        try await b.prepareTicketNumbers(projectId: gifty.id)
        try await sync(b, cloud)

        // a re-parents the child (a hierarchy change); b moves it to another project (hierarchy plus key).
        _ = try await a.updateTicket(id: child.id, TicketPatch(parentId: .set(parent.id)))
        _ = try await b.updateTicket(id: child.id, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        try await sync(a, cloud)
        try await sync(b, cloud)
        try await sync(a, cloud)

        for store in [a, b] {
            let converged = try await store.ticket(id: child.id)
            let prefixes = try await store.ticketPrefixes()
            #expect(converged.prefix == prefixes[converged.projectId])
        }
        #expect(try await a.ticket(id: child.id).identifier == b.ticket(id: child.id).identifier)
    }

    @Test func importedTicketsCanBeRenumberedOnAMoveInSyncedAndLocalDatabases() async throws {
        // Local database: the imported key (FIC-123) is replaced and keeps resolving.
        let local = try makeStore()
        let arc = try await local.createProject(name: "Arc")
        let gifty = try await local.createProject(name: "Gifty")
        try await insertImported(into: local, projectID: arc.id)
        #expect(try await local.previewRenumber(ticketId: Self.importedID, toProject: gifty.id) == "GIFT-1")
        let renumbered = try await local.updateTicket(
            id: Self.importedID, TicketPatch(projectId: gifty.id, renumberOnMove: true))
        #expect(renumbered.identifier == "GIFT-1" && renumbered.externalId == "linear:imported")
        #expect(try await local.resolveTicket("FIC-123").id == Self.importedID)

        // Synced database: the new key comes from the destination block and reaches the other device.
        let (a, b, cloud) = try await replicas()
        let syncedArc = try await a.createProject(name: "Arc")
        let syncedGifty = try await a.createProject(name: "Gifty")
        try await a.prepareTicketNumbers(projectId: syncedGifty.id)
        try await sync(a, cloud)
        try await insertImported(into: a, projectID: syncedArc.id)
        try await sync(a, cloud)
        try await sync(b, cloud)
        #expect(try await b.ticket(id: Self.importedID).identifier == "FIC-123")

        let moved = try await a.updateTicket(
            id: Self.importedID, TicketPatch(projectId: syncedGifty.id, renumberOnMove: true))
        #expect(moved.identifier == "GIFT-1")
        try await sync(a, cloud)
        try await sync(b, cloud)
        let remote = try await b.ticket(id: Self.importedID)
        #expect(remote.identifier == "GIFT-1" && remote.externalId == "linear:imported")
        #expect(try await b.resolveTicket("FIC-123").id == Self.importedID)
    }

    // MARK: Helpers

    private static let importedID = "7C9E6679-7425-40DE-944B-E07FC1F90AE7"

    private func replicas() async throws -> (ArcStore, ArcStore, FakeTrackerSyncTransport) {
        let first = try makeStore()
        let second = try makeStore()
        try await first.setSyncTrackerIDForTesting(scope.trackerID)
        try await second.setSyncTrackerIDForTesting(scope.trackerID)
        let cloud = FakeTrackerSyncTransport(scope: scope)
        // Enrollment creates the original shared counter, which the ARC prefix continues.
        _ = try await cloud.reserveSeed(id: UUID(), highWater: 0)
        return (first, second, cloud)
    }

    private func sync(_ store: ArcStore, _ cloud: FakeTrackerSyncTransport) async throws {
        try await TrackerSyncWorker(store: store, transport: cloud, allowInitialCounterCreation: true).syncOnce()
    }

    private func insertImported(into store: ArcStore, projectID: String) async throws {
        try await store.pool.write { db in
            try db.execute(
                sql: """
                    INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at, external_id)
                    VALUES (?, 'FIC', 123, ?, 'Imported', 'todo', 0, 0, 1, 1, 'linear:imported')
                    """, arguments: [Self.importedID, projectID])
        }
    }
}
