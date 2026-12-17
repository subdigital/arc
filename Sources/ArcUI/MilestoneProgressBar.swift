import ArcCore
import SwiftUI

extension TicketStatus {
    /// Distinct fill for a segment of a milestone progress bar (Backlog and Todo share a glyph color, so they differ here).
    package var progressColor: Color {
        switch self {
        case .backlog: Theme.textTertiary.opacity(0.55)
        case .todo: Theme.textSecondary
        case .inProgress: Theme.yellow
        case .inReview: Theme.green
        case .done: Theme.accent
        case .canceled: .clear
        }
    }
}

extension MilestoneProgress {
    /// Statuses shown in a milestone's progress bar, left to right. Canceled tickets are left out.
    package static let barStatuses: [TicketStatus] = [.backlog, .todo, .inProgress, .inReview, .done]

    /// "3 backlog, 2 todo, …" for VoiceOver and tooltips.
    package var summary: String {
        let parts = Self.barStatuses.map { "\(count($0)) \($0.displayName.lowercased())" }
        return parts.joined(separator: ", ")
    }
}

/// A segmented bar: one segment per status, sized by the number of tickets in it.
package struct MilestoneProgressBar: View {
    package let progress: MilestoneProgress
    package var height: CGFloat = 8

    package init(progress: MilestoneProgress, height: CGFloat = 8) {
        self.progress = progress
        self.height = height
    }

    package var body: some View {
        GeometryReader { proxy in
            let total = max(progress.total, 1)
            HStack(spacing: 1) {
                ForEach(MilestoneProgress.barStatuses.filter { progress.count($0) > 0 }, id: \.self) { status in
                    Rectangle()
                        .fill(status.progressColor)
                        .frame(width: max(2, proxy.size.width * CGFloat(progress.count(status)) / CGFloat(total)))
                }
                Spacer(minLength: 0)
            }
            .frame(width: proxy.size.width, alignment: .leading)
            .background(Theme.bgSelected)
            .clipShape(Capsule())
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue(progress.summary)
    }
}

/// Small colored dots with counts under a milestone's bar.
package struct MilestoneLegend: View {
    package let progress: MilestoneProgress

    package init(progress: MilestoneProgress) { self.progress = progress }

    package var body: some View {
        HStack(spacing: 10) {
            ForEach(MilestoneProgress.barStatuses, id: \.self) { status in
                HStack(spacing: 4) {
                    Circle().fill(status.progressColor).frame(width: 7, height: 7)
                    Text("\(progress.count(status))").monospacedDigit()
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(progress.count(status)) \(status.displayName)")
            }
        }
        .font(Theme.metaFont)
        .foregroundStyle(Theme.textSecondary)
        .lineLimit(1)
    }
}
