import Foundation
import GRDB

public struct LinearImportOptions: Sendable {
    public var directory: URL
    /// Do everything inside a transaction, report, then roll back.
    public var dryRun: Bool
    /// Overwrite tickets that were edited in Arc after the last import (normally they are left alone).
    public var force: Bool
    /// Download Linear-hosted uploads (images, videos, files) into the attachments folder.
    public var downloadFiles: Bool
    /// Name of the project for issues that have none in Linear. Defaults to the team's name.
    public var unassignedProjectName: String?

    public init(
        directory: URL, dryRun: Bool = false, force: Bool = false, downloadFiles: Bool = true,
        unassignedProjectName: String? = nil
    ) {
        self.directory = directory
        self.dryRun = dryRun
        self.force = force
        self.downloadFiles = downloadFiles
        self.unassignedProjectName = unassignedProjectName
    }
}

public struct ImportCounts: Sendable, Equatable {
    public var created = 0
    public var updated = 0
    public var unchanged = 0
    /// Left alone because it was edited in Arc after the last import.
    public var editedLocally = 0
    public var removed = 0

    public var total: Int { created + updated + unchanged + editedLocally }
}

public struct LinearImportReport: Sendable {
    public var dryRun = false
    public var projects = ImportCounts()
    public var milestones = ImportCounts()
    public var labels = ImportCounts()
    public var tickets = ImportCounts()
    public var comments = ImportCounts()
    public var attachments = ImportCounts()
    public var relations = ImportCounts()
    public var filesDownloaded = 0
    public var filesAlreadyPresent = 0
    public var filesFailed = 0
    public var warnings: [String] = []
    /// Problems that mean the result cannot be trusted (conflicts, failed verification).
    public var errors: [String] = []
    public var verifiedTickets = 0

    public var succeeded: Bool { errors.isEmpty }

    public var summary: String {
        func line(_ name: String, _ counts: ImportCounts) -> String {
            var parts = ["\(counts.created) new", "\(counts.updated) updated", "\(counts.unchanged) unchanged"]
            if counts.editedLocally > 0 { parts.append("\(counts.editedLocally) edited in Arc (left alone)") }
            if counts.removed > 0 { parts.append("\(counts.removed) removed") }
            return "  \(name.padding(toLength: 12, withPad: " ", startingAt: 0))\(parts.joined(separator: ", "))"
        }
        var lines = [dryRun ? "Dry run: nothing was written." : "Import finished."]
        lines += [
            line("Projects", projects), line("Milestones", milestones), line("Labels", labels),
            line("Tickets", tickets),
            line("Comments", comments), line("Attachments", attachments), line("Relations", relations),
            "  Files        \(filesDownloaded) downloaded, \(filesAlreadyPresent) already present, \(filesFailed) failed",
            "  Verified     \(verifiedTickets) tickets match the export",
        ]
        if !warnings.isEmpty {
            lines += ["", "Warnings (\(warnings.count)):"] + warnings.prefix(40).map { "  - \($0)" }
        }
        if warnings.count > 40 { lines.append("  … and \(warnings.count - 40) more") }
        if !errors.isEmpty { lines += ["", "ERRORS (\(errors.count)):"] + errors.prefix(40).map { "  - \($0)" } }
        return lines.joined(separator: "\n")
    }
}

private struct DryRunRollback: Error {}

