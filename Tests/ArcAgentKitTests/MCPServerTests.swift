import Foundation
import Testing

@testable import ArcCore

/// Drives `arc mcp` over real pipes, one JSON-RPC message per line.
final class MCPSession: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var nextID = 1
    private(set) var rawLines: [String] = []

    init(db: String) throws {
        signal(SIGPIPE, SIG_IGN)  // a dead server should fail the test, not kill the runner
        process.executableURL = arcExecutableURL
        process.arguments = ["mcp"]
        var environment = ProcessInfo.processInfo.environment
        environment["ARC_DB_PATH"] = db
        environment["ARC_NO_NOTIFY"] = "1"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        try output.fileHandleForWriting.close()
        try input.fileHandleForReading.close()
        // A hung server must fail the test rather than block the run.
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [process] in
            if process.isRunning { process.terminate() }
        }
    }

    func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try input.fileHandleForWriting.write(contentsOf: data)
    }

    private func readLine() throws -> String? {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer.removeSubrange(buffer.startIndex...newline)
                return String(decoding: line, as: UTF8.self)
            }
            // availableData returns as soon as any bytes arrive; read(upToCount:) would wait for the full count.
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
    }

    /// Sends a request and returns the response with the matching id.
    func request(_ method: String, _ params: [String: Any] = [:]) throws -> [String: Any] {
        let id = nextID
        nextID += 1
        try send(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        while let line = try readLine() {
            rawLines.append(line)
            let object = try #require(
                try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "stdout line is not a JSON object: \(line)")
            if object["id"] as? Int == id { return object }
        }
        Issue.record("server closed stdout before answering \(method)")
        return [:]
    }

    func initialize() throws -> [String: Any] {
        let response = try request(
            "initialize",
            [
                "protocolVersion": "2025-03-26",
                "capabilities": [String: Any](),
                "clientInfo": ["name": "arc-tests", "version": "1"],
            ])
        try send(["jsonrpc": "2.0", "method": "notifications/initialized"])
        return response
    }

    func callTool(_ name: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let response = try request("tools/call", ["name": name, "arguments": arguments])
        let result = try #require(response["result"] as? [String: Any])
        let content = try #require((result["content"] as? [[String: Any]])?.first)
        return (content["text"] as? String ?? "", result["isError"] as? Bool ?? false)
    }

    func close() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
}

@Suite struct MCPServerTests {
    @Test func handshakeListToolsAndCallTool() throws {
        let db = temporaryDatabasePath()
        let session = try MCPSession(db: db)
        defer { session.close() }

        let initialize = try session.initialize()
        let result = try #require(initialize["result"] as? [String: Any])
        let serverInfo = try #require(result["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "arc")
        let instructions = try #require(result["instructions"] as? String)
        #expect(instructions.contains("any ticket may have a parent ticket"))
        #expect(instructions.contains("in_progress"))
        #expect(((result["capabilities"] as? [String: Any])?["tools"]) != nil)

        let list = try session.request("tools/list")
        let tools = try #require((list["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        #expect(tools.count == 12)
        #expect(
            Set(tools.compactMap { $0["name"] as? String }) == [
                "list_projects", "create_project", "list_milestones", "create_milestone", "list_tickets", "get_ticket",
                "create_ticket", "update_ticket", "add_comment",
                "add_relation", "remove_relation", "add_link",
            ])
        #expect(tools.allSatisfy { ($0["inputSchema"] as? [String: Any])?["type"] as? String == "object" })

        let project = try session.callTool("create_project", ["name": "API", "prefix": "ARC"])
        #expect(!project.isError)
        let created = try session.callTool("create_ticket", ["title": "Add OAuth", "project": "API"])
        #expect(!created.isError)
        let ticket = try #require(try JSONSerialization.jsonObject(with: Data(created.text.utf8)) as? [String: Any])
        #expect(ticket["identifier"] as? String == "ARC-1")

        // The ticket is really in the shared database.
        let namedComment = try session.callTool(
            "add_comment",
            ["ticket": "ARC-1", "body": "Implementation started", "agent": "Engineer"]
        )
        #expect(!namedComment.isError)
        _ = try session.callTool("add_comment", ["ticket": "ARC-1", "body": "Unnamed note"])

