import Foundation
import GRDB

/// Values shared by the capture JSON, three-way comparison and conflict snapshots.
struct TrackerSyncFields: Equatable {
    struct Invalid: Error { let reason: String }

    struct Key: Codable, Equatable {
        let prefix: String
        let number: Int

        var identifier: String { "\(prefix)-\(number)" }
    }

    enum Value: Codable, Equatable {
        case null
        case text(String)
        case number(Double)
        case reference(Key)

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if value.decodeNil() {
                self = .null
            } else if let text = try? value.decode(String.self) {
                self = .text(text)
            } else if let number = try? value.decode(Double.self) {
                self = .number(number)
            } else {
                self = .reference(try value.decode(Key.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var value = encoder.singleValueContainer()
            switch self {
            case .null: try value.encodeNil()
            case .text(let text): try value.encode(text)
            case .number(let number): try value.encode(number)
            case .reference(let key): try value.encode(key)
            }
        }
    }

    struct Group {
        let name: String
        let keys: [String]

        init(_ name: String, _ keys: String...) {
            self.name = name
            self.keys = keys.isEmpty ? [name] : keys
        }
    }

    static let thread = Group("thread", "ticketId", "parentId")
    static let hierarchy = Group("hierarchy", "projectId", "parentId", "milestoneId")
    private static let projectGroups: [Group] = [
        .init("name", "name", "nameKey"), .init("description"), .init("color"), .init("icon"),
        .init("externalId"), .init("archivedAt"), .init("createdAt"), .init("prefix"),
    ]
    private static let ticketGroups: [Group] = [
        hierarchy, .init("title"), .init("description"), .init("priority"),
        .init("workflow", "status", "startedAt", "completedAt", "canceledAt", "sortKey", "waitingOn"),
        .init("archivedAt"), .init("createdAt"), .init("identity", "reference", "externalId"),
        .init("aliases", "keyAliases"),
    ]

    private var values: [String: Value]

    init(_ json: String, kind: TrackerSyncStorage.Kind) throws {
        values = try JSONDecoder().decode([String: Value].self, from: Data(json.utf8))
        let metadata: [String] =
            switch kind {
            case .project, .ticket, .comment, .milestone: ["updatedAt"]
            case .relation: ["createdAt"]
            default: []
            }
        // Records written before project prefixes synced have no prefix.
        if kind == .project, values["prefix"] == nil { values["prefix"] = .null }
        // Records written before moved tickets synced their old keys have none.
        if kind == .ticket, values["keyAliases"] == nil { values["keyAliases"] = .null }
        var expectedKeys = Set(Self.groups(kind).flatMap(\.keys) + metadata)
        if kind == .attachment, values["kind"] == nil { expectedKeys.subtract(Self.fileAttachment.keys) }
        guard Set(values.keys) == expectedKeys else { throw Invalid(reason: "Unexpected or missing synced fields.") }
        if kind == .attachment, let discriminator = values["kind"], discriminator != .text("file") {
            throw Invalid(reason: "Invalid attachment type.")
        }
        // GRDB writes SQLite timestamps as text; imports and legacy fixtures can store epoch numbers.
        for key in ["createdAt", "updatedAt", "archivedAt", "startedAt", "completedAt", "canceledAt", "targetDate"] {
            if case .text(let raw) = values[key] {
                guard let date = Date.fromDatabaseValue(raw.databaseValue) else {
                    throw Invalid(reason: "Invalid \(key).")
                }
                values[key] = .number(date.timeIntervalSince1970)
            }
        }
    }

    private static let fileAttachment = Group("file", "kind", "filename", "mimeType", "size", "assetDigest")

    var attachmentKind: AttachmentKind { values["kind"] == .text("file") ? .file : .link }

    func attachmentSize() throws -> Int? {
        guard let size = try number("size") else { return nil }
        guard let count = Int(exactly: size), count >= 0 else { throw Invalid(reason: "Invalid attachment size.") }
        return count
    }

    private static func groups(_ kind: TrackerSyncStorage.Kind) -> [Group] {
        switch kind {
        case .project: projectGroups
        case .ticket: ticketGroups
        case .comment:
            [thread, .init("body"), .init("author", "author", "authorName"), .init("createdAt"), .init("externalId")]
        case .milestone:
            [
                .init("projectId"), .init("name"), .init("description"), .init("targetDate"), .init("sortOrder"),
                .init("createdAt"), .init("externalId"),
            ]
        case .label:
            [
                .init("name", "name", "nameKey"), .init("color"), .init("description"), .init("createdAt"),
                .init("externalId"),
            ]
        case .ticketLabel: [.init("endpoints", "ticketId", "labelId")]
        case .relation: [.init("endpoints", "fromId", "toId", "type")]
        case .attachment:
            [.init("ticketId"), .init("title"), .init("url"), .init("externalId"), .init("createdAt"), fileAttachment]
        }
    }

    func json() throws -> String { try Self.json(values) }

    static func json(_ fields: [String: Value]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(fields), as: UTF8.self)
    }

