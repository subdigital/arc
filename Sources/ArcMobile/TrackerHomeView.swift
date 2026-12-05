#if os(iOS)
import ArcCore
import ArcSync
import ArcUI
import SwiftUI

/// All Tasks, grouped by status. A first slice of tasks group 5 so a joined tracker is visible.
struct TrackerHomeView: View {
    let app: AppModel
    @State private var list: TicketListModel

    init(app: AppModel) {
        self.app = app
        _list = State(initialValue: TicketListModel(scope: .allTasks, store: app.store, settingsStore: app.settingsStore))
    }

    var body: some View {
        content
            .background(Theme.bgContent)
            .navigationTitle("All Tasks")
            .toolbar {
                if let session = app.trackerSync {
                    ToolbarItem(placement: .topBarTrailing) { SyncStatusBadge(session: session) }
                }
            }
            .task(id: app.feed.generation) { await list.reload() }
            .refreshable { await list.reload() }
    }

    @ViewBuilder private var content: some View {
        if list.hasLoaded, list.tickets.isEmpty {
            ContentUnavailableView {
                Label("No Tickets Yet", systemImage: "tray")
            } description: {
                Text(app.trackerSync?.progress?.label ?? "Tickets from your tracker appear here.")
            }
        } else {
            List {
                ForEach(list.listGroups) { group in
                    let collapsed = list.isCollapsed(group.status)
                    Section {
                        if !collapsed {
                            ForEach(group.rows) { row in TicketRow(row: row) }
                        }
                    } header: {
                        // Same collapsed groups as the Mac (Done and Canceled start collapsed).
                        Button {
                            withAnimation { list.toggleCollapsed(group.status) }
                        } label: {
                            HStack(spacing: 6) {
                                StatusGlyph(status: group.status)
                                Text(group.status.displayName)
                                Text("\(group.count)").foregroundStyle(Theme.textTertiary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                                    .foregroundStyle(Theme.textTertiary)
                            }
                            .font(Theme.headerFont)
                            .foregroundStyle(Theme.textSecondary)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(Text(collapsed ? "Collapsed" : "Expanded"))
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }
}

private struct TicketRow: View {
    let row: TicketRowItem

    var body: some View {
        let ticket = row.summary.ticket
        HStack(spacing: 10) {
            PriorityGlyph(priority: ticket.priority)
            Text(ticket.identifier)
                .font(Theme.metaFont.monospacedDigit())
                .foregroundStyle(Theme.textTertiary)
            StatusGlyph(status: ticket.status)
            Text(ticket.title)
                .font(Theme.rowFont)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
        }
        .padding(.leading, CGFloat(row.depth) * 16)
        .frame(minHeight: Theme.rowHeight)
        .listRowBackground(Theme.bgContent)
        .accessibilityElement(children: .combine)
    }
}

/// Toolbar indicator for the sync session (task 4.4 adds the full Sync screen).
struct SyncStatusBadge: View {
    let session: TrackerSyncSession

    var body: some View {
        Group {
            if session.progress != nil {
                ProgressView()
            } else {
                Image(systemName: symbol).foregroundStyle(color)
            }
        }
        .accessibilityLabel(Text("Sync: \(session.status.rawValue)"))
        .accessibilityHint(Text(session.detail))
        .accessibilityIdentifier("syncStatus")
    }

    private var symbol: String {
        switch session.status {
        case .active: "checkmark.icloud"
        case .paused: "icloud.slash"
        case .attention: "exclamationmark.icloud"
        case .off: "icloud"
        }
    }

    private var color: Color {
        switch session.status {
        case .active: Theme.textSecondary
        case .paused: Theme.textTertiary
        case .attention: Theme.urgent
        case .off: Theme.textTertiary
        }
    }
}
#endif