/// Imports a Linear export (see `LinearSource`) into Arc. It can be rerun before sync enrollment:
///
/// - Everything it creates carries an external id (`linear:issue:<uuid>`, …) and a content hash in `import_record`.
/// - A re-run creates what is new, updates what changed in the export, and skips what did not change.
/// - A ticket edited in Arc since the last import is left alone (unless `force`), and says so in the report.
/// - Comments, attachments, labels and relations that came from the export are kept in step with it; anything
///   you added in Arc yourself is never removed.
/// - `dryRun` runs the whole thing inside a transaction and rolls it back, and the verification pass runs either way.
/// - `reset` removes everything an import created, so a mistaken run can be started over.
public enum LinearImporter {
    public static func run(store: ArcStore, options: LinearImportOptions) async throws -> LinearImportReport {
        try await store.read { try requireUnenrolled($0) }
        let source = try LinearSource.load(directory: options.directory)
        var report = LinearImportReport()
        report.dryRun = options.dryRun
        report.warnings = source.warnings

        // Don't hold the write lock over network I/O or change the tracker cache before the final enrollment check.
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent(
            "arc-linear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let downloads: FileDownloader.Result
        if options.downloadFiles && !options.dryRun {
            downloads = await FileDownloader.download(
                urls: source.uploadURLs, names: source.embedNames, into: staging,
                cache: store.attachmentsDirectory.appendingPathComponent("linear"),
                prefetched: options.directory.appendingPathComponent("files")
            )
        } else {
            downloads = .init()
            if !source.uploadURLs.isEmpty {
                report.warnings.append(
                    "\(source.uploadURLs.count) hosted upload(s) were not downloaded (\(options.dryRun ? "dry run" : "downloads disabled"))."
                )
            }
        }

        let context = Context(
            source: source, options: options, importedAt: store.now(), attachmentsDirectory: store.attachmentsDirectory)
        let initial = report
        do {
            report = try await store.pool.write { db in
                try requireUnenrolled(db)
                var report = initial
                var downloads = downloads
                downloads.publish()
                report.filesDownloaded = downloads.downloaded
                report.filesAlreadyPresent = downloads.cached
                report.filesFailed = downloads.failed.count
                report.warnings += downloads.failed.map {
                    "Could not download \($0.split(separator: "?").first.map(String.init) ?? $0); the link stays remote."
                }
                try context.apply(db, downloaded: downloads.files, &report)
                try context.verify(db, &report)
                if options.dryRun { throw RolledBack(report: report) }
                return report
            }
        } catch let rolledBack as RolledBack {
            report = rolledBack.report
        } catch {
            throw ArcError.wrapping(error)
        }
        return report
    }

    private struct RolledBack: Error { var report: LinearImportReport }

    /// Removes everything a previous import created. Projects that now hold tickets made in Arc are kept.
    @discardableResult
    public static func reset(store: ArcStore, dryRun: Bool = false) async throws -> LinearImportReport {
        var report = LinearImportReport()
        report.dryRun = dryRun
        let attachmentsDirectory = store.attachmentsDirectory
        let initial = report
        do {
            report = try await store.pool.write { db in
                try requireUnenrolled(db)
                var report = initial
                let ticketIDs = try String.fetchAll(db, sql: "SELECT id FROM ticket WHERE external_id LIKE 'linear:%'")
                report.tickets.removed = ticketIDs.count
                report.comments.removed =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM comment WHERE external_id LIKE 'linear:%' OR ticket_id IN (SELECT id FROM ticket WHERE external_id LIKE 'linear:%')
                            """) ?? 0
                report.attachments.removed =
                    try Int.fetchOne(
                        db,
                        sql: """
                            SELECT COUNT(*) FROM attachment WHERE external_id LIKE 'linear:%' OR ticket_id IN (SELECT id FROM ticket WHERE external_id LIKE 'linear:%')
                            """) ?? 0
                report.relations.removed =
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM import_record WHERE kind = 'relation'") ?? 0
                if !dryRun {
                    // Imported relations that touch tickets made in Arc go too.
                    for local in try String.fetchAll(
                        db, sql: "SELECT local_id FROM import_record WHERE kind = 'relation'")
                    {
                        try db.execute(sql: "DELETE FROM relation WHERE id = ?", arguments: [local])
                    }
                    // Comments/attachments an import added to tickets made in Arc.
                    try db.execute(sql: "DELETE FROM comment WHERE external_id LIKE 'linear:%'")
                    try db.execute(sql: "DELETE FROM attachment WHERE external_id LIKE 'linear:%'")
                    for id in ticketIDs {
                        try? FileManager.default.removeItem(
                            at: attachmentsDirectory.appendingPathComponent(id, isDirectory: true))
                    }
                    try db.execute(sql: "DELETE FROM ticket WHERE external_id LIKE 'linear:%'")
                }
                let milestones = try String.fetchAll(
                    db, sql: "SELECT id FROM milestone WHERE external_id LIKE 'linear:%'")
                report.milestones.removed = milestones.count
                if !dryRun { try db.execute(sql: "DELETE FROM milestone WHERE external_id LIKE 'linear:%'") }

                let projects = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT id, name, (SELECT COUNT(*) FROM ticket WHERE project_id = project.id AND external_id IS NULL) AS native
                        FROM project WHERE external_id LIKE 'linear:%'
                        """)
                for row in projects {
                    if (row["native"] as Int) > 0 {
                        report.warnings.append(
                            "Project '\(row["name"] as String)' was kept: it holds \(row["native"] as Int) ticket(s) made in Arc."
                        )
                        if !dryRun {
                            try db.execute(
                                sql: "UPDATE project SET external_id = NULL WHERE id = ?",
                                arguments: [row["id"] as String])
                        }
                    } else {
                        report.projects.removed += 1
                        if !dryRun {
                            try db.execute(sql: "DELETE FROM project WHERE id = ?", arguments: [row["id"] as String])
                        }
                    }
                }
                let labels = try String.fetchAll(
                    db,
                    sql: """
                        SELECT local_id FROM import_record WHERE kind = 'label'
                        AND local_id NOT IN (SELECT label_id FROM ticket_label WHERE ticket_id NOT IN (SELECT id FROM ticket WHERE external_id LIKE 'linear:%'))
                        """)
                report.labels.removed = labels.count
                if !dryRun {
                    for id in labels { try db.execute(sql: "DELETE FROM label WHERE id = ?", arguments: [id]) }
                    try db.execute(sql: "DELETE FROM import_record")
                }
                if dryRun { throw RolledBack(report: report) }
                return report
            }
        } catch let rolledBack as RolledBack {
            report = rolledBack.report
        } catch {
            throw ArcError.wrapping(error)
        }
        if !dryRun {
            try? FileManager.default.removeItem(
                at: store.attachmentsDirectory.appendingPathComponent("linear", isDirectory: true))
        }
        return report
    }

    private static func requireUnenrolled(_ db: Database) throws {
        guard try ArcDatabase.syncTrackerID(db) == nil else {
            throw ArcError.invalidArgument("Linear import and reset are only available before sync enrollment.")
        }
    }
}

// MARK: - The import itself

private final class Context: @unchecked Sendable {
    let source: LinearSource
    let options: LinearImportOptions
    let importedAt: Date
    let attachmentsDirectory: URL
    private var downloaded: [String: URL] = [:]

    init(source: LinearSource, options: LinearImportOptions, importedAt: Date, attachmentsDirectory: URL) {
        self.source = source
        self.options = options
        self.importedAt = importedAt
        self.attachmentsDirectory = attachmentsDirectory
    }

