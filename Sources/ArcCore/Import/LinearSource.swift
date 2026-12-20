import CryptoKit
import Foundation

/// The files a Linear export consists of, parsed leniently (the export is JSON written by an agent, so
/// missing or oddly-shaped fields become nil instead of failing the whole import).
struct LinearSource {
    struct Milestone {
        var id: String
        var name: String
        var description: String
        var sortOrder: Double?
        var targetDate: Date?
        var raw: [String: Any]
    }

    struct Project {
        var id: String
        var name: String
        var summary: String
        var description: String
        var color: String?
        var icon: String?
        var statusType: String
        var createdAt: Date?
        var updatedAt: Date?
        var completedAt: Date?
        var canceledAt: Date?
        var milestones: [Milestone]
        var raw: [String: Any]
    }

    struct Comment {
        var id: String
        var parentId: String?
        var body: String
        var author: String?
        var createdAt: Date?
        var updatedAt: Date?
        var raw: [String: Any]
    }

    struct Link {
        var id: String
        var title: String
        var url: String
    }

    struct Issue {
        var uuid: String
        var identifier: String
        var title: String
        var description: String
        var statusName: String
        var statusType: String
        var priority: Int
        var url: String?
        var project: String?
        var milestone: String?
        var parentIdentifier: String?
        var labels: [String]
        var links: [Link]
        var blocks: [String]
        var blockedBy: [String]
        var related: [String]
        var duplicateOf: [String]
        var comments: [Comment]
        var createdAt: Date?
        var updatedAt: Date?
        var startedAt: Date?
        var completedAt: Date?
        var canceledAt: Date?
        var archivedAt: Date?
        var raw: [String: Any]

        var key: TicketKey? { try? Reference.ticketKey(identifier) }
    }

    var teamName: String?
    var projects: [Project]
    var issues: [Issue]
    var warnings: [String]

    // MARK: Loading

    static func load(directory: URL) throws -> LinearSource {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else {
            throw ArcError.invalidArgument("The export folder \(directory.path) does not exist.")
        }
        var warnings: [String] = []
        func json(_ url: URL) throws -> Any {
            do { return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) } catch {
                throw ArcError.invalidArgument(
                    "\(url.lastPathComponent) is not valid JSON: \(error.localizedDescription)")
            }
        }

        var teamName: String?
        let teamsURL = directory.appendingPathComponent("teams.json")
        if fm.fileExists(atPath: teamsURL.path),
            let teams = try json(teamsURL) as? [[String: Any]]
                ?? ((try json(teamsURL) as? [String: Any])?["teams"] as? [[String: Any]])
        {
            teamName = teams.first?["name"] as? String
        }

        var projects: [Project] = []
        let projectsURL = directory.appendingPathComponent("projects.json")
        if fm.fileExists(atPath: projectsURL.path) {
            let array = (try json(projectsURL) as? [[String: Any]]) ?? []
            for raw in array {
                guard let id = raw["id"] as? String, let name = raw["name"] as? String else {
                    warnings.append("A project without an id or name in projects.json was skipped.")
                    continue
                }
                let status = (raw["status"] as? [String: Any])?["type"] as? String ?? ""
                let milestones: [Milestone] = (raw["milestones"] as? [[String: Any]] ?? []).compactMap { m in
                    guard let mid = m["id"] as? String, let mname = m["name"] as? String else { return nil }
                    return Milestone(
                        id: mid, name: mname, description: m["description"] as? String ?? "",
                        sortOrder: (m["sortOrder"] as? NSNumber)?.doubleValue,
                        targetDate: (m["targetDate"] as? String).flatMap(parseDate), raw: m
                    )
                }
                projects.append(
                    Project(
                        id: id, name: name, summary: raw["summary"] as? String ?? "",
                        description: raw["description"] as? String ?? "",
                        color: raw["color"] as? String, icon: raw["icon"] as? String, statusType: status,
                        createdAt: date(raw["createdAt"]), updatedAt: date(raw["updatedAt"]),
                        completedAt: date(raw["completedAt"]), canceledAt: date(raw["canceledAt"]),
                        milestones: milestones, raw: raw
                    ))
            }
        } else {
            warnings.append("projects.json is missing; issues will be filed under their project names only.")
        }

