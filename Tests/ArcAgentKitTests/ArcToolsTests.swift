import ArcCore
import Foundation
import Testing

@testable import ArcAgentKit

@Suite struct ArcToolsTests {
    private func operations() throws -> ArcOperations {
        ArcOperations(store: try ArcStore(path: temporaryDatabasePath()), didWrite: {})
    }

    private func call(_ name: String, _ arguments: [String: Any] = [:], _ operations: ArcOperations) async throws -> (
        ToolOutcome, Any
    ) {
        let data = try JSONSerialization.data(withJSONObject: arguments)
        let outcome = await ArcTools.call(name, arguments: data, operations: operations)
        let parsed = try JSONSerialization.jsonObject(with: Data(outcome.text.utf8), options: [.fragmentsAllowed])
        return (outcome, parsed)
    }

    @Test func exposesExactlyTheSpecifiedToolsAndNoDelete() {
        #expect(
            ArcTools.all.map(\.name) == [
                "list_projects", "create_project", "list_milestones", "create_milestone", "list_tickets", "get_ticket",
                "create_ticket", "update_ticket", "add_comment",
                "add_relation", "remove_relation", "add_link",
            ])
        #expect(!ArcTools.all.contains { $0.name.contains("delete") })
    }

    @Test func labelsMilestonesRelationsAndLinksFlowThroughTools() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        _ = try await call("create_milestone", ["project": "API", "name": "Beta"], ops)
        let (_, first) = try await call(
            "create_ticket", ["title": "A", "project": "API", "labels": ["Bug", "mobile"], "milestone": "beta"], ops)
        let created = try #require(first as? [String: Any])
        #expect((created["labels"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["Bug", "mobile"])
        #expect(created["milestone"] as? String == "Beta")
        _ = try await call("create_ticket", ["title": "B", "project": "API"], ops)

        let (blockOutcome, blocked) = try await call(
            "add_relation", ["ticket": "ARC-1", "relation": "blocks", "other": "ARC-2"], ops)
        #expect(!blockOutcome.isError)
        #expect(
            (((blocked as? [String: Any])?["relations"] as? [String: Any])?["blocks"] as? [[String: Any]])?.first?[
                "identifier"] as? String == "ARC-2")
        let (_, other) = try await call("get_ticket", ["ticket": "ARC-2"], ops)
        #expect((other as? [String: Any])?["blocked"] as? Bool == true)

        let (cycle, _) = try await call(
            "add_relation", ["ticket": "ARC-1", "relation": "blocked_by", "other": "ARC-2"], ops)
        #expect(cycle.isError, "a blocking cycle must be rejected")
        let (bad, _) = try await call(
            "add_relation", ["ticket": "ARC-1", "relation": "friends_with", "other": "ARC-2"], ops)
        #expect(bad.isError)
        _ = try await call("remove_relation", ["ticket": "ARC-1", "relation": "blocks", "other": "ARC-2"], ops)
        let (_, after) = try await call("get_ticket", ["ticket": "ARC-2"], ops)
        #expect((after as? [String: Any])?["blocked"] as? Bool == false)

        let (_, linked) = try await call(
            "add_link", ["ticket": "ARC-1", "url": "https://github.com/x/y/pull/1", "title": "PR"], ops)
        #expect(((linked as? [String: Any])?["attachments"] as? [[String: Any]])?.first?["title"] as? String == "PR")

        let (_, replaced) = try await call(
            "update_ticket", ["ticket": "ARC-1", "labels": ["only"], "milestone": "none"], ops)
        #expect((replaced as? [String: Any])?["milestone"] is NSNull)
        #expect(((replaced as? [String: Any])?["labels"] as? [[String: Any]])?.count == 1)
        let (_, byLabel) = try await call("list_tickets", ["label": "ONLY"], ops)
        #expect((byLabel as? [[String: Any]])?.count == 1)
        let (unknown, _) = try await call("list_tickets", ["label": "nope"], ops)
        #expect(unknown.isError)
    }

    @Test func everyToolDocumentsEveryParameter() throws {
        for tool in ArcTools.all {
            #expect(!tool.description.isEmpty)
            let schema = try #require(tool.inputSchema.objectValue)
            #expect(schema["type"]?.stringValue == "object")
            let properties = try #require(schema["properties"]?.objectValue)
            for (name, definition) in properties {
                let description = definition.objectValue?["description"]?.stringValue
                #expect(description?.isEmpty == false, "\(tool.name).\(name) has no description")
            }
            for required in schema["required"]?.arrayValue ?? [] {
                #expect(properties[required.stringValue ?? ""] != nil, "\(tool.name) requires unknown '\(required)'")
            }
        }
        let listTickets = try #require(
            ArcTools.tool(named: "list_tickets")?.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(
            Set(listTickets.keys) == [
                "project", "status", "priority", "parent", "label", "milestone", "waiting_on", "query",
                "include_closed", "limit",
            ])
        let addComment = try #require(
            ArcTools.tool(named: "add_comment")?.inputSchema.objectValue?["properties"]?.objectValue)
        #expect(Set(addComment.keys) == ["ticket", "body", "agent"])
    }

    @Test func createListGetUpdateAndCommentFlow() async throws {
        let ops = try operations()
        let (projectOutcome, project) = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        #expect(!projectOutcome.isError)
        #expect((project as? [String: Any])?["name"] as? String == "API")

        let (createOutcome, created) = try await call(
            "create_ticket", ["title": "Add OAuth", "project": "api", "priority": "high"], ops)
        #expect(!createOutcome.isError)
        #expect((created as? [String: Any])?["identifier"] as? String == "ARC-1")

        let (_, projects) = try await call("list_projects", [:], ops)
        #expect((projects as? [[String: Any]])?.count == 1)

        let (_, updated) = try await call("update_ticket", ["ticket": "arc-1", "status": "In Progress"], ops)
        #expect((updated as? [String: Any])?["status"] as? String == "in_progress")

        let (commentOutcome, comment) = try await call(
            "add_comment",
            ["ticket": "1", "body": "Working on it", "agent": "Engineer"],
            ops
        )
        #expect(!commentOutcome.isError)
        let createdComment = try #require((comment as? [String: Any])?["comment"] as? [String: Any])
        #expect(createdComment["author"] as? String == "agent")
        #expect(createdComment["authorName"] as? String == "Engineer")
        _ = try await call("add_comment", ["ticket": "1", "body": "Unnamed note"], ops)

        let (_, ticket) = try await call("get_ticket", ["ticket": "ARC-1"], ops)
        let fields = try #require(ticket as? [String: Any])
        let comments = try #require(fields["comments"] as? [[String: Any]])
        #expect(comments.count == 2)
        #expect(comments.map { $0["authorName"] as? String } == ["Engineer", nil])
        #expect(fields["description"] as? String == "")

        let (_, listed) = try await call("list_tickets", ["project": "API", "status": "in_progress"], ops)
        #expect((listed as? [[String: Any]])?.map { $0["identifier"] as? String } == ["ARC-1"])
    }

    @Test func waitingOnFlowsThroughTools() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        let (_, created) = try await call(
            "create_ticket", ["title": "Ask", "project": "API", "waiting_on": "user"], ops)
        #expect((created as? [String: Any])?["waitingOn"] as? String == "user")
        _ = try await call("create_ticket", ["title": "Other", "project": "API"], ops)

        let (_, listed) = try await call("list_tickets", ["waiting_on": "user"], ops)
        let rows = try #require(listed as? [[String: Any]])
        #expect(rows.map { $0["identifier"] as? String } == ["ARC-1"])
        #expect(rows.first?["waitingOn"] as? String == "user")
        let (_, unrelated) = try await call("list_tickets", [:], ops)
        #expect((unrelated as? [[String: Any]])?.first?["waitingOn"] is NSNull)

        let (_, flagged) = try await call(
            "update_ticket", ["ticket": "ARC-2", "waiting_on": "user", "status": "in_review"], ops)
        #expect((flagged as? [String: Any])?["waitingOn"] as? String == "user")
        let (_, cleared) = try await call("update_ticket", ["ticket": "ARC-2", "waiting_on": "none"], ops)
        #expect((cleared as? [String: Any])?["waitingOn"] is NSNull)

        let (closed, _) = try await call(
            "update_ticket", ["ticket": "ARC-1", "status": "done", "waiting_on": "user"], ops)
        #expect(closed.isError)
        let (bad, _) = try await call("update_ticket", ["ticket": "ARC-1", "waiting_on": "robot"], ops)
        #expect(bad.isError)
        let (filter, _) = try await call("list_tickets", ["waiting_on": "none"], ops)
        #expect(filter.isError)
    }

    @Test func milestoneToolsReturnDetailsAndValidateArguments() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        _ = try await call("create_project", ["name": "Other", "prefix": "ARC"], ops)
        let (_, empty) = try await call("list_milestones", ["project": "api"], ops)
        #expect((empty as? [Any])?.isEmpty == true)

        let (outcome, body) = try await call(
            "create_milestone",
            [
                "project": "api", "name": " Beta ", "description": "Release testing", "target": "2026-12-31",
            ], ops)
        #expect(!outcome.isError)
        let milestone = try #require(body as? [String: Any])
        #expect(milestone["id"] as? String != nil)
        #expect(milestone["name"] as? String == "Beta")
        #expect(milestone["description"] as? String == "Release testing")
        #expect((milestone["targetDate"] as? String)?.hasPrefix("2026-12-31") == true)
        let (_, listed) = try await call("list_milestones", ["project": "API"], ops)
        #expect((listed as? [[String: Any]])?.first?["id"] as? String == milestone["id"] as? String)
        let (_, other) = try await call("list_milestones", ["project": "Other"], ops)
        #expect((other as? [Any])?.isEmpty == true)
        let (_, minimal) = try await call("create_milestone", ["project": "API", "name": "Later"], ops)
        #expect((minimal as? [String: Any])?["targetDate"] == nil)
        #expect((minimal as? [String: Any])?["description"] as? String == "")

        for (tool, arguments, code, message) in [
            ("list_milestones", [:], "invalid_argument", "project"),
            ("create_milestone", ["project": "API"], "invalid_argument", "name"),
            ("list_milestones", ["project": "Missing"], "not_found", "API"),
            ("create_milestone", ["project": "Missing", "name": "Beta"], "not_found", "Missing"),
            ("create_milestone", ["project": "API", "name": "  "], "invalid_argument", "name"),
            (
                "create_milestone", ["project": "API", "name": "Bad", "target": "2026-02-30"], "invalid_argument",
                "date"
            ),
            ("create_milestone", ["project": "API", "name": "Bad", "target": "tomorrow"], "invalid_argument", "date"),
        ] as [(String, [String: Any], String, String)] {
            let (failure, body) = try await call(tool, arguments, ops)
            #expect(failure.isError)
            let error = try #require((body as? [String: Any])?["error"] as? [String: Any])
            #expect(error["code"] as? String == code)
            #expect((error["message"] as? String)?.contains(message) == true)
        }
        let (wrongType, _) = try await call("create_milestone", ["project": "API", "name": "Bad", "target": 42], ops)
        #expect(wrongType.isError)
    }

    @Test func includeClosedDefaultsToFalse() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        _ = try await call("create_ticket", ["title": "open", "project": "API"], ops)
        _ = try await call("create_ticket", ["title": "closed", "project": "API", "status": "done"], ops)

        let (_, open) = try await call("list_tickets", [:], ops)
        #expect((open as? [[String: Any]])?.count == 1)
        let (_, all) = try await call("list_tickets", ["include_closed": true], ops)
        #expect((all as? [[String: Any]])?.count == 2)
        let (_, statusList) = try await call("list_tickets", ["status": ["todo", "done"]], ops)
        #expect((statusList as? [[String: Any]])?.count == 2)
    }

    @Test func parentCycleIsAnError() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        _ = try await call("create_ticket", ["title": "Top", "project": "API"], ops)
        _ = try await call("create_ticket", ["title": "Child", "parent": "ARC-1"], ops)
        let (outcome, body) = try await call("update_ticket", ["ticket": "ARC-1", "parent": "ARC-2"], ops)
        #expect(outcome.isError)
        let error = try #require((body as? [String: Any])?["error"] as? [String: Any])
        #expect(error["code"] as? String == "invalid_argument")
        #expect((error["message"] as? String)?.contains("descendant") == true)
    }

    @Test func importedKeysResolve() async throws {
        let ops = try operations()
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        let (outcome, body) = try await call("get_ticket", ["ticket": "FIC-123"], ops)
        #expect(outcome.isError)
        #expect(
            ((body as? [String: Any])?["error"] as? [String: Any])?["message"] as? String == "Ticket FIC-123 not found."
        )
    }

    @Test func argumentProblemsAreReportedNotThrown() async throws {
        let ops = try operations()
        let (missing, missingBody) = try await call("create_ticket", [:], ops)
        #expect(missing.isError)
        #expect(
            ((missingBody as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                == "Missing required argument 'title'.")

        let (wrongType, _) = try await call("create_project", ["name": 5], ops)
        #expect(wrongType.isError)

        let (unknownTool, _) = try await call("delete_ticket", ["ticket": "ARC-1"], ops)
        #expect(unknownTool.isError)

        let (notFound, notFoundBody) = try await call("get_ticket", ["ticket": "ARC-404"], ops)
        #expect(notFound.isError)
        #expect(((notFoundBody as? [String: Any])?["error"] as? [String: Any])?["code"] as? String == "not_found")

        let empty = await ArcTools.call("list_projects", arguments: Data(), operations: ops)
        #expect(!empty.isError, "an empty argument payload counts as {}")
    }

    @Test func writesNotifyButReadsDoNot() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func bump() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let counter = Counter()
        let ops = ArcOperations(store: try ArcStore(path: temporaryDatabasePath()), didWrite: { counter.bump() })
        _ = try await call("create_project", ["name": "API", "prefix": "ARC"], ops)
        _ = try await call("create_ticket", ["title": "T", "project": "API"], ops)
        _ = try await call("list_tickets", [:], ops)
        _ = try await call("get_ticket", ["ticket": "1"], ops)
        _ = try await call("add_comment", ["ticket": "1", "body": "x"], ops)
        #expect(counter.count == 3)
    }
}