    func values(in group: Group) -> [String: Value] {
        values.filter { group.keys.contains($0.key) }
    }

    mutating func replace(_ group: Group, with other: Self) {
        for key in group.keys { values[key] = other.values[key] }
    }

    mutating func detach(_ key: String) { values[key] = .null }

    func matches(_ other: Self, kind: TrackerSyncStorage.Kind) -> Bool {
        Self.groups(kind).allSatisfy { values(in: $0) == other.values(in: $0) }
    }

    static func merge(
        _ kind: TrackerSyncStorage.Kind, local: Self, remote: Self, baseline: Self?,
        recordConflict: (Group, [String: Value]) throws -> Void
    ) rethrows -> Self {
        var merged = remote
        for group in groups(kind) {
            if group.name == "aliases" {
                // Keys a ticket has had only accumulate, so both sides' aliases are kept.
                merged.setAliases(aliases(of: local).union(aliases(of: remote)))
                continue
            }
            let localFields = local.values(in: group)
            let remoteFields = remote.values(in: group)
            guard localFields != remoteFields, localFields != baseline?.values(in: group) else { continue }
            if remoteFields == baseline?.values(in: group) {
                merged.replace(group, with: local)
            } else if group.name == "identity"
                && (local.values["projectId"] != baseline?.values["projectId"]
                    || (local.values["reference"] == .null && local.values["externalId"] == .null))
            {
                // The key moves with the project (resolved below), and number assignment replaces an unissued reference.
                continue
            } else {
                // Number assignment replaces an unissued reference, not a user edit.
                try recordConflict(group, localFields)
            }
        }
        // A move carries the ticket's key with it. When the local move loses, the key follows the winning project.
        if kind == .ticket, let baseline, local.values["projectId"] != baseline.values["projectId"],
            merged.values["projectId"] != local.values["projectId"]
        {
            // The losing key stays resolvable everywhere, not only on the device that issued it.
            if case .reference(let key) = local.values["reference"] {
                merged.setAliases(aliases(of: merged).union([key.identifier]))
            }
            merged.values["reference"] = remote.values["reference"]
        }
        // updatedAt is display/import metadata, not a logical edit or a source of ordering.
        if !merged.matches(remote, kind: kind) { merged.values["updatedAt"] = local.values["updatedAt"] }
        return merged
    }

    private static func aliases(of fields: Self) -> Set<String> {
        guard case .text(let raw) = fields.values["keyAliases"] else { return [] }
        return Set(raw.split(separator: ",").map(String.init))
    }

    private mutating func setAliases(_ keys: Set<String>) {
        values["keyAliases"] = keys.isEmpty ? .null : .text(keys.sorted().joined(separator: ","))
    }

    /// Previous keys of the ticket as (prefix, number) pairs; malformed entries are ignored.
    var aliasKeys: [(prefix: String, number: Int64)] {
        Self.aliases(of: self).compactMap { raw in
            guard let dash = raw.lastIndex(of: "-"), let number = Int64(raw[raw.index(after: dash)...]), number > 0,
                dash != raw.startIndex
            else { return nil }
            return (String(raw[..<dash]), number)
        }
    }

