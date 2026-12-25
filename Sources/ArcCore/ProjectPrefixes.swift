import Darwin
import Foundation
import GRDB

/// Per-project ticket key prefixes (`ARC`, `GIFT`, …) and the counters behind them.
///
/// Prefixes are device-local, like the numbers they produce: they live in their own table so the synced project
/// record is unchanged. Changing a prefix only affects tickets created afterwards.
public enum ProjectPrefix {
    public static let maxLength = 8

    /// Suggests a prefix from a project name: `Arc` → `ARC`, `Gifty` → `GIFT`, `SetlistHQ` → `SETHQ`.
    /// `taken` lists prefixes that are already in use; a numeric suffix keeps the suggestion unique.
    public static func suggest(forName name: String, avoiding taken: Set<String> = []) -> String {
        let words = words(in: name)
        var base: String
        switch words.count {
        case 0:
            base = "PRJ"
        case 1:
            base = String(words[0].prefix(isShout(words[0]) ? 5 : 4))
        case 2:
            base = String(words[0].prefix(3)) + String(words[1].prefix(isShout(words[1]) ? 3 : 2))
        default:
            base =
                String(words[0].prefix(2))
                + words.dropFirst().map { isShout($0) ? String($0.prefix(3)) : String($0.prefix(1)) }.joined()
        }
        base = String(base.uppercased().prefix(maxLength))
        let taken = Set(taken.map { $0.uppercased() })
        var candidate = base
        var suffix = 2
        while taken.contains(candidate) || candidate == TicketTempAlias.prefix {
            let tail = String(suffix)
            candidate = String(base.prefix(maxLength - tail.count)) + tail
            suffix += 1
        }
        return candidate
    }

    /// Uppercases and validates a user-entered prefix: a letter followed by up to seven letters or digits.
    public static func normalize(_ value: String) throws -> String {
        let prefix = value.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard let first = prefix.first, first.isASCII, first.isLetter, prefix.count <= maxLength,
            prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else {
            throw ArcError.invalidArgument(
                "A ticket prefix starts with a letter and has up to \(maxLength) letters or digits.")
        }
        guard prefix != TicketTempAlias.prefix else {
            throw ArcError.invalidArgument("\(TicketTempAlias.prefix) is reserved for local temporary keys.")
        }
        return prefix
    }

    private static func isShout(_ word: String) -> Bool {
        word.count > 1 && word.allSatisfy { $0.isUppercase || $0.isNumber }
    }

    /// Splits on punctuation and camel-case boundaries: `SetlistHQ-Mobile` → Setlist, HQ, Mobile.
    private static func words(in name: String) -> [String] {
        var words: [String] = []
        var current: [Character] = []
        let chars = Array(name)
        func flush() {
            if !current.isEmpty { words.append(String(current)) }
            current = []
        }
        for (index, char) in chars.enumerated() {
            guard char.isASCII, char.isLetter || char.isNumber else {
                flush()
                continue
            }
            if let last = current.last {
                let next = index + 1 < chars.count ? chars[index + 1] : nil
                let lowerToUpper = last.isLowercase && char.isUppercase
                let acronymEnd = last.isUppercase && char.isUppercase && (next?.isLowercase ?? false)
                if lowerToUpper || acronymEnd { flush() }
            }
            current.append(char)
        }
        flush()
        return words.filter { $0.contains(where: \.isLetter) }
    }
}

extension ArcStore {
    /// Project ID → ticket prefix, for every project. Projects without a stored prefix get their suggestion.
    public func ticketPrefixes() async throws -> [String: String] {
        try await read { db in try Self.ticketPrefixes(db) }
    }

    public func ticketPrefix(projectId: String) async throws -> String {
        try await read { db in
            guard let prefix = try Self.ticketPrefixes(db)[projectId] else {
                throw ArcError.notFound("Project not found.")
            }
            return prefix
        }
    }

    @discardableResult
    public func setTicketPrefix(projectId: String, prefix: String) async throws -> String {
        try await write { db in
            let project = try Self.requireProject(db, id: projectId)
            let normalized = try ProjectPrefix.normalize(prefix)
            try Self.storePrefix(db, projectId: project.id, prefix: normalized)
            return normalized
        }
    }

    /// The key a ticket would get if it moved to `projectId`, or nil when its key would not change (an unissued
    /// TEMP key, or a project with the same prefix).
    public func previewRenumber(ticketId: String, toProject projectId: String) async throws -> String? {
        do {
            return try await write { db -> String? in
                let ticket = try Self.requireTicket(db, id: ticketId)
                guard try Self.canRenumber(db, ticket, toProject: projectId) else { return nil }
                let prefix = try Self.ensurePrefix(db, project: Self.requireProject(db, id: projectId))
                guard let number = try Self.peekNumber(db, prefix: prefix) else {
                    throw NoTicketNumbers(prefix: prefix)
                }
                return "\(prefix)-\(number)"
            }
        } catch let error as NoTicketNumbers {
            try await requestTicketNumbers(prefix: error.prefix)
            throw error.arcError
        }
    }

