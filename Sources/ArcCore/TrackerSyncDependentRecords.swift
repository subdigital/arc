import Foundation
import GRDB

extension TrackerSyncMaterialization {
    private enum Cascade: CaseIterable {
        case projectMilestones, ticketComments, ticketLabels, labelAssignments, outgoingRelations, incomingRelations,
            ticketLinks, commentReplies

        var parentKind: Storage.Kind {
            switch self {
            case .projectMilestones: .project
            case .labelAssignments: .label
            case .commentReplies: .comment
            default: .ticket
            }
        }

        var childKind: Storage.Kind {
            switch self {
            case .projectMilestones: .milestone
            case .ticketComments, .commentReplies: .comment
            case .ticketLabels, .labelAssignments: .ticketLabel
            case .outgoingRelations, .incomingRelations: .relation
            case .ticketLinks: .attachment
            }
        }

        var column: String {
            switch self {
            case .projectMilestones: "project_id"
            case .commentReplies: "parent_id"
            case .labelAssignments: "label_id"
            case .outgoingRelations: "from_id"
            case .incomingRelations: "to_id"
            default: "ticket_id"
            }
        }

        var field: String {
            switch self {
            case .projectMilestones: "projectId"
            case .commentReplies: "parentId"
            case .labelAssignments: "labelId"
            case .outgoingRelations: "fromId"
            case .incomingRelations: "toId"
            default: "ticketId"
            }
        }

        var movableGroup: Fields.Group? {
            switch self {
            case .projectMilestones: .init("projectId")
            case .commentReplies: Fields.thread
            default: nil
            }
        }

        func children(_ db: Database, parentID: String) throws -> [Storage.Key] {
            try String.fetchAll(
                db,
                sql: """
                    SELECT \(childKind.identitySQL()) FROM \(childKind.rawValue) WHERE \(column) = ?1
                    UNION SELECT entity_id FROM tracker_sync_baseline WHERE entity_kind = ?2 AND fields IS NOT NULL
                        AND json_extract(fields, '$.\(field)') = ?1
                    """, arguments: [parentID, childKind]
            ).map { .init(kind: childKind, id: $0) }
        }
    }

