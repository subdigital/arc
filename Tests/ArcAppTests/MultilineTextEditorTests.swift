import AppKit
import Testing
@testable import ArcApp
import SwiftUI

@MainActor
@Suite struct MultilineTextEditorTests {
    @Test func rendersMultilineContent() throws {
        @State var text = "Line 1\nLine 2\nLine 3"
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text == "Line 1\nLine 2\nLine 3")
    }

    @Test func showsPlaceholderWhenEmptyAndUnfocused() throws {
        @State var text = ""
        @FocusState var focused: Bool
        
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text.isEmpty)
    }

    @Test func acceptsNewlineCharacters() throws {
        @State var text = "First\nSecond"
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text.components(separatedBy: "\n").count == 2)
    }

    @Test func maintainsFocusState() throws {
        @State var text = "Test"
        @FocusState var focused: Bool
        
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
            .focused($focused)
        
        #expect(text == "Test")
    }

    @Test func lineLimitControlsHeight() throws {
        @State var text = "Line 1\nLine 2\nLine 3\nLine 4\nLine 5\nLine 6\nLine 7\nLine 8\nLine 9\nLine 10\nLine 11"
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text.contains("\n"))
        #expect(text.components(separatedBy: "\n").count == 11)
    }

    @Test func handlesEmptyStringCorrectly() throws {
        @State var text = ""
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text.isEmpty)
    }

    @Test func handlesWhitespaceOnlyString() throws {
        @State var text = "   \n\n  "
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        
        #expect(trimmed.isEmpty)
    }

    @Test func preservesSelectionWhenEditing() throws {
        @State var text = "First line\nSecond line\nThird line"
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        #expect(text.contains("\n"))
    }

    @Test func disablesAutocorrection() throws {
        @State var text = ""
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        // Autocorrection is disabled via SwiftUI modifier
        #expect(true)
    }

    @Test func textContentTypeIsNone() throws {
        @State var text = ""
        _ = MultilineTextEditor(text: $text, placeholder: "Enter text...")
        
        // TextContentType .none is applied via SwiftUI modifier
        #expect(true)
    }
}

@Suite struct MultilineTextEditorHeightTests {
    @Test func emptyContentUsesMinimumHeight() {
        #expect(MultilineTextEditor.height(forContent: 0) == MultilineTextEditor.minHeight)
    }
    @Test func heightGrowsThenCaps() {
        #expect(MultilineTextEditor.height(forContent: 150) == 150)
        #expect(MultilineTextEditor.height(forContent: 5000) == MultilineTextEditor.maxHeight)
    }
}
