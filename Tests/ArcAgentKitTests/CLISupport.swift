import Foundation
import Testing

@testable import ArcCore

struct CLIResult {
    var status: Int32
    var stdout: String
    var stderr: String

    func json() throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(stdout.utf8))
        return try #require(object as? [String: Any])
    }

    func jsonArray() throws -> [[String: Any]] {
        let object = try JSONSerialization.jsonObject(with: Data(stdout.utf8))
        return try #require(object as? [[String: Any]])
    }
}

/// Where `swift build` puts the `arc` executable for this package.
let arcExecutableURL: URL = {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return root.appendingPathComponent(".build/debug/arc")
}()

func temporaryDatabasePath() -> String {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("arc-cli-tests-\(UUID().uuidString)")
        .appendingPathComponent("arc.sqlite")
        .path
}

/// Prepare legacy keys before enrollment, then let the CLI or MCP create temporary tickets normally.
func ticketReferenceFixture(path: String) async throws -> ArcStore {
    let store = try ArcStore(path: path)
    let project = try await store.createProject(name: "Website", ticketPrefix: "ARC")
    _ = try await store.createTicket(NewTicket(title: "Legacy ARC", projectId: project.id))
    let imported = try await store.createTicket(NewTicket(title: "Imported", projectId: project.id))
    try await store.write { db in
        try db.execute(
            sql: "UPDATE ticket SET prefix = 'FIC', number = 7, external_id = 'test:import' WHERE id = ?",
            arguments: [imported.id])
        try db.execute(
            sql: "INSERT INTO meta (key, value) VALUES ('sync_tracker_id', ?)", arguments: [UUID().uuidString])
    }
    return store
}

/// Creates the two persisted namespaces; engine materialization itself is covered with the fake zone in ArcCoreTests.
func collidingTempReferences(path: String) async throws -> (ArcStore, Ticket, String) {
    let store = try await ticketReferenceFixture(path: path)
    let project = try await store.resolveProject("Website")
    let local = try await store.createTicket(NewTicket(title: "Local", projectId: project.id))
    let importedID = UUID().uuidString
    try await store.write { db in
        try db.execute(
            sql: """
                INSERT INTO ticket (id, prefix, number, project_id, title, status, priority, sort_key, created_at, updated_at, external_id)
                VALUES (?, 'TEMP', 1, ?, 'Linear', 'todo', 0, 0, 1, 1, 'linear:issue:fixture')
                """, arguments: [importedID, project.id])
    }
    return (store, local, importedID)
}

/// Runs the built `arc` binary against an isolated database.
@discardableResult
/// Change notifications are suppressed unless `notify` is true, so parallel tests do not wake each other's listeners.
func runArc(_ arguments: [String], db: String, stdin: String? = nil, home: String? = nil, notify: Bool = false) throws
    -> CLIResult
{
    let process = Process()
    process.executableURL = arcExecutableURL
    process.arguments = arguments
    var environment = ProcessInfo.processInfo.environment
    environment["ARC_DB_PATH"] = db
    if !notify { environment["ARC_NO_NOTIFY"] = "1" }
    if let home { environment["HOME"] = home }
    process.environment = environment

    // Output goes to files rather than pipes: no reader threads, and no deadlock on large output.
    let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("arc-run-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: scratch) }
    let outURL = scratch.appendingPathComponent("stdout")
    let errURL = scratch.appendingPathComponent("stderr")
    FileManager.default.createFile(atPath: outURL.path, contents: nil)
    FileManager.default.createFile(atPath: errURL.path, contents: nil)
    let out = try FileHandle(forWritingTo: outURL)
    let err = try FileHandle(forWritingTo: errURL)
    let input = Pipe()
    process.standardOutput = out
    process.standardError = err
    process.standardInput = input

    try process.run()
    try out.close()
    try err.close()
    try input.fileHandleForReading.close()
    if let stdin { input.fileHandleForWriting.write(Data(stdin.utf8)) }
    try input.fileHandleForWriting.close()
    process.waitUntilExit()

    return CLIResult(
        status: process.terminationStatus,
        stdout: String(decoding: try Data(contentsOf: outURL), as: UTF8.self),
        stderr: String(decoding: try Data(contentsOf: errURL), as: UTF8.self)
    )
}