    /// Per-run state shared between the passes.
    private struct State {
        var projectIDs: [String: String] = [:]  // source project id (or "none") → local id
        var movedMilestones: Set<String> = []
        var milestoneIDs: [String: String] = [:]  // "<project>/<milestone name>" → local id
        var ticketIDs: [String: String] = [:]  // identifier → local id
        var processed: Set<String> = []  // identifiers whose content this run owns (created or updated)
        var skipped: Set<String> = []  // identifiers left alone (edited locally / conflicts)
        var expectedRelations: [String: (from: String, to: String, type: RelationType)] = [:]
    }

    private let noProjectKey = "none"

    // MARK: Apply

    func apply(_ db: Database, downloaded: [String: URL], _ report: inout LinearImportReport) throws {
        self.downloaded = downloaded
        var state = State()
        let now = importedAt
        let unassigned = options.unassignedProjectName ?? source.teamName ?? "Unassigned"

        // Projects and milestones
        var projects = source.projects
        if source.issues.contains(where: { $0.project == nil }) {
            projects.append(
                .init(
                    id: noProjectKey, name: unassigned, summary: "Issues that had no project in Linear.",
                    description: "",
                    color: nil, icon: nil, statusType: "started", createdAt: nil, updatedAt: nil, completedAt: nil,
                    canceledAt: nil,
                    milestones: [], raw: ["unassigned": true]
                ))
        }
        let projectByName = Dictionary(projects.map { ($0.name, $0.id) }, uniquingKeysWith: { first, _ in first })
        for (index, project) in projects.enumerated() {
            try importProject(db, project, index: index, state: &state, report: &report, now: now)
        }

        // Tickets (first pass: everything except links between tickets)
        var newByStatus: [TicketStatus: [(id: String, updated: Date)]] = [:]
        for issue in source.issues {
            guard let key = issue.key else {
                report.errors.append("\(issue.identifier) is not a valid ticket key; skipped.")
                continue
            }
            let projectSourceID =
                issue.project.flatMap { projectByName[$0] } ?? (issue.project == nil ? noProjectKey : nil)
            guard let projectSourceID, let projectID = state.projectIDs[projectSourceID] else {
                report.errors.append(
                    "\(issue.identifier): project '\(issue.project ?? "?")' is not in projects.json; skipped.")
                continue
            }
            try importTicket(
                db, issue, key: key, projectSourceID: projectSourceID, projectID: projectID, state: &state,
                report: &report, now: now, newByStatus: &newByStatus)
        }

        // Sort order for new tickets: after the tickets already in each status, newest first.
        for (status, entries) in newByStatus {
            let marks = entries.map { _ in "?" }.joined(separator: ",")
            let maximum = try Double.fetchOne(
                db, sql: "SELECT MAX(sort_key) FROM ticket WHERE status = ? AND id NOT IN (\(marks))",
                arguments: StatementArguments([status.rawValue] + entries.map(\.id))
            )
            let base = (maximum ?? 0) + 1
            for (rank, entry) in entries.sorted(by: { $0.updated > $1.updated }).enumerated() {
                try db.execute(
                    sql: "UPDATE ticket SET sort_key = ? WHERE id = ?", arguments: [base + Double(rank), entry.id])
            }
        }

        // Second pass: parents, relations, labels, attachments, comments
        for issue in source.issues where state.processed.contains(issue.identifier) {
            guard let ticketID = state.ticketIDs[issue.identifier] else { continue }
            var parentID: String?
            if let parent = issue.parentIdentifier {
                parentID = state.ticketIDs[parent]
                if parentID == nil {
                    report.warnings.append(
                        "\(issue.identifier): parent \(parent) is not in the export; imported without a parent.")
                }
            }
            try db.execute(sql: "UPDATE ticket SET parent_id = ? WHERE id = ?", arguments: [parentID, ticketID])
            try syncLabels(db, issue, ticketID: ticketID, report: &report, now: now)
            try syncAttachments(db, issue, ticketID: ticketID, report: &report, now: now)
            try syncComments(db, issue, ticketID: ticketID, report: &report, now: now)
            try AttachmentMarkdownMigration.rewriteLinearUploads(db, ticketID: ticketID)
            collectRelations(issue, state: &state, report: &report)
        }
        for id in state.movedMilestones {
            if let name = try String.fetchOne(
                db,
                sql: """
                    SELECT name FROM milestone WHERE id = ? AND EXISTS (
                        SELECT 1 FROM ticket WHERE milestone_id = milestone.id AND project_id <> milestone.project_id
                    )
                    """, arguments: [id])
            {
                throw ArcError.conflict(
                    "Cannot move imported milestone '\(name)' without moving or unassigning all its assigned tickets.")
            }
        }
        try syncRelations(db, state: state, report: &report, now: now)
        self.finalState = state
    }

    private var finalState = State()

    // MARK: Projects

