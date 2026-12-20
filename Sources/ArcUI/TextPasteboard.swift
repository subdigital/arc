#if canImport(AppKit)
    import AppKit
#else
    import UIKit
#endif

/// Where copy actions put plain text. Tests pass a private pasteboard instead of the general one.
@MainActor
package struct TextPasteboard {
    package let setString: @MainActor (String) -> Void

    package init(setString: @escaping @MainActor (String) -> Void) {
        self.setString = setString
    }

    #if canImport(AppKit)
        package init(_ pasteboard: NSPasteboard) {
            setString = { text in
                pasteboard.clearContents()
                pasteboard.setString(text, forType: .string)
            }
        }

        package static var general: TextPasteboard { TextPasteboard(.general) }
    #else
        package init(_ pasteboard: UIPasteboard) {
            setString = { text in pasteboard.string = text }
        }

        package static var general: TextPasteboard { TextPasteboard(.general) }
    #endif
}
