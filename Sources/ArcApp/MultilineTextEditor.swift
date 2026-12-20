import AppKit
import ArcUI
import SwiftUI

/// A multiline composer with enough height to remain readable inside a ScrollView.
/// Return inserts a newline; Command-Return submits via the button's shortcut.
struct MultilineTextEditor: View {
    @Binding private var text: String
    private let placeholder: String
    private let font: NSFont
    @FocusState private var isFocused: Bool
    @State private var contentHeight: CGFloat = 0

    static let minHeight: CGFloat = 96
    static let maxHeight: CGFloat = 240

    /// Editor height for measured text: grows with content, scrolls past the maximum.
    static func height(forContent content: CGFloat) -> CGFloat {
        min(max(content, minHeight), maxHeight)
    }

    init(
        text: Binding<String>,
        placeholder: String = "",
        font: NSFont = .systemFont(ofSize: 13)
    ) {
        _text = text
        self.placeholder = placeholder
        self.font = font
    }

    var body: some View {
        TextEditor(text: $text)
            .font(.init(font))
            .foregroundStyle(Theme.textPrimary)
            .textContentType(.none)
            .autocorrectionDisabled()
            .multilineTextAlignment(.leading)
            .focused($isFocused)
            .scrollContentBackground(.hidden)
            // TextEditor has no intrinsic content height, and lineLimit does not size it.
            .frame(height: Self.height(forContent: contentHeight))
            .background(alignment: .topLeading) {
                // Hidden copy of the text measures how tall the content wants to be.
                Text(text.isEmpty ? " " : text + "\n")
                    .font(.init(font))
                    .padding(.vertical, 8)
                    .fixedSize(horizontal: false, vertical: true)
                    .hidden()
                    .background(
                        GeometryReader { proxy in
                            Color.clear.onChange(of: proxy.size.height, initial: true) { _, h in contentHeight = h }
                        }
                    )
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .topLeading) {
                if text.isEmpty && !isFocused {
                    Text(placeholder)
                        .font(.init(font))
                        .foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}