    private func importProject(
        _ db: Database, _ project: LinearSource.Project, index: Int, state: inout State,
        report: inout LinearImportReport, now: Date
    ) throws {
        let external = "linear:project:\(project.id)"
        let description = [project.summary, project.description].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let color = project.color ?? ArcStore.projectColors[index % ArcStore.projectColors.count]
        // Linear's completed/canceled projects stay active here: archiving would hide their tickets from All Tasks.
        let archivedAt: Date? = nil
        let icon: String = project.icon.map(ProjectIcons.normalized) ?? ""
        let hash = LinearSource.hash([
            "name": project.name, "description": description, "color": color, "icon": icon,
            "archived": archivedAt?.timeIntervalSince1970 ?? 0,
        ])
        let existing = try Row.fetchOne(
            db, sql: "SELECT id, updated_at FROM project WHERE external_id = ?", arguments: [external])
        let record = try Row.fetchOne(
            db, sql: "SELECT source_hash, imported_at FROM import_record WHERE external_id = ?", arguments: [external])

        if let existing {
            let id: String = existing["id"]
            state.projectIDs[project.id] = id
            if (record?["source_hash"] as String?) == hash {
                report.projects.unchanged += 1
            } else if !options.force, let importedAt = record?["imported_at"] as Date?,
                (existing["updated_at"] as Date) > importedAt
            {
                report.projects.editedLocally += 1
            } else {
                let key = uniqueProjectKey(db, name: project.name, excluding: id)
                try db.execute(
                    sql: """
                        UPDATE project SET name = ?, name_key = ?, description = ?, color = ?, icon = ?, archived_at = ?, updated_at = ? WHERE id = ?
                        """,
                    arguments: [
                        key.name, key.key, description, color, project.icon.map(ProjectIcons.normalized), archivedAt,
                        (project.updatedAt ?? now), id,
                    ])
                try saveRecord(db, external, "project", id, hash)
                report.projects.updated += 1
            }
        } else if let adopted = try Row.fetchOne(
            db, sql: "SELECT id, description, icon FROM project WHERE name_key = ? AND external_id IS NULL",
            arguments: [Reference.projectKey(project.name)]
        ) {
            // A project with this name already exists in Arc: the imported tickets join it instead of making "Name (Linear)".
            let id: String = adopted["id"]
            try db.execute(
                sql: "UPDATE project SET external_id = ?, description = ?, icon = ? WHERE id = ?",
                arguments: [
                    external,
                    (adopted["description"] as String).isEmpty ? description : adopted["description"] as String,
                    (adopted["icon"] as String?) ?? project.icon.map(ProjectIcons.normalized), id,
                ])
            try saveRecord(db, external, "project", id, hash)
            state.projectIDs[project.id] = id
            report.projects.updated += 1
            report.warnings.append(
                "Project '\(project.name)' already existed in Arc; the imported tickets were added to it.")
        } else {
            let key = uniqueProjectKey(db, name: project.name, excluding: nil)
            if key.name != project.name {
                report.warnings.append(
                    "A project named '\(project.name)' already exists in Arc; the imported one is called '\(key.name)'."
                )
            }
            let id = UUID().uuidString
            try Project(
                id: id, name: key.name, nameKey: key.key, description: description, color: color,
                icon: project.icon.map(ProjectIcons.normalized), externalId: external,
                archivedAt: archivedAt, createdAt: project.createdAt ?? now, updatedAt: project.updatedAt ?? now
            ).insert(db)
            try saveRecord(db, external, "project", id, hash)
            state.projectIDs[project.id] = id
            report.projects.created += 1
        }

        for (order, milestone) in project.milestones.enumerated() {
            try importMilestone(
                db, milestone, order: order, projectSourceID: project.id, projectID: state.projectIDs[project.id]!,
                state: &state, report: &report, now: now)
        }
    }

    private func uniqueProjectKey(_ db: Database, name: String, excluding id: String?) -> (name: String, key: String) {
        var candidate = name
        var attempt = 1
        while true {
            let key = Reference.projectKey(candidate)
            let clash =
                (try? String.fetchOne(
                    db, sql: "SELECT id FROM project WHERE name_key = ? AND id <> ?", arguments: [key, id ?? ""]))
                ?? nil
            if clash == nil { return (candidate, key) }
            attempt += 1
            candidate = attempt == 2 ? "\(name) (Linear)" : "\(name) (Linear \(attempt - 1))"
        }
    }

    private func importMilestone(
        _ db: Database, _ milestone: LinearSource.Milestone, order: Int, projectSourceID: String, projectID: String,
        state: inout State, report: inout LinearImportReport, now: Date
    ) throws {
        let external = "linear:milestone:\(milestone.id)"
        let hash = LinearSource.hash([
            "name": milestone.name, "description": milestone.description, "sort": milestone.sortOrder ?? Double(order),
            "target": milestone.targetDate?.timeIntervalSince1970 ?? 0, "project": projectID,
        ])
        state.milestoneIDs["\(projectSourceID)/\(milestone.name)"] = nil
        if let existing = try Milestone.fetchOne(
            db, sql: "SELECT * FROM milestone WHERE external_id = ?", arguments: [external])
        {
            let id = existing.id
            state.milestoneIDs["\(projectSourceID)/\(milestone.name)"] = id
            if try String.fetchOne(
                db, sql: "SELECT source_hash FROM import_record WHERE external_id = ?", arguments: [external]) == hash
            {
                report.milestones.unchanged += 1
            } else {
                if existing.projectId != projectID { state.movedMilestones.insert(id) }
                try db.execute(
                    sql:
                        "UPDATE milestone SET project_id = ?, name = ?, description = ?, target_date = ?, sort_order = ?, updated_at = ? WHERE id = ?",
                    arguments: [
                        projectID, milestone.name, milestone.description, milestone.targetDate,
                        milestone.sortOrder ?? Double(order), now, id,
                    ])
                try saveRecord(db, external, "milestone", id, hash)
                report.milestones.updated += 1
            }
        } else {
            let id = UUID().uuidString
            try Milestone(
                id: id, projectId: projectID, name: milestone.name, description: milestone.description,
                targetDate: milestone.targetDate,
                sortOrder: milestone.sortOrder ?? Double(order), externalId: external, createdAt: now, updatedAt: now
            ).insert(db)
            try saveRecord(db, external, "milestone", id, hash)
            state.milestoneIDs["\(projectSourceID)/\(milestone.name)"] = id
            report.milestones.created += 1
        }
    }

