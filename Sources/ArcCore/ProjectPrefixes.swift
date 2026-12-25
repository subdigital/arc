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

    /// The key a ticket would get if it moved to `projectId`, or nil when its key would not change (a sync-issued ticket, or a project with the same prefix).
    public func previewRenumber(ticketId: String, toProject projectId: String) async throws -> String? {
        try await write { db in
            let ticket = try Self.requireTicket(db, id: ticketId)
            guard try Self.canRenumber(db, ticket, toProject: projectId) else { return nil }
            let prefix = try Self.ensurePrefix(db, project: Self.requireProject(db, id: projectId))
            guard let number = try Self.peekNumber(db, prefix: prefix) else {
                throw ArcError.conflict("No \(prefix) ticket numbers remain, so the ticket cannot move there.")
            }
            return "\(prefix)-\(number)"
        }
    }

    // MARK: Internals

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

    private static func maxNumber(_ db: Database, prefix: String) throws -> Int {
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

    /// The next free number for the prefix, or nil once Int.max is used.
    static func peekNumber(_ db: Database, prefix: String) throws -> Int? {
        let stored =
            try Int.fetchOne(
                db, sql: "SELECT MAX(next_number) FROM project_ticket_prefix WHERE prefix = ?", arguments: [prefix])
            ?? 1
        let (afterHighest, overflow) = try maxNumber(db, prefix: prefix).addingReportingOverflow(1)
        return overflow ? nil : max(stored, afterHighest)
    }

    /// Issues the next number for the project's prefix.
    static func allocateKey(_ db: Database, project: Project) throws -> TicketKey {
        let prefix = try ensurePrefix(db, project: project)
        guard let number = try peekNumber(db, prefix: prefix) else {
            throw ArcError.conflict("No \(prefix) ticket numbers remain.")
        }
        // At Int.max the highest used number, not the counter, marks exhaustion.
        try db.execute(
            sql: "UPDATE project_ticket_prefix SET next_number = ? WHERE prefix = ?",
            arguments: [number < Int.max ? number + 1 : number, prefix])
        return TicketKey(prefix: prefix, number: number)
    }

    /// Locally numbered and imported tickets can change keys (the old key keeps resolving). A sync-enrolled
    /// database issues keys through the sync protocol.
    static func canRenumber(_ db: Database, _ ticket: Ticket, toProject projectId: String) throws -> Bool {
        guard projectId != ticket.projectId, (ticket.externalId != nil || ticket.prefix != TicketTempAlias.prefix),
            try ArcDatabase.syncTrackerID(db) == nil
        else { return false }
        return try ensurePrefix(db, project: requireProject(db, id: projectId)) != ticket.prefix
    }
}