    /// Replies and milestones may move through a raw import. Check their accepted placement
    /// before cascading from a parent tombstone that could have arrived ahead of the move.
    static func movableCascadeKeys(_ db: Database) throws -> [Storage.Key] {
        var result: Set<Storage.Key> = []
        for cascade in Cascade.allCases where cascade.movableGroup != nil {
            var parents = try String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT entity_id FROM tracker_sync_inbox WHERE entity_kind = ? AND fields IS NULL
                    """, arguments: [cascade.parentKind])
            var visited: Set<String> = []
            while let parentID = parents.popLast() {
                guard visited.insert(parentID).inserted else { continue }
                for child in try cascade.children(db, parentID: parentID) {
                    if try !isDeleted(db, child) { result.insert(child) }
                    if cascade == .commentReplies { parents.append(child.id) }
                }
            }
        }
        return Array(result)
    }

    static func cascadeDependents(_ db: Database, of parent: Storage.Key, revision: String, reason: String? = nil)
        throws
    {
        let deleteReason = reason ?? "\(parent.kind.rawValue)_delete"
        for cascade in Cascade.allCases where cascade.parentKind == parent.kind {
            for child in try cascade.children(db, parentID: parent.id) {
                guard try !isCascadeDeleted(db, child) else { continue }
                if cascade == .ticketComments {
                    // The ticket owns the entire thread, irrespective of any concurrent reparenting.
                    // Save every draft before SQLite removes the rows, including nested replies.
                    try rememberCascade(db, key: child)
                    try preserveDraft(
                        db, pending: Storage.pendingChange(db, for: child), revision: revision, reason: deleteReason)
                    continue
                }
                if let group = cascade.movableGroup,
                    try restoreMovedDependent(
                        db, child: child, cascade: cascade, group: group, parent: parent, revision: revision)
                {
                    continue
                }
                try deleteDependent(db, key: child, revision: revision, reason: deleteReason)
            }
        }
        switch parent.kind {
        case .ticket:
            try detachTickets(
                db, column: "parent_id", field: "parentId", id: parent.id, revision: revision, reason: "parent_delete")
        case .milestone:
            try detachTickets(
                db, column: "milestone_id", field: "milestoneId", id: parent.id, revision: revision,
                reason: "milestone_delete")
        default: break
        }
    }

    private static func restoreMovedDependent(
        _ db: Database, child: Storage.Key, cascade: Cascade, group: Fields.Group, parent: Storage.Key, revision: String
    ) throws -> Bool {
        if let row = try Row.fetchOne(
            db,
            sql: """
                SELECT fields FROM tracker_sync_inbox WHERE entity_kind = ? AND entity_id = ?
                ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                """, arguments: [child.kind, child.id]), let raw: String = row["fields"]
        {
            guard let incoming = try? Fields(raw, kind: child.kind), try incoming.text(cascade.field) == parent.id
            else {
                throw Problem.deferred("Waiting for the accepted placement of \(child.kind.rawValue) \(child.id).")
            }
        }
        guard let base = try Storage.baseline(db, for: child)?.fields else { return false }
        let accepted = try Fields(base, kind: child.kind)
        guard try accepted.text(cascade.field) != parent.id else { return false }
        guard let pending = try Storage.pendingChange(db, for: child), let raw = pending.fields else {
            throw Problem.deferred("Waiting for the accepted placement of \(child.kind.rawValue) \(child.id).")
        }
        var local = try Fields(raw, kind: child.kind)
        try conflict(
            db, key: child, reference: entityReference(db, for: child), revision: revision, group: group.name,
            reason: "\(parent.kind.rawValue)_delete", fields: Fields.json(local.values(in: group)))
        local.replace(group, with: accepted)
        try saveDependent(db, key: child, fields: local)
        try reconcile(db, pending, local: local, accepted: accepted)
        return true
    }

    private static func rememberCascade(_ db: Database, key: Storage.Key) throws {
        try db.execute(
            sql: "INSERT OR IGNORE INTO tracker_sync_dependent_cascade VALUES (?, ?)", arguments: [key.kind, key.id])
    }

    private static func deleteDependent(_ db: Database, key: Storage.Key, revision: String, reason: String) throws {
        try rememberCascade(db, key: key)
        try cascadeDependents(db, of: key, revision: revision, reason: reason)
        try preserveDraftAndDelete(
            db, key: key, pending: Storage.pendingChange(db, for: key), revision: revision, reason: reason)
    }

    static func cascadeIfDependencyDeleted(_ db: Database, key: Storage.Key, fields: Fields, revision: String) throws
        -> Bool
    {
        try validateDependentIdentity(key, fields: fields)
        for cascade in Cascade.allCases where cascade.childKind == key.kind {
            if let id = try fields.text(cascade.field), try isDeleted(db, .init(kind: cascade.parentKind, id: id)) {
                try deleteDependent(db, key: key, revision: revision, reason: "\(cascade.parentKind.rawValue)_delete")
                return true
            }
        }
        return false
    }

    private static func validateDependentIdentity(_ key: Storage.Key, fields: Fields) throws {
        for cascade in Cascade.allCases where cascade.childKind == key.kind {
            let id = try fields.text(cascade.field)
            if id == nil, cascade == .commentReplies { continue }
            guard let id, UUID(uuidString: id) != nil else { throw Fields.Invalid(reason: "Invalid \(cascade.field).") }
        }
        let expected: String
        switch key.kind {
        case .ticketLabel: expected = try "\(fields.requiredText("ticketId")):\(fields.requiredText("labelId"))"
        case .relation:
            expected = try
                "\(fields.requiredText("fromId")):\(fields.requiredText("toId")):\(fields.requiredText("type"))"
        default: return
        }
        guard key.id == expected else { throw Fields.Invalid(reason: "Edge endpoints do not match its identity.") }
    }

    static func validateDependentVersion(_ db: Database, key: Storage.Key, remote: Fields, previous: Fields?) throws {
        try validateDependentIdentity(key, fields: remote)
        guard !key.kind.isEdge else { return }
        let local = try Row.fetchOne(db, sql: "SELECT * FROM \(key.kind.rawValue) WHERE id = ?", arguments: [key.id])
        try validateExternalIdentity(
            remote.text("externalId"), previous: previous?.text("externalId"), local: local?["external_id"])
        if key.kind == .attachment {
            if let local, local["kind"] as AttachmentKind != remote.attachmentKind {
                throw Problem.blocked("Remote record changed its attachment type.")
            }
            if let previous, previous.attachmentKind != remote.attachmentKind {
                throw Problem.blocked("Remote record changed its attachment type.")
            }
            if remote.attachmentKind == .file, let previous, let digest = try previous.text("assetDigest"),
                try digest != remote.text("assetDigest") || previous.attachmentSize() != remote.attachmentSize()
            {
                throw Problem.blocked("Remote record changed verified attachment bytes.")
            }
        }
        // Existing native/import writers never move a comment or attachment to a different ticket.
        if key.kind == .comment || key.kind == .attachment {
            let ticketID = try remote.requiredText("ticketId")
            if let accepted = try previous?.text("ticketId"), accepted != ticketID {
                throw Problem.blocked("Remote record changed its owning ticket.")
            }
            if let current: String = local?["ticket_id"], current != ticketID {
                throw Problem.blocked("Remote record changed its owning ticket.")
            }
        }
    }

    static func saveDependent(_ db: Database, key: Storage.Key, fields: Fields, coordinatingMilestoneMove: Bool = false)
        throws
    {
        try validateDependentIdentity(key, fields: fields)
        for cascade in Cascade.allCases where cascade.childKind == key.kind {
            if let id = try fields.text(cascade.field),
                try String.fetchOne(
                    db,
                    sql: """
                        SELECT id FROM \(cascade.parentKind.rawValue) WHERE id = ?
                        """, arguments: [id]) == nil
            {
                if cascade == .commentReplies { try validateCommentThread(db, id: key.id, fields: fields) }
                throw Problem.deferred("Waiting for \(cascade.parentKind.rawValue) \(id).")
            }
        }
        if !key.kind.isEdge {
            try checkExternalCollision(db, kind: key.kind, id: key.id, externalId: fields.text("externalId"))
        }
        switch key.kind {
        case .comment:
            try validateCommentThread(db, id: key.id, fields: fields)
            let ticketID = try fields.requiredText("ticketId")
            guard let author = try CommentAuthor(rawValue: fields.requiredText("author")) else {
                throw Fields.Invalid(reason: "Invalid comment author.")
            }
            let externalID = try fields.text("externalId")
            let body = try fields.requiredText("body")
            if externalID == nil && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw Fields.Invalid(reason: "Empty comment body.")
            }
            try Comment(
                id: key.id, ticketId: ticketID, body: body, author: author, createdAt: fields.createdAt(),
                parentId: fields.text("parentId"), authorName: fields.text("authorName"),
                updatedAt: fields.date("updatedAt"),
                externalId: externalID
            ).save(db)
        case .milestone:
            let projectID = try fields.requiredText("projectId")
            if !coordinatingMilestoneMove,
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS (SELECT 1 FROM ticket WHERE milestone_id = ? AND project_id <> ?)
                        """, arguments: [key.id, projectID]) == true
            {
                throw Problem.deferred("Waiting for tickets assigned to milestone \(key.id) to match its new project.")
            }
            try Milestone(
                id: key.id, projectId: projectID, name: fields.requiredText("name"),
                description: fields.requiredText("description"), targetDate: fields.date("targetDate"),
                sortOrder: fields.requiredNumber("sortOrder"), externalId: fields.text("externalId"),
                createdAt: fields.createdAt(),
                updatedAt: Date(timeIntervalSince1970: fields.requiredNumber("updatedAt"))
            ).save(db)
        case .label:
            let name = try fields.requiredText("name")
            let nameKey = try fields.requiredText("nameKey")
            guard !nameKey.isEmpty, nameKey == ArcStore.labelKey(name) else {
                throw Fields.Invalid(reason: "Invalid label name and name key.")
            }
            if try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM label WHERE name_key = ? AND id <> ?)",
                arguments: [nameKey, key.id]) == true
            {
                throw Problem.blocked("Label name '\(name)' is already in use.")
            }
            try TicketLabel(
                id: key.id, name: name, nameKey: nameKey, color: fields.requiredText("color"),
                description: fields.requiredText("description"), externalId: fields.text("externalId"),
                createdAt: fields.createdAt()
            ).save(db)
        case .ticketLabel:
            try db.execute(
                sql: "INSERT OR IGNORE INTO ticket_label (ticket_id, label_id) VALUES (?, ?)",
                arguments: [fields.requiredText("ticketId"), fields.requiredText("labelId")])
        case .relation:
            try saveRelation(db, fields: fields)
        case .attachment:
            try saveAttachment(db, id: key.id, fields: fields)
        default:
            throw Fields.Invalid(reason: "Unexpected dependent record kind.")
        }
    }

    private static func saveAttachment(_ db: Database, id: String, fields: Fields) throws {
        let kind = fields.attachmentKind
        let url = try fields.text("url")
        let externalID = try fields.text("externalId")
        let ticketID = try fields.requiredText("ticketId")
        let title = try fields.requiredText("title")
        let createdAt = try fields.createdAt()
        if kind == .link {
            guard let url, externalID != nil || URL(string: url)?.scheme != nil else {
                throw Fields.Invalid(reason: "Invalid link URL.")
            }
            try Attachment(
                id: id, ticketId: ticketID, kind: kind, title: title, url: url, path: nil,
                mimeType: nil, size: nil, externalId: externalID, createdAt: createdAt
            ).save(db)
            return
        }
        let filename = try fields.text("filename")
        let digest = try fields.text("assetDigest")
        let size = try fields.attachmentSize()
        if let filename, ArcStore.safeFilename(filename) != filename {
            throw Fields.Invalid(reason: "Invalid attachment filename.")
        }
        if let digest, size.flatMap({ TrackerSyncAsset(digest: digest, size: $0) }) == nil {
            throw Fields.Invalid(reason: "Invalid attachment content identity.")
        }
        let local = try Attachment.fetchOne(db, key: id)
        let isLinearFile = externalID?.hasPrefix("linear:file:") == true
        if isLinearFile, let url {
            guard let components = URLComponents(string: url), components.scheme == "https",
                components.host == "uploads.linear.app",
                components.query == nil, components.fragment == nil, components.user == nil, components.password == nil,
                components.port == nil
            else { throw Fields.Invalid(reason: "Invalid Linear file provenance.") }
        }
        try Attachment(
            id: id, ticketId: ticketID, kind: kind, title: title,
            url: (isLinearFile ? local?.url : nil) ?? url, path: local?.path, mimeType: fields.text("mimeType"),
            size: size, externalId: externalID, createdAt: createdAt, filename: filename, assetDigest: digest
        ).save(db)
    }

    private static func validateCommentThread(_ db: Database, id: String, fields: Fields) throws {
        let ticketID = try fields.requiredText("ticketId")
        if try Bool.fetchOne(
            db,
            sql: """
                SELECT EXISTS (SELECT 1 FROM comment WHERE (id = ?1 OR parent_id = ?1) AND ticket_id <> ?2)
                """, arguments: [id, ticketID]) == true
        {
            throw Problem.blocked("A comment and its replies must belong to the same ticket.")
        }
        var seen = Set([id])
        var next = try fields.text("parentId")
        while let parentID = next {
            guard seen.insert(parentID).inserted else {
                throw Problem.blocked("The remote comment thread contains a reply cycle.")
            }
            if let parent = try Comment.fetchOne(db, key: parentID) {
                guard parent.ticketId == ticketID else {
                    throw Problem.blocked("A reply must answer a comment on the same ticket.")
                }
                next = parent.parentId
            } else {
                next = try String.fetchOne(
                    db,
                    sql: """
                        SELECT json_extract(fields, '$.parentId') FROM tracker_sync_inbox
                        WHERE entity_kind = 'comment' AND entity_id = ? ORDER BY fields IS NOT NULL, sequence DESC LIMIT 1
                        """, arguments: [parentID])
            }
        }
    }

    private static func saveRelation(_ db: Database, fields: Fields) throws {
        let fromID = try fields.requiredText("fromId")
        let toID = try fields.requiredText("toId")
        guard let type = try RelationType(rawValue: fields.requiredText("type")) else {
            throw Fields.Invalid(reason: "Invalid relation type.")
        }
        if type == .blocks,
            try Bool.fetchOne(
                db,
                sql: """
                    WITH RECURSIVE downstream(id) AS (
                        SELECT ?1
                        UNION SELECT r.to_id FROM relation r JOIN downstream d ON r.from_id = d.id WHERE r.type = 'blocks'
                    ) SELECT EXISTS (SELECT 1 FROM downstream WHERE id = ?2)
                    """, arguments: [toID, fromID]) == true
        {
            throw Problem.blocked("The remote blocking relation would create a cycle.")
        }
        let id =
            try String.fetchOne(
                db, sql: "SELECT id FROM relation WHERE from_id = ? AND to_id = ? AND type = ?",
                arguments: [fromID, toID, type]) ?? UUID().uuidString
        try TicketRelation(id: id, fromId: fromID, toId: toID, type: type, createdAt: fields.createdAt()).save(db)
    }
}

extension TrackerSyncFields {
    fileprivate func createdAt() throws -> Date { try Date(timeIntervalSince1970: requiredNumber("createdAt")) }
}