    // MARK: Tickets

    static func status(for issue: LinearSource.Issue) -> TicketStatus? {
        switch issue.statusName.lowercased() {
        case "backlog", "triage": return .backlog
        case "todo": return .todo
        case "in progress": return .inProgress
        case "in review": return .inReview
        case "done": return .done
        case "canceled", "cancelled", "duplicate": return .canceled
        default: break
        }
        switch issue.statusType {
        case "backlog", "triage": return .backlog
        case "unstarted": return .todo
        case "started": return .inProgress
        case "completed": return .done
        case "canceled", "duplicate": return .canceled
        default: return nil
        }
    }

    private func importTicket(
        _ db: Database, _ issue: LinearSource.Issue, key: TicketKey, projectSourceID: String, projectID: String,
        state: inout State, report: inout LinearImportReport, now: Date,
        newByStatus: inout [TicketStatus: [(id: String, updated: Date)]]
    ) throws {
        let external = "linear:issue:\(issue.uuid)"
        var status = Self.status(for: issue)
        if status == nil {
            report.warnings.append("\(issue.identifier): unknown status '\(issue.statusName)'; imported as Todo.")
            status = .todo
        }
        let priority = TicketPriority(rawValue: issue.priority) ?? .none
        let milestoneID = issue.milestone.flatMap { state.milestoneIDs["\(projectSourceID)/\($0)"] }
        if issue.milestone != nil && milestoneID == nil {
            report.warnings.append(
                "\(issue.identifier): milestone '\(issue.milestone ?? "")' is not in the project's milestones; left unset."
            )
        }
        let description = Self.convertEmbeds(issue.description)
        // The fingerprint covers everything this import writes for the ticket, so any change in the export shows up.
        let hash = LinearSource.hash(
            [
                "t": issue.title, "d": description, "s": status!.rawValue, "p": priority.rawValue, "proj": projectID,
                "m": milestoneID ?? "",
                "parent": issue.parentIdentifier ?? "", "labels": issue.labels.sorted(),
                "dates": [
                    issue.createdAt, issue.updatedAt, issue.startedAt, issue.completedAt, issue.canceledAt,
                    issue.archivedAt,
                ].map { $0?.timeIntervalSince1970 ?? 0 },
                "links": issue.links.map { [$0.id, $0.title, $0.url] }, "url": issue.url ?? "",
                "rel": [
                    issue.blocks.sorted(), issue.blockedBy.sorted(), issue.related.sorted(), issue.duplicateOf.sorted(),
                ],
                "comments": issue.comments.map {
                    [
                        $0.id, $0.parentId ?? "", Self.convertEmbeds($0.body), $0.author ?? "",
                        $0.updatedAt?.timeIntervalSince1970 ?? 0,
                    ]
                },
                "files": downloadedFiles(for: issue).map { $0.path.path },
            ] as [String: Any])

        let byExternal = try Row.fetchOne(
            db, sql: "SELECT id, updated_at FROM ticket WHERE external_id = ?", arguments: [external])
        let record = try Row.fetchOne(
            db, sql: "SELECT source_hash, imported_at FROM import_record WHERE external_id = ?", arguments: [external])

        if let byExternal {
            let id: String = byExternal["id"]
            state.ticketIDs[issue.identifier] = id
            if !options.force, (record?["source_hash"] as String?) == hash {
                report.tickets.unchanged += 1
                return
            }
            if !options.force, let importedAt = record?["imported_at"] as Date?,
                (byExternal["updated_at"] as Date) > importedAt
            {
                report.tickets.editedLocally += 1
                state.skipped.insert(issue.identifier)
                report.warnings.append(
                    "\(issue.identifier) was edited in Arc after the last import; left as is (use --force to overwrite)."
                )
                return
            }
            try db.execute(
                sql: """
                    UPDATE ticket SET title = ?, description = ?, status = ?, priority = ?, project_id = ?, milestone_id = ?,
                        created_at = ?, updated_at = ?, started_at = ?, completed_at = ?, canceled_at = ?, archived_at = ?
                    WHERE id = ?
                    """,
                arguments: [
                    issue.title, description, status!.rawValue, priority.rawValue, projectID, milestoneID,
                    (issue.createdAt ?? now), (issue.updatedAt ?? now),
                    issue.startedAt, issue.completedAt,
                    issue.canceledAt, issue.archivedAt, id,
                ])
            try self.saveRecord(db, external, "ticket", id, hash)
            state.processed.insert(issue.identifier)
            report.tickets.updated += 1
            return
        }

        // Imported TEMP keys occupy their own namespace; never adopt a native local alias.
        if let clash = try Row.fetchOne(
            db,
            sql: """
                SELECT id, external_id FROM ticket WHERE prefix = ? AND number = ?
                AND (prefix <> 'TEMP' OR external_id IS NOT NULL)
                """, arguments: [key.prefix, key.number])
        {
            state.ticketIDs[issue.identifier] = clash["id"]
            state.skipped.insert(issue.identifier)
            report.errors.append(
                "\(issue.identifier) already exists in Arc and was not created by this import (\((clash["external_id"] as String?) ?? "no external id")); skipped."
            )
            return
        }
        let id = UUID().uuidString
        try Ticket(
            id: id, prefix: key.prefix, number: key.number, projectId: projectID, parentId: nil, title: issue.title,
            description: description,
            status: status!, priority: priority, sortKey: 0, createdAt: issue.createdAt ?? now,
            updatedAt: issue.updatedAt ?? now,
            startedAt: issue.startedAt, completedAt: issue.completedAt, canceledAt: issue.canceledAt,
            archivedAt: issue.archivedAt,
            milestoneId: milestoneID, externalId: external
        ).insert(db)
        try self.saveRecord(db, external, "ticket", id, hash)
        state.ticketIDs[issue.identifier] = id
        state.processed.insert(issue.identifier)
        newByStatus[status!, default: []].append((id, issue.updatedAt ?? now))
        report.tickets.created += 1
    }

