#if os(iOS)
    import ArcCore
    import ArcUI
    import SwiftUI

    /// A status as a menu item: its name and its symbol in the status's color.
    /// Menus redraw SwiftUI symbols in the tint color, so the icon is a UIImage
    /// already drawn in the status's color.
    struct StatusMenuLabel: View {
        let status: TicketStatus

        var body: some View {
            Label {
                Text(status.displayName)
            } icon: {
                if let symbol = UIImage(systemName: status.menuSymbol) {
                    Image(uiImage: symbol.withTintColor(UIColor(status.color), renderingMode: .alwaysOriginal))
                }
            }
        }
    }

    /// The ticket's status as a chip by the title, opening a menu to change it.
    struct StatusChip: View {
        let status: TicketStatus
        let change: (TicketStatus) -> Void

        @ScaledMetric(relativeTo: .subheadline) private var glyphSize: CGFloat = 14

        var body: some View {
            Menu {
                Picker("Status", selection: Binding(get: { status }, set: change)) {
                    ForEach(TicketStatus.allCases, id: \.self) { status in
                        StatusMenuLabel(status: status).tag(status)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    StatusGlyph(status: status, size: glyphSize)
                    Text(status.displayName)
                        .foregroundStyle(Theme.textPrimary)
                }
                .font(Theme.metaFont.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(status.color.opacity(0.16), in: Capsule())
                .overlay(Capsule().strokeBorder(status.color.opacity(0.45)))
            }
            .accessibilityLabel("Status: \(status.displayName)")
            .accessibilityHint("Changes the status")
        }
    }

    #Preview {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(TicketStatus.allCases, id: \.self) { status in
                StatusChip(status: status) { _ in }
            }
        }
        .padding()
        .background(Theme.bgContent)
        .preferredColorScheme(.dark)
    }
#endif
