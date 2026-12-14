import SwiftUI

/// A ticket identifier (e.g. "ARC-273") that never wraps or truncates.
package struct TicketNumber: View {
    private let identifier: String

    package init(_ identifier: String) {
        self.identifier = identifier
    }

    package var body: some View {
        Text(identifier)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}