    // MARK: Labels

    private func syncLabels(
        _ db: Database, _ issue: LinearSource.Issue, ticketID: String, report: inout LinearImportReport, now: Date
    ) throws {
        var wanted: [String] = []
        for name in issue.labels {
            let known = try TicketLabel.fetchOne(
                db, sql: "SELECT * FROM label WHERE name_key = ?", arguments: [ArcStore.labelKey(name)])
            let label = try ArcStore.findOrCreateLabel(db, name: name, at: now)
            if known == nil {
                try saveRecord(db, "linear:label:\(label.id)", "label", label.id, LinearSource.hash(name))
                report.labels.created += 1
            }
            wanted.append(label.id)
        }
        let current = Set(
            try String.fetchAll(db, sql: "SELECT label_id FROM ticket_label WHERE ticket_id = ?", arguments: [ticketID])
        )
        let target = Set(wanted)
        for id in current.subtracting(target) {
            try db.execute(
                sql: "DELETE FROM ticket_label WHERE ticket_id = ? AND label_id = ?", arguments: [ticketID, id])
        }
        for id in target.subtracting(current) {
            try db.execute(
                sql: "INSERT INTO ticket_label (ticket_id, label_id) VALUES (?, ?)", arguments: [ticketID, id])
        }
    }

    // MARK: Attachments

    private func downloadedFiles(for issue: LinearSource.Issue) -> [(url: String, path: URL)] {
        var urls = LinearSource.uploadURLs(in: issue.description)
        for comment in issue.comments { urls += LinearSource.uploadURLs(in: comment.body) }
        urls += issue.links.map(\.url).filter { $0.hasPrefix("https://uploads.linear.app/") }
        var seen = Set<String>()
        return urls.filter { seen.insert($0).inserted }.compactMap { url in downloaded[url].map { (url, $0) } }
    }

    private func syncAttachments(
        _ db: Database, _ issue: LinearSource.Issue, ticketID: String, report: inout LinearImportReport, now: Date
    ) throws {
        var wanted:
            [String: (kind: AttachmentKind, title: String, url: String?, path: String?, mime: String?, size: Int?)] =
                [:]
        if let url = issue.url {
            wanted["linear:link:\(issue.uuid)"] = (.link, "Open \(issue.identifier) in Linear", url, nil, nil, nil)
        }
        for link in issue.links where !link.url.hasPrefix("https://uploads.linear.app/") {
            wanted["linear:attachment:\(link.id)"] = (.link, link.title, link.url, nil, nil, nil)
        }
        for (url, fileURL) in downloadedFiles(for: issue) {
            let relative = fileURL.path.replacingOccurrences(of: attachmentsDirectory.path + "/", with: "")
            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? nil
            let mime =
                ArcStore.mimeType(forFilename: source.embedNames[url] ?? fileURL.lastPathComponent)
                ?? ArcStore.sniffMimeType(of: fileURL)
            wanted["linear:file:\(issue.uuid):\(LinearSource.hash(url).prefix(12))"] = (
                .file, source.embedNames[url] ?? fileURL.lastPathComponent, url, relative, mime, size
            )
        }
        let existing = try Row.fetchAll(
            db, sql: "SELECT external_id FROM attachment WHERE ticket_id = ? AND external_id LIKE 'linear:%'",
            arguments: [ticketID]
        )
        .compactMap { $0["external_id"] as String? }
        for (external, item) in wanted.sorted(by: { $0.key < $1.key }) {
            let filename = item.path.map { ArcStore.safeFilename(($0 as NSString).lastPathComponent) }
            if existing.contains(external) {
                try db.execute(
                    sql:
                        "UPDATE attachment SET title = ?, url = ?, path = ?, mime_type = ?, size = ?, filename = ? WHERE external_id = ?",
                    arguments: [item.title, item.url, item.path, item.mime, item.size, filename, external])
                report.attachments.updated += 1
            } else {
                try Attachment(
                    id: UUID().uuidString, ticketId: ticketID, kind: item.kind, title: item.title, url: item.url,
                    path: item.path,
                    mimeType: item.mime, size: item.size, externalId: external, createdAt: issue.createdAt ?? now,
                    filename: filename
                ).insert(db)
                report.attachments.created += 1
            }
        }
        for external in existing where wanted[external] == nil {
            try db.execute(sql: "DELETE FROM attachment WHERE external_id = ?", arguments: [external])
            report.attachments.removed += 1
        }
    }

    // MARK: Comments

