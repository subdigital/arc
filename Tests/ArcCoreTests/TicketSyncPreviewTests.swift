import Foundation
import Testing

@testable import ArcCore

@Suite struct TicketSyncPreviewTests {
    @Test func committedTicketSurvivesRestartsAndDoesNotEcho() async throws {
        let sourcePath = temporaryDatabasePath()
        let destinationPath = temporaryDatabasePath()
        try await ArcStore(path: sourcePath).bindTicketSyncPreview(to: "shared")
        try await ArcStore(path: destinationPath).bindTicketSyncPreview(to: "shared")
        let writer = try ArcStore(path: sourcePath)
        let project = try await writer.createProject(name: "Preview", ticketPrefix: "ARC")
        let ticket = try await writer.task("CLI ticket", in: project)
        _ = try await writer.child("Not in the preview", of: ticket)

        let source = try ArcStore(path: sourcePath)
        let pending = try await source.pendingTicketSyncPreviewRecords()
        #expect(pending.map(\.ticket.id) == [ticket.id])
        let bytes = try JSONEncoder().encode(try #require(pending.first))
        let record = try JSONDecoder().decode(TicketSyncPreviewRecord.self, from: bytes)
        let destination = try ArcStore(path: destinationPath)
        #expect(try await destination.applyTicketSyncPreviewRecord(record))
        try await source.acknowledgeTicketSyncPreviewUpload(ticketID: ticket.id)

        let reopened = try ArcStore(path: destinationPath)
        #expect(try await reopened.resolveTicket(ticket.identifier).id == ticket.id)
        #expect(try await reopened.project(id: project.id).name == "Preview")
        #expect(try await reopened.pendingTicketSyncPreviewRecords().isEmpty)
        #expect(try await ArcStore(path: sourcePath).pendingTicketSyncPreviewRecords().isEmpty)
        #expect(try await reopened.applyTicketSyncPreviewRecord(record) == false)
        #expect(try await reopened.task("Created later", in: project).identifier != ticket.identifier)
        try await reopened.deleteTicket(id: ticket.id)
        #expect(try await reopened.applyTicketSyncPreviewRecord(record) == false)
    }

    @Test func rejectsChangingScopeAndCannotBindExistingDatabase() async throws {
        let store = try makeStore()
        try await store.bindTicketSyncPreview(to: "original")
        try await store.bindTicketSyncPreview(to: "original")
        await #expect(throws: ArcError.self) {
            try await store.bindTicketSyncPreview(to: "different account")
        }
        let existing = try makeStore()
        _ = try await existing.createProject(name: "Real project", ticketPrefix: "ARC")
        await #expect(throws: ArcError.self) {
            try await existing.bindTicketSyncPreview(to: "original")
        }
    }

    @Test func collisionDoesNotOverwriteLocalTicketOrImportPartialProject() async throws {
        let source = try makeStore()
        let target = try makeStore()
        let remoteProject = try await source.createProject(name: "Remote", ticketPrefix: "ARC")
        let localProject = try await target.createProject(name: "Local", ticketPrefix: "ARC")
        _ = try await source.task("Remote ticket", in: remoteProject)
        let localTicket = try await target.task("Local ticket", in: localProject)
        let records = try await source.pendingTicketSyncPreviewRecords()
        let record = try #require(records.first)
        await #expect(throws: ArcError.self) {
            try await target.applyTicketSyncPreviewRecord(record)
        }
        #expect(try await target.resolveTicket("ARC-1").id == localTicket.id)
        #expect(try await target.projects().map(\.id) == [localProject.id])
    }
}
