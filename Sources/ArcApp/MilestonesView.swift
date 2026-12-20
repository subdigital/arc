import ArcCore
import ArcUI
import SwiftUI

/// The Milestones sidebar entry: every milestone, grouped by project, with a progress bar by status.
struct MilestonesOverview: View {
    @Environment(AppModel.self) private var app
    @State private var milestones: [MilestoneProgress] = []
    @State private var loaded = false

    private var groups: [(project: String, milestones: [MilestoneProgress])] {
        var order: [String] = []
        var byProject: [String: [MilestoneProgress]] = [:]
        for item in milestones {
            if byProject[item.projectName] == nil { order.append(item.projectName) }
            byProject[item.projectName, default: []].append(item)
        }
        return order.map { ($0, byProject[$0] ?? []) }
    }

    var body: some View {
        Group {
            if loaded && milestones.isEmpty {
                ContentUnavailableView(
                    "No milestones yet",
                    systemImage: "flag",
                    description: Text(
                        "Milestones group a project's tickets toward a goal. Add them with the arc CLI or an agent.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups, id: \.project) { group in
                            Section {
                                ForEach(group.milestones) { MilestoneRow(item: $0) }
                            } header: {
                                HStack {
                                    Text(group.project).font(Theme.headerFont).foregroundStyle(Theme.textPrimary)
                                    Text("\(group.milestones.count)").font(Theme.metaFont).foregroundStyle(
                                        Theme.textSecondary)
                                    Spacer()
                                }
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(Theme.bgSidebar)
                            }
                        }
                    }
                }
            }
        }
        .background(Theme.bgContent)
        .navigationTitle("Milestones")
        .task(id: app.feed.generation) {
            if let loadedMilestones = try? await app.store.milestonesWithProgress() {
                milestones = loadedMilestones
                loaded = true
            }
        }
    }
}

private struct MilestoneRow: View {
    @Environment(AppModel.self) private var app
    let item: MilestoneProgress
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "flag").foregroundStyle(Theme.textSecondary)
                Text(item.milestone.name).font(Theme.rowFont).foregroundStyle(Theme.textPrimary).lineLimit(1)
                Spacer(minLength: 12)
                if let date = item.milestone.targetDate {
                    Text(date.formatted(date: .abbreviated, time: .omitted))
                        .font(Theme.metaFont).foregroundStyle(Theme.textTertiary)
                }
                Text("\(item.done)/\(item.total)")
                    .font(Theme.metaFont.monospacedDigit()).foregroundStyle(Theme.textSecondary)
            }
            MilestoneProgressBar(progress: item)
            MilestoneLegend(progress: item)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(hovering ? Theme.bgHover : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { app.path.append(.milestone(item.milestone.id)) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .help(item.summary)
    }
}