    private func syncComments(
        _ db: Database, _ issue: LinearSource.Issue, ticketID: String, report: inout LinearImportReport, now: Date
    ) throws {
        var localIDs: [String: String] = [:]  // source comment id → local id
        let existing = Dictionary(
            uniqueKeysWithValues: try Row.fetchAll(
                db,
                sql: "SELECT id, external_id FROM comment WHERE ticket_id = ? AND external_id LIKE 'linear:comment:%'",
                arguments: [ticketID]
            )
            .map { ($0["external_id"] as String, $0["id"] as String) })
        for comment in issue.comments {
            let external = "linear:comment:\(comment.id)"
            let body = Self.convertEmbeds(comment.body)
            if let id = existing[external] {
                localIDs[comment.id] = id
                try db.execute(
                    sql: "UPDATE comment SET body = ?, author_name = ?, created_at = ?, updated_at = ? WHERE id = ?",
                    arguments: [body, comment.author, (comment.createdAt ?? now), comment.updatedAt, id])
                report.comments.updated += 1
            } else {
                let id = UUID().uuidString
                try Comment(
                    id: id, ticketId: ticketID, body: body, author: .user, createdAt: comment.createdAt ?? now,
                    parentId: nil,
                    authorName: comment.author, updatedAt: comment.updatedAt, externalId: external
                ).insert(db)
                localIDs[comment.id] = id
                report.comments.created += 1
            }
        }
        for comment in issue.comments {
            let parent = comment.parentId.flatMap { localIDs[$0] }
            if comment.parentId != nil && parent == nil {
                report.warnings.append(
                    "\(issue.identifier): a reply's parent comment is not in the export; imported as a top-level comment."
                )
            }
            try db.execute(
                sql: "UPDATE comment SET parent_id = ? WHERE id = ?", arguments: [parent, localIDs[comment.id]!])
        }
        let wanted = Set(issue.comments.map { "linear:comment:\($0.id)" })
        for (external, id) in existing where !wanted.contains(external) {
            try db.execute(sql: "DELETE FROM comment WHERE id = ?", arguments: [id])
            report.comments.removed += 1
        }
    }

    // MARK: Relations

    private func collectRelations(_ issue: LinearSource.Issue, state: inout State, report: inout LinearImportReport) {
        func add(_ other: String, from: String, to: String, type: RelationType) {
            guard let fromID = state.ticketIDs[from], let toID = state.ticketIDs[to] else {
                report.warnings.append(
                    "\(issue.identifier): related ticket \(other) is not in the export; that relation was skipped.")
                return
            }
            var (a, b) = (fromID, toID)
            if type == .related, a > b { swap(&a, &b) }
            state.expectedRelations["linear:relation:\(type.rawValue):\(a):\(b)"] = (a, b, type)
        }
        for other in issue.blocks { add(other, from: issue.identifier, to: other, type: .blocks) }
        for other in issue.blockedBy { add(other, from: other, to: issue.identifier, type: .blocks) }
        for other in issue.related { add(other, from: issue.identifier, to: other, type: .related) }
        for other in issue.duplicateOf { add(other, from: issue.identifier, to: other, type: .duplicate) }
    }

