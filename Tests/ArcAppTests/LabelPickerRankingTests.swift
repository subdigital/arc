import Foundation
import Testing

@testable import ArcApp
@testable import ArcCore

@Suite struct LabelPickerRankingTests {
    private func label(_ name: String) -> TicketLabel {
        TicketLabel(
            id: name, name: name, nameKey: name.lowercased(), color: "#888888", description: "", externalId: nil,
            createdAt: Date(timeIntervalSince1970: 0))
    }

    @Test func ranksExactThenPrefixThenWordPrefixThenSubstring() {
        let labels = ["bug-fix", "prefix", "ficklebot", "fi", "a-fiddle"].map(label)
        let names = LabelPicker.rank(labels, query: "Fi").map(\.name)
        #expect(names == ["fi", "ficklebot", "bug-fix", "a-fiddle", "prefix"])
    }

    @Test func emptyQueryKeepsOrderAndNoMatchIsEmpty() {
        let labels = ["b", "a"].map(label)
        #expect(LabelPicker.rank(labels, query: " ").map(\.name) == ["b", "a"])
        #expect(LabelPicker.rank(labels, query: "zzz").isEmpty)
    }
}
