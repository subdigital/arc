#if os(iOS)
    import ArcCore
    import ArcUI
    import SwiftUI

    /// Searches every ticket and returns the one the user taps (parents and relations, task 6.5).
    struct TicketPickerSheet: View {
        @Environment(AppModel.self) private var app
        @Environment(\.dismiss) private var dismiss
        let title: String
        var excluding: Set<String> = []
        var noneTitle: String?
        let onPick: (Ticket?) -> Void
        @State private var text = ""
        @State private var results: [TicketSummary] = []

        var body: some View {
            NavigationStack {
                List {
                    if let noneTitle {
                        Button(noneTitle) { pick(nil) }
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(results.filter { !excluding.contains($0.id) }) { summary in
                        Button {
                            pick(summary.ticket)
                        } label: {
                            TicketRowContent(summary: summary, showsProject: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Theme.bgContent)
                .searchable(
                    text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search tickets"
                )
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
                .task(id: text) { await search() }
            }
        }

        private func pick(_ ticket: Ticket?) {
            onPick(ticket)
            dismiss()
        }

        private func search() async {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            let query = TicketQuery(text: trimmed.isEmpty ? nil : trimmed, includeClosed: !trimmed.isEmpty, limit: 60)
            let found = (try? await app.store.tickets(matching: query)) ?? []
            guard !Task.isCancelled else { return }
            results = MobileSearch.rank(found, for: trimmed)
        }
    }

    /// Chooses a parent for the tickets in `app.parentPicking`.
    struct ParentPickerSheet: View {
        @Environment(AppModel.self) private var app
        let ticketIDs: [String]

        var body: some View {
            TicketPickerSheet(title: "Set Parent", excluding: Set(ticketIDs), noneTitle: "No Parent") { parent in
                Task { await app.setParent(parent?.id, for: ticketIDs) }
            }
        }
    }
#endif