    private func syncRelations(_ db: Database, state: State, report: inout LinearImportReport, now: Date) throws {
        let previous = Dictionary(
            uniqueKeysWithValues: try Row.fetchAll(
                db, sql: "SELECT external_id, local_id FROM import_record WHERE kind = 'relation'"
            )
            .map { ($0["external_id"] as String, $0["local_id"] as String) })
        for (external, relation) in state.expectedRelations.sorted(by: { $0.key < $1.key }) {
            if previous[external] != nil,
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM relation WHERE id = ?)", arguments: [previous[external]!])
                    == true
            {
                report.relations.unchanged += 1
                continue
            }
            if let existing = try String.fetchOne(
                db, sql: "SELECT id FROM relation WHERE from_id = ? AND to_id = ? AND type = ?",
                arguments: [relation.from, relation.to, relation.type])
            {
                try saveRecord(db, external, "relation", existing, "r")
                report.relations.unchanged += 1
                continue
            }
            let id = UUID().uuidString
            try TicketRelation(id: id, fromId: relation.from, toId: relation.to, type: relation.type, createdAt: now)
                .insert(db)
            try saveRecord(db, external, "relation", id, "r")
            report.relations.created += 1
        }
        // Relations an earlier run created that the export no longer has (only between tickets this run owns).
        let owned = Set(state.processed.compactMap { state.ticketIDs[$0] })
        for (external, local) in previous where state.expectedRelations[external] == nil {
            guard
                let row = try Row.fetchOne(
                    db, sql: "SELECT from_id, to_id FROM relation WHERE id = ?", arguments: [local])
            else {
                try db.execute(sql: "DELETE FROM import_record WHERE external_id = ?", arguments: [external])
                continue
            }
            guard owned.contains(row["from_id"] as String) || owned.contains(row["to_id"] as String) else { continue }
            try db.execute(sql: "DELETE FROM relation WHERE id = ?", arguments: [local])
            try db.execute(sql: "DELETE FROM import_record WHERE external_id = ?", arguments: [external])
            report.relations.removed += 1
        }
    }

    // MARK: Verification

    /// Re-reads what is in the database and compares it with the export, so a mistake shows up immediately.
    func verify(_ db: Database, _ report: inout LinearImportReport) throws {
        let state = finalState
        var verified = 0
        for issue in source.issues {
            guard let id = state.ticketIDs[issue.identifier] else { continue }
            if state.skipped.contains(issue.identifier) { continue }
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM ticket WHERE id = ?", arguments: [id]) else {
                report.errors.append("\(issue.identifier) is missing after import.")
                continue
            }
            // A ticket edited in Arc is deliberately different from the export.
            if !state.processed.contains(issue.identifier), try isEditedLocally(db, issue: issue, row: row) { continue }
            var problems: [String] = []
            if (row["title"] as String) != issue.title { problems.append("title") }
            let parent = try String.fetchOne(
                db, sql: "SELECT prefix || '-' || number FROM ticket WHERE id = ?",
                arguments: [row["parent_id"] as String? ?? ""])
            if parent != issue.parentIdentifier
                && !(issue.parentIdentifier != nil && state.ticketIDs[issue.parentIdentifier!] == nil)
            {
                problems.append("parent")
            }
            let labels = try String.fetchAll(
                db,
                sql: "SELECT label.name_key FROM label JOIN ticket_label ON label_id = label.id WHERE ticket_id = ?",
                arguments: [id])
            if Set(labels) != Set(issue.labels.map(ArcStore.labelKey)) { problems.append("labels") }
            let comments =
                try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM comment WHERE ticket_id = ? AND external_id LIKE 'linear:comment:%'",
                    arguments: [id]) ?? 0
            if comments != issue.comments.count { problems.append("comments (\(comments) of \(issue.comments.count))") }
            if let created = issue.createdAt, abs((row["created_at"] as Date).timeIntervalSince(created)) > 0.001 {
                problems.append("created date")
            }
            if problems.isEmpty {
                verified += 1
            } else {
                report.errors.append(
                    "\(issue.identifier) does not match the export: \(problems.joined(separator: ", ")).")
            }
        }
        report.verifiedTickets = verified

        for (external, relation) in state.expectedRelations {
            let present =
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM relation WHERE from_id = ? AND to_id = ? AND type = ?)",
                    arguments: [relation.from, relation.to, relation.type]) ?? false
            if !present { report.errors.append("Relation \(external) is missing after import.") }
        }
        let expectedTickets = source.issues.filter { $0.key != nil }.count
        let found =
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ticket WHERE external_id LIKE 'linear:issue:%'") ?? 0
        if found < expectedTickets - state.skipped.count {
            report.errors.append("The export has \(expectedTickets) issues but only \(found) imported tickets exist.")
        }
    }

    private func isEditedLocally(_ db: Database, issue: LinearSource.Issue, row: Row) throws -> Bool {
        guard
            let record = try Row.fetchOne(
                db, sql: "SELECT imported_at FROM import_record WHERE external_id = ?",
                arguments: ["linear:issue:\(issue.uuid)"])
        else { return false }
        return (row["updated_at"] as Date) > (record["imported_at"] as Date)
    }

    // MARK: Helpers

    private func saveRecord(_ db: Database, _ external: String, _ kind: String, _ local: String, _ hash: String) throws
    {
        try db.execute(
            sql:
                "INSERT OR REPLACE INTO import_record (external_id, kind, local_id, source_hash, imported_at) VALUES (?, ?, ?, ?, ?)",
            arguments: [external, kind, local, hash, importedAt])
    }

    /// Linear stores uploaded files, videos and images as `<linear-embed>` elements holding JSON. They become plain
    /// Markdown (an image, or a link carrying the file's real name) so they read well and the links can be rewritten.
    static func convertEmbeds(_ text: String) -> String {
        guard text.contains("<linear-embed") else { return text }
        let source = text as NSString
        var result = ""
        var cursor = 0
        for match in LinearSource.embedPattern.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            result += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            cursor = match.range.location + match.range.length
            let kind = source.substring(with: match.range(at: 1))
            let json = source.substring(with: match.range(at: 2))
            guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
                let url = (object["src"] as? String) ?? (object["href"] as? String)
            else {
                result += source.substring(with: match.range)
                continue
            }
            let name =
                ((object["name"] as? String) ?? (object["title"] as? String) ?? URL(string: url)?.lastPathComponent
                    ?? "file")
                .replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            result += kind == "image" ? "![\(name)](\(url))" : "[\(name)](\(url))"
        }
        result += source.substring(from: cursor)
        return result
    }

}

extension ArcStore {
    static func mimeType(forFilename name: String) -> String? {
        switch (name as NSString).pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "heic": "image/heic"
        case "svg": "image/svg+xml"
        case "mov": "video/quicktime"
        case "mp4": "video/mp4"
        case "pdf": "application/pdf"
        case "txt", "log": "text/plain"
        case "md": "text/markdown"
        case "json": "application/json"
        case "zip": "application/zip"
        default: nil
        }
    }
}

extension ArcStore {
    /// Identifies common image/video/PDF files by their first bytes, for downloads that have no file extension.
    static func sniffMimeType(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url), let head = try? handle.read(upToCount: 12) else {
            return nil
        }
        try? handle.close()
        let bytes = [UInt8](head)
        func starts(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + prefix.count && Array(bytes[offset..<(offset + prefix.count)]) == prefix
        }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if starts(Array("GIF8".utf8)) { return "image/gif" }
        if starts(Array("RIFF".utf8)) && starts(Array("WEBP".utf8), at: 8) { return "image/webp" }
        if starts(Array("%PDF".utf8)) { return "application/pdf" }
        if starts(Array("ftyp".utf8), at: 4) { return "video/quicktime" }
        return nil
    }
}