        var issues: [Issue] = []
        var seen = Set<String>()
        let files = try fm.contentsOfDirectory(atPath: directory.path).filter {
            $0.hasPrefix("issues-") && $0.hasSuffix(".json")
        }.sorted()
        for file in files {
            guard let array = try json(directory.appendingPathComponent(file)) as? [[String: Any]] else {
                throw ArcError.invalidArgument("\(file) must contain a JSON array of issues.")
            }
            for raw in array {
                guard let identifier = raw["id"] as? String, let uuid = raw["uuid"] as? String ?? raw["id"] as? String,
                    let title = raw["title"] as? String
                else {
                    warnings.append("An issue without an id or title in \(file) was skipped.")
                    continue
                }
                guard seen.insert(identifier).inserted else {
                    warnings.append("\(identifier) appears more than once; the first copy was used.")
                    continue
                }
                issues.append(parseIssue(raw, identifier: identifier, uuid: uuid, title: title))
            }
        }
        return LinearSource(teamName: teamName, projects: projects, issues: issues, warnings: warnings)
    }

    private static func parseIssue(_ raw: [String: Any], identifier: String, uuid: String, title: String) -> Issue {
        func refs(_ value: Any?) -> [String] {
            if let list = value as? [[String: Any]] { return list.compactMap { $0["id"] as? String } }
            if let one = value as? [String: Any], let id = one["id"] as? String { return [id] }
            return []
        }
        let relations = raw["relations"] as? [String: Any] ?? [:]
        let comments: [Comment] = (raw["comments"] as? [[String: Any]] ?? []).compactMap { c in
            guard let id = c["id"] as? String, let body = c["body"] as? String else { return nil }
            return Comment(
                id: id, parentId: c["parentId"] as? String, body: body,
                author: (c["author"] as? [String: Any])?["name"] as? String,
                createdAt: date(c["createdAt"]), updatedAt: date(c["updatedAt"]), raw: c
            )
        }
        let links: [Link] = (raw["attachments"] as? [[String: Any]] ?? []).compactMap { a in
            guard let id = a["id"] as? String, let url = a["url"] as? String else { return nil }
            return Link(id: id, title: (a["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? url, url: url)
        }
        let milestone: String? =
            (raw["projectMilestone"] as? [String: Any])?["name"] as? String ?? raw["projectMilestone"] as? String
        return Issue(
            uuid: uuid, identifier: identifier, title: title, description: raw["description"] as? String ?? "",
            statusName: raw["status"] as? String ?? "", statusType: raw["statusType"] as? String ?? "",
            priority: ((raw["priority"] as? [String: Any])?["value"] as? NSNumber)?.intValue
                ?? (raw["priority"] as? NSNumber)?.intValue ?? 0,
            url: raw["url"] as? String, project: raw["project"] as? String, milestone: milestone,
            parentIdentifier: raw["parentId"] as? String,
            labels: (raw["labels"] as? [Any] ?? []).compactMap {
                ($0 as? String) ?? ($0 as? [String: Any])?["name"] as? String
            },
            links: links, blocks: refs(relations["blocks"]), blockedBy: refs(relations["blockedBy"]),
            related: refs(relations["relatedTo"]), duplicateOf: refs(relations["duplicateOf"]),
            comments: comments, createdAt: date(raw["createdAt"]), updatedAt: date(raw["updatedAt"]),
            startedAt: date(raw["startedAt"]), completedAt: date(raw["completedAt"]),
            canceledAt: date(raw["canceledAt"]),
            archivedAt: date(raw["archivedAt"]), raw: raw
        )
    }

    // MARK: Helpers

    static func date(_ value: Any?) -> Date? { (value as? String).flatMap(parseDate) }

    static func parseDate(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: string) { return date }
        let day = ISO8601DateFormatter()
        day.formatOptions = [.withFullDate]
        return day.date(from: string)
    }

    /// A stable fingerprint of whatever dictionary or array describes an entity.
    static func hash(_ object: Any) -> String {
        let data =
            (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let embedPattern = try! NSRegularExpression(
        pattern: #"<linear-embed\s+node-type="([a-z]+)">(\{.*?\})</linear-embed>"#, options: [.dotMatchesLineSeparators]
    )

    /// Hosted uploads (images, videos, files) mentioned in text.
    static let uploadPattern = try! NSRegularExpression(pattern: #"https://uploads\.linear\.app/[^\s)"'\]>\\]+"#)

    static func uploadURLs(in text: String) -> [String] {
        uploadPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    /// Every hosted-upload URL the export references, in a stable order.
    var uploadURLs: [String] {
        var urls: [String] = []
        for issue in issues {
            urls += Self.uploadURLs(in: issue.description)
            for comment in issue.comments { urls += Self.uploadURLs(in: comment.body) }
            urls += issue.links.map(\.url).filter { $0.hasPrefix("https://uploads.linear.app/") }
        }
        var seen = Set<String>()
        return urls.filter { seen.insert($0).inserted }
    }

    /// The real file name for each hosted upload, taken from the `<linear-embed>` elements that mention it.
    var embedNames: [String: String] {
        var names: [String: String] = [:]
        var texts: [String] = []
        for issue in issues {
            texts.append(issue.description)
            texts += issue.comments.map(\.body)
        }
        for text in texts where text.contains("<linear-embed") {
            let nsText = text as NSString
            for match in Self.embedPattern.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
                guard
                    let object =
                        (try? JSONSerialization.jsonObject(with: Data(nsText.substring(with: match.range(at: 2)).utf8)))
                        as? [String: Any],
                    let url = (object["src"] as? String) ?? (object["href"] as? String),
                    let name = object["name"] as? String ?? object["title"] as? String
                else { continue }
                names[url] = name
            }
        }
        return names
    }
}