    /// Whether a sync worker (in this app or another process) currently holds this database's worker lock.
    func syncWorkerIsRunning() -> Bool {
        let path = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path + ".tracker-sync.lock"
        // Open without creating: no lock file means no worker has ever run here.
        let descriptor = open(path, O_RDWR | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
            flock(descriptor, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK
    }

    func requestTicketNumbers(prefix: String) async throws {
        guard try await read({ try ArcDatabase.syncTrackerID($0) != nil }) else { return }
        try await write { try Self.requestNumbers($0, prefix: prefix) }
    }

    /// Asks the sync worker to reserve ticket numbers for the project's prefix ahead of time, for example when the
    /// creation screen opens. Does nothing in a database that is not synced or already holds enough numbers.
    public func prepareTicketNumbers(projectId: String) async throws {
        try await write { db in
            guard try ArcDatabase.syncTrackerID(db) != nil else { return }
            let prefix = try Self.ensurePrefix(db, project: Self.requireProject(db, id: projectId))
            if try Self.remainingNumbers(db, prefix: prefix) < Self.blockLowWater {
                try Self.requestNumbers(db, prefix: prefix)
            }
        }
    }

    // MARK: Internals

    /// A synced database has no reserved number left for the prefix (or an unsynced one has run out).
    struct NoTicketNumbers: Error {
        let prefix: String
        var arcError: ArcError {
            .conflict("No \(prefix) ticket numbers are available right now, so the ticket cannot move there.")
        }
    }

    static func ticketPrefixes(_ db: Database) throws -> [String: String] {
        var result = Dictionary(
            uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT project_id, prefix FROM project_ticket_prefix")
                .map { ($0["project_id"] as String, $0["prefix"] as String) })
        var taken = Set(result.values)
        for project in try Project.fetchAll(db, sql: "SELECT * FROM project ORDER BY created_at, name_key")
        where result[project.id] == nil {
            let suggestion = ProjectPrefix.suggest(forName: project.name, avoiding: taken)
            result[project.id] = suggestion
            taken.insert(suggestion)
        }
        return result
    }

    /// The project's stored prefix, assigning (and storing) the suggestion when it has none yet.
    @discardableResult
    static func ensurePrefix(_ db: Database, project: Project) throws -> String {
        if let prefix = try String.fetchOne(
            db, sql: "SELECT prefix FROM project_ticket_prefix WHERE project_id = ?", arguments: [project.id])
        {
            return prefix
        }
        let taken = Set(try String.fetchAll(db, sql: "SELECT prefix FROM project_ticket_prefix"))
        let prefix = ProjectPrefix.suggest(forName: project.name, avoiding: taken)
        try storePrefix(db, projectId: project.id, prefix: prefix)
        return prefix
    }

    static func storePrefix(_ db: Database, projectId: String, prefix: String) throws {
        let next = try maxNumber(db, prefix: prefix) + 1
        try db.execute(
            sql: """
                INSERT INTO project_ticket_prefix (project_id, prefix, next_number) VALUES (?1, ?2, ?3)
                ON CONFLICT (project_id) DO UPDATE SET prefix = ?2, next_number = ?3
                """, arguments: [projectId, prefix, next])
    }

    static func maxNumber(_ db: Database, prefix: String) throws -> Int {
        // The permanent ARC counter also remembers deleted numbers.
        if prefix == Reference.identifierPrefix { return try ArcDatabase.arcTicketNumberHighWater(db) }
        // Keys left behind by a renumbered ticket stay retired.
        return try Int.fetchOne(
            db,
            sql: """
                SELECT MAX(number) FROM (
                    SELECT number FROM ticket WHERE prefix = ?1 AND typeof(number) = 'integer'
                    UNION ALL SELECT number FROM ticket_key_alias WHERE prefix = ?1
                )
                """, arguments: [prefix]) ?? 0
    }

    /// Numbers reserved per request, and the remainder below which the next block is requested.
    static let blockSize = 50
    static let blockLowWater = 10

    /// The next free number for the prefix, or nil when none is available: Int.max is used, or (in a synced
    /// database) no reserved number remains.
    static func peekNumber(_ db: Database, prefix: String) throws -> Int? {
        if try ArcDatabase.syncTrackerID(db) != nil {
            return try Int.fetchOne(
                db, sql: "SELECT MIN(next) FROM ticket_number_block WHERE prefix = ? AND next <= last",
                arguments: [prefix])
        }
        let stored =
            try Int.fetchOne(
                db, sql: "SELECT MAX(next_number) FROM project_ticket_prefix WHERE prefix = ?", arguments: [prefix])
            ?? 1
        let (afterHighest, overflow) = try maxNumber(db, prefix: prefix).addingReportingOverflow(1)
        return overflow ? nil : max(stored, afterHighest)
    }

    /// The numbers still reserved for the prefix on this device.
    static func remainingNumbers(_ db: Database, prefix: String) throws -> Int {
        try Int.fetchOne(
            db,
            sql: "SELECT COALESCE(SUM(last - next + 1), 0) FROM ticket_number_block WHERE prefix = ? AND next <= last",
            arguments: [prefix]) ?? 0
    }

    /// The highest number this device has seen for the prefix, counting reserved blocks.
    static func highestKnownNumber(_ db: Database, prefix: String) throws -> Int {
        let reserved =
            try Int.fetchOne(
                db, sql: "SELECT MAX(last) FROM ticket_number_block WHERE prefix = ?", arguments: [prefix]) ?? 0
        return max(reserved, try maxNumber(db, prefix: prefix))
    }

    /// Gives tickets that fell back to TEMP keys their project's key, from the reserved numbers.
    static func promoteTempTickets(_ db: Database) throws {
        guard try ArcDatabase.syncTrackerID(db) != nil else { return }
        let tickets = try Ticket.fetchAll(
            db,
            sql: """
                SELECT * FROM ticket WHERE prefix = 'TEMP' AND external_id IS NULL
                    AND EXISTS (SELECT 1 FROM ticket_temp_alias WHERE ticket_id = ticket.id AND number = ticket.number)
                    AND NOT EXISTS (SELECT 1 FROM tracker_sync_upload WHERE entity_kind = 'ticket'
                        AND entity_id = ticket.id AND accepted_revision IS NULL)
                ORDER BY created_at, number
                """)
        for ticket in tickets {
            let prefix = try ensurePrefix(db, project: requireProject(db, id: ticket.projectId))
            guard let number = try takeReservedNumber(db, prefix: prefix) else { continue }
            try db.execute(
                sql: "UPDATE ticket SET prefix = ?, number = ? WHERE id = ?", arguments: [prefix, number, ticket.id])
        }
    }

    static func requestNumbers(_ db: Database, prefix: String) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO ticket_number_request (prefix) VALUES (?)", arguments: [prefix])
    }

    /// Takes the next reserved number, requesting a new block when the stock runs low. Nil when none is left.
    static func takeReservedNumber(_ db: Database, prefix: String) throws -> Int? {
        guard
            let row = try Row.fetchOne(
                db,
                sql: "SELECT next, last FROM ticket_number_block WHERE prefix = ? AND next <= last ORDER BY next LIMIT 1",
                arguments: [prefix])
        else {
            try requestNumbers(db, prefix: prefix)
            return nil
        }
        let number: Int = row["next"]
        try db.execute(
            sql: "UPDATE ticket_number_block SET next = next + 1 WHERE prefix = ? AND next = ?",
            arguments: [prefix, number])
        // Rows that are used up stay behind with next > last; clear them.
        try db.execute(sql: "DELETE FROM ticket_number_block WHERE prefix = ? AND next > last", arguments: [prefix])
        if try remainingNumbers(db, prefix: prefix) < blockLowWater { try requestNumbers(db, prefix: prefix) }
        return number
    }

    /// Issues the next number for the project's prefix. Nil in a synced database that has no number reserved.
    static func allocateKey(_ db: Database, project: Project) throws -> TicketKey? {
        let prefix = try ensurePrefix(db, project: project)
        if try ArcDatabase.syncTrackerID(db) != nil {
            return try takeReservedNumber(db, prefix: prefix).map { TicketKey(prefix: prefix, number: $0) }
        }
        guard let number = try peekNumber(db, prefix: prefix) else {
            throw ArcError.conflict("No \(prefix) ticket numbers remain.")
        }
        // At Int.max the highest used number, not the counter, marks exhaustion.
        try db.execute(
            sql: "UPDATE project_ticket_prefix SET next_number = ? WHERE prefix = ?",
            arguments: [number < Int.max ? number + 1 : number, prefix])
        return TicketKey(prefix: prefix, number: number)
    }

    /// Locally numbered and imported tickets can change keys (the old key keeps resolving). A ticket that still
    /// has a TEMP key is numbered by its project's prefix when it is promoted.
    static func canRenumber(_ db: Database, _ ticket: Ticket, toProject projectId: String) throws -> Bool {
        guard projectId != ticket.projectId, ticket.externalId != nil || ticket.prefix != TicketTempAlias.prefix
        else { return false }
        return try ensurePrefix(db, project: requireProject(db, id: projectId)) != ticket.prefix
    }
}