        let shown = try runArc(["show", "ARC-1", "--json"], db: db)
        #expect(shown.status == 0)
        let shownTicket = try shown.json()
        #expect(shownTicket["title"] as? String == "Add OAuth")
        let comments = try #require(shownTicket["comments"] as? [[String: Any]])
        #expect(comments.map { $0["authorName"] as? String } == ["Engineer", nil])
    }

    @Test func localTempReferencesAreAcceptedBeforeAndAfterPromotion() async throws {
        let db = temporaryDatabasePath()
        let store = try await ticketReferenceFixture(path: db)
        let session = try MCPSession(db: db)
        defer { session.close() }
        _ = try session.initialize()

        func ticket(_ tool: String, _ arguments: [String: String]) throws -> TicketDTO {
            let response = try session.callTool(tool, arguments)
            #expect(!response.isError)
            return try ArcJSON.makeDecoder().decode(TicketDTO.self, from: Data(response.text.utf8))
        }

        #expect(try ticket("get_ticket", ["ticket": "1"]).identifier == "ARC-1")
        #expect(try ticket("get_ticket", ["ticket": "fic-7"]).identifier == "FIC-7")
        #expect(try ticket("create_ticket", ["title": "Offline", "project": "Website"]).identifier == "TEMP-1")
        #expect(try ticket("create_ticket", ["title": "Child", "parent": "temp-1"]).parent?.identifier == "TEMP-1")
        #expect(try ticket("get_ticket", ["ticket": "temp-1"]).identifier == "TEMP-1")

        let temporary = try await store.resolveTicket("temp-1")
        try await store.promoteTicket(id: temporary.id, toArcNumber: 42)
        #expect(try ticket("get_ticket", ["ticket": "temp-1"]).identifier == "ARC-42")
        let updated = try ticket("update_ticket", ["ticket": "temp-2", "parent": "temp-1", "title": "Edited child"])
        #expect(updated.title == "Edited child")
        #expect(updated.parent?.identifier == "ARC-42")
        let listed = try session.callTool("list_tickets", ["parent": "temp-1"])
        #expect(!listed.isError)
        let children = try ArcJSON.makeDecoder().decode([TicketDTO].self, from: Data(listed.text.utf8))
        #expect(children.map(\.identifier) == ["TEMP-2"])
        #expect(children.first?.parent?.identifier == "ARC-42")
    }

    @Test func qualifiedTempToolsDoNotRetargetAmbiguousOrDeletedLocalAliases() async throws {
        let db = temporaryDatabasePath()
        let (store, local, imported) = try await collidingTempReferences(path: db)
        let session = try MCPSession(db: db)
        defer { session.close() }
        _ = try session.initialize()
        func get(_ reference: String) throws -> TicketDTO {
            let response = try session.callTool("get_ticket", ["ticket": reference])
            #expect(!response.isError)
            return try ArcJSON.makeDecoder().decode(TicketDTO.self, from: Data(response.text.utf8))
        }
        #expect(try get("lOcAl:tEmP-1").title == "Local")
        #expect(try get("LiNeAr:tEmP-1").title == "Linear")
        let refused = try session.callTool("update_ticket", ["ticket": "temp-1", "title": "Must not write"])
        #expect(refused.isError && refused.text.contains("local:TEMP-1 or linear:TEMP-1"))
        #expect(try await store.ticket(id: local.id).title == "Local")
        #expect(try await store.ticket(id: imported).title == "Linear")
        let qualified = try session.callTool("update_ticket", ["ticket": "linear:temp-1", "title": "Only imported"])
        #expect(!qualified.isError)
        try await store.deleteTicket(id: local.id)
        #expect(try session.callTool("get_ticket", ["ticket": "temp-1"]).isError)
        #expect(try session.callTool("get_ticket", ["ticket": "local:temp-1"]).isError)
        #expect(try get("linear:temp-1").title == "Only imported")
    }

    @Test func milestonesCanBeCreatedListedAndAssignedOverMCP() throws {
        let session = try MCPSession(db: temporaryDatabasePath())
        defer { session.close() }
        _ = try session.initialize()
        _ = try session.callTool("create_project", ["name": "API", "prefix": "ARC"])
        let created = try session.callTool(
            "create_milestone",
            [
                "project": "API", "name": "Beta", "description": "Testing", "target": "2026-12-31",
            ])
        #expect(!created.isError)
        let milestone = try ArcJSON.makeDecoder().decode(MilestoneDTO.self, from: Data(created.text.utf8))
        #expect(milestone.name == "Beta")
        #expect(milestone.description == "Testing")
        #expect(milestone.targetDate != nil)
        let listed = try session.callTool("list_milestones", ["project": "api"])
        #expect(!listed.isError)
        #expect(try ArcJSON.makeDecoder().decode([MilestoneDTO].self, from: Data(listed.text.utf8)) == [milestone])
        let ticket = try session.callTool("create_ticket", ["project": "API", "title": "Test", "milestone": "beta"])
        #expect(!ticket.isError)
        let decoded = try ArcJSON.makeDecoder().decode(TicketDTO.self, from: Data(ticket.text.utf8))
        #expect(decoded.milestone == milestone.name)
        _ = try session.callTool("update_ticket", ["ticket": decoded.identifier, "milestone": "none"])
        let updated = try session.callTool("update_ticket", ["ticket": decoded.identifier, "milestone": "Beta"])
        #expect(!updated.isError)
        #expect(
            try ArcJSON.makeDecoder().decode(TicketDTO.self, from: Data(updated.text.utf8)).milestone == milestone.name)
        let failure = try session.callTool("create_milestone", ["project": "API", "name": "Bad", "target": "invalid"])
        #expect(failure.isError)
        #expect(failure.text.contains("invalid_argument"))
    }

    @Test func toolErrorsAreMarkedAsErrors() throws {
        let session = try MCPSession(db: temporaryDatabasePath())
        defer { session.close() }
        _ = try session.initialize()
        _ = try session.callTool("create_project", ["name": "API", "prefix": "ARC"])
        _ = try session.callTool("create_ticket", ["title": "Top", "project": "API"])
        _ = try session.callTool("create_ticket", ["title": "Child", "parent": "ARC-1"])
        let failure = try session.callTool("update_ticket", ["ticket": "ARC-1", "parent": "ARC-2"])
        #expect(failure.isError)
        #expect(failure.text.contains("descendant"))
    }

    @Test func stdoutCarriesOnlyProtocolMessages() throws {
        let session = try MCPSession(db: temporaryDatabasePath())
        defer { session.close() }
        _ = try session.initialize()
        _ = try session.request("tools/list")
        _ = try session.callTool("list_projects", [:])
        #expect(!session.rawLines.isEmpty)
        for line in session.rawLines {
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            #expect(object?["jsonrpc"] as? String == "2.0", "unexpected stdout line: \(line)")
        }
    }
}