    func text(_ key: String) throws -> String? {
        switch values[key] {
        case .text(let value): return value
        case .null: return nil
        default: throw Invalid(reason: "Invalid \(key).")
        }
    }

    func requiredText(_ key: String) throws -> String {
        guard let value = try text(key) else { throw Invalid(reason: "Missing \(key).") }
        return value
    }

    private func number(_ key: String) throws -> Double? {
        switch values[key] {
        case .number(let value) where value.isFinite: return value
        case .null: return nil
        default: throw Invalid(reason: "Invalid \(key).")
        }
    }

    func requiredNumber(_ key: String) throws -> Double {
        guard let value = try number(key) else { throw Invalid(reason: "Missing \(key).") }
        return value
    }

    func date(_ key: String) throws -> Date? { try number(key).map(Date.init(timeIntervalSince1970:)) }

    func project(id: String) throws -> Project {
        let name = try requiredText("name")
        let nameKey = try requiredText("nameKey")
        guard !nameKey.isEmpty, nameKey == Reference.projectKey(name) else {
            throw Invalid(reason: "Invalid project name and name key.")
        }
        return try Project(
            id: id, name: name, nameKey: nameKey, description: requiredText("description"),
            color: requiredText("color"), icon: text("icon"), externalId: text("externalId"),
            archivedAt: date("archivedAt"), createdAt: Date(timeIntervalSince1970: requiredNumber("createdAt")),
            updatedAt: Date(timeIntervalSince1970: requiredNumber("updatedAt")))
    }

    func ticket(id: String, assignedNumber: Int?) throws -> Ticket {
        guard case .reference(let key) = values["reference"],
            (try? Reference.ticketKey(key.identifier).identifier) == key.identifier
        else {
            throw Invalid(reason: "Missing or invalid synced ticket reference.")
        }
        let externalId = try text("externalId")
        guard key.prefix != TicketTempAlias.prefix || externalId != nil,
            assignedNumber == nil || (key.prefix == Reference.identifierPrefix && key.number == assignedNumber)
        else {
            throw Invalid(reason: "Ticket reference does not match its assignment or import identity.")
        }
        let title = try requiredText("title")
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            let status = try TicketStatus(rawValue: requiredText("status")),
            let priorityValue = try Int(exactly: requiredNumber("priority")),
            let priority = TicketPriority(rawValue: priorityValue)
        else {
            throw Invalid(reason: "Invalid ticket title, status or priority.")
        }
        let waitingOn = try text("waitingOn")
        guard waitingOn == nil || (!status.isClosed && waitingOn == WaitingOn.user.rawValue) else {
            throw Invalid(reason: "Invalid waiting-on value for ticket workflow.")
        }
        let completedAt = try date("completedAt")
        let canceledAt = try date("canceledAt")
        // The importer retains historic source timestamps; native status transitions clear old closing dates.
        if externalId == nil && ((completedAt != nil && status != .done) || (canceledAt != nil && status != .canceled))
        {
            throw Invalid(reason: "Closing timestamps do not match ticket status.")
        }
        let projectId = try requiredText("projectId")
        let parentId = try text("parentId")
        let milestoneId = try text("milestoneId")
        guard UUID(uuidString: projectId) != nil,
            parentId == nil || parentId.flatMap(UUID.init(uuidString:)) != nil,
            milestoneId == nil || milestoneId.flatMap(UUID.init(uuidString:)) != nil
        else {
            throw Invalid(reason: "Invalid ticket dependency identity.")
        }
        return try Ticket(
            id: id, prefix: key.prefix, number: key.number, projectId: projectId, parentId: parentId,
            title: title, description: requiredText("description"), status: status, priority: priority,
            sortKey: requiredNumber("sortKey"), createdAt: Date(timeIntervalSince1970: requiredNumber("createdAt")),
            updatedAt: Date(timeIntervalSince1970: requiredNumber("updatedAt")), startedAt: date("startedAt"),
            completedAt: completedAt, canceledAt: canceledAt, archivedAt: date("archivedAt"), milestoneId: milestoneId,
            waitingOn: waitingOn.flatMap(WaitingOn.init(rawValue:)), externalId: externalId)
    }
}
