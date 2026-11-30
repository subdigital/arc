import AppKit
import SwiftUI
import ArcUI

/// A multiline text editor that uses NSTextView for proper Return key handling.
/// Plain Return inserts a newline at the caret (the native behavior of NSTextView).
/// Command-Return triggers submission via button's keyboard shortcut.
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
        GeometryReader { geometry in
            TextEditor(text: $text)
                .font(.init(font))
                .foregroundStyle(Theme.textPrimary)
                .textContentType(.none)
                .autocorrectionDisabled()
                .multilineTextAlignment(.leading)
                .lineLimit(3...10)
                .background(
                    ZStack(alignment: .leading) {
                        if text.isEmpty && !isFocused {
                            Text(placeholder)
                                .font(.init(font))
                                .foregroundStyle(Theme.textTertiary)
                                .allowsHitTesting(false)
                        }
                    }
                )
        }
    }
}
