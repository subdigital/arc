import AppKit
import SwiftUI
import ArcUI

/// A multiline composer with enough height to remain readable inside a ScrollView.
/// Return inserts a newline; Command-Return submits via the button's shortcut.
struct MultilineTextEditor: View {
    @Binding private var text: String
    private let placeholder: String
    private let font: NSFont
    @FocusState private var isFocused: Bool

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
            .frame(minHeight: 96)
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
