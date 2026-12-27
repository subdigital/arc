import Foundation

/// Persists unposted comment text per ticket so it survives view rebuilds (layout changes, window
/// switches) and relaunches. Empty or whitespace-only text clears the entry.
package struct CommentDraftStore {
    private let defaults: UserDefaults
    private let key: String

    package init(defaults: UserDefaults = .standard, key: String = "arc.commentDrafts.v1") {
        self.defaults = defaults
        self.key = key
    }

    package func load(ticketID: String) -> String {
        all()[ticketID] ?? ""
    }

    package func save(_ text: String, ticketID: String) {
        var drafts = all()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            drafts.removeValue(forKey: ticketID)
        } else {
            drafts[ticketID] = text
        }
        defaults.set(drafts, forKey: key)
    }

    private func all() -> [String: String] {
        defaults.dictionary(forKey: key) as? [String: String] ?? [:]
    }
}
