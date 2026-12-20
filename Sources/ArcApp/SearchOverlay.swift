import ArcCore
import ArcUI
import SwiftUI

/// Floating ticket search, opened with ⌘O. Matches ticket number, title and description across all projects.
/// ↑ ↓ move, ↩ opens, Esc or a click outside closes.
struct SearchOverlay: View {
    @Environment(AppModel.self) private var app
    @State private var text = ""
    @State private var searched: (text: String, results: [TicketSearchRanking.Result])?
    @State private var selectedIndex = 0
    @FocusState private var focused: Bool

    /// The last finished search; kept while a newer one runs so the list doesn't flicker.
    private var results: [TicketSearchRanking.Result] { searched?.results ?? [] }

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture { close() }

            VStack(spacing: 0) {
                field
                if !trimmed.isEmpty {
                    Divider().overlay(Theme.border)
                    resultList
                }
            }
            .frame(width: 620)
            .background(Theme.bgElevated, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.5), radius: 30, y: 10)
            .padding(.top, 90)
        }
        .onAppear { focused = true }
        .task(id: text) { await search(text) }
        .accessibilityAddTraits(.isModal)
    }

    private var field: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.textSecondary)
            TextField("Search by number, title or description", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($focused)
                .onSubmit(openSelected)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    close()
                    return .handled
                }
                .onExitCommand(perform: close)
            Text("Esc").font(Theme.metaFont).foregroundStyle(Theme.textTertiary)
        }
        .padding(.horizontal, 16)
        .frame(height: 50)
    }

    @ViewBuilder
    private var resultList: some View {
        if results.isEmpty {
            Text(searched == nil ? "Searching…" : "No tickets match “\(trimmed)”")
                .font(Theme.rowFont)
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                            row(result, selected: index == selectedIndex)
                                .id(result.id)
                                .onTapGesture { open(result) }
                                .onHover { if $0 { selectedIndex = index } }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 380)
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: selectedIndex) { _, index in
                    guard results.indices.contains(index) else { return }
                    proxy.scrollTo(results[index].id)
                }
            }
        }
    }

    private func row(_ result: TicketSearchRanking.Result, selected: Bool) -> some View {
        let ticket = result.summary.ticket
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            StatusGlyph(status: ticket.status)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
            TicketNumber(ticket.identifier)
                .font(Theme.metaFont.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 70, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(ticket.title).font(Theme.rowFont).foregroundStyle(Theme.textPrimary).lineLimit(1)
                if let snippet = result.snippet {
                    Text(snippet).font(Theme.metaFont).foregroundStyle(Theme.textTertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(result.summary.projectName)
                .font(Theme.metaFont)
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(selected ? Theme.bgSelected : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    private func search(_ text: String) async {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searched = nil
            return
        }
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled, let ranked = await ranked(query) else { return }
        searched = (text, ranked)
        selectedIndex = 0
    }

    private func ranked(_ query: String) async -> [TicketSearchRanking.Result]? {
        let found = try? await app.store.tickets(matching: TicketQuery(text: query, includeClosed: true, limit: 50))
        guard !Task.isCancelled, let found else { return nil }
        return TicketSearchRanking.rank(found, for: query)
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard !results.isEmpty else { return .handled }
        selectedIndex = min(max(selectedIndex + delta, 0), results.count - 1)
        return .handled
    }

    private func openSelected() {
        if searched?.text == text {
            guard results.indices.contains(selectedIndex) else { return }
            open(results[selectedIndex])
            return
        }
        // ↩ before the debounced search finished: search now and open the best match.
        let text = text
        Task {
            guard !trimmed.isEmpty, let first = await ranked(trimmed)?.first, self.text == text else { return }
            open(first)
        }
    }

    private func open(_ result: TicketSearchRanking.Result) {
        close()
        app.open(ticket: result.id)
    }

    private func close() { app.showingSearch = false }
}
