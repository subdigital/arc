import SwiftUI

#if canImport(AppKit)
    import AppKit

    /// The platform's native image type.
    typealias PlatformImage = NSImage

    extension Image {
        init(platformImage: PlatformImage) { self.init(nsImage: platformImage) }
    }

    /// Puts plain text on the general pasteboard.
    func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    extension View {
        /// A button drawn as an inline text link.
        func linkButtonStyle() -> some View { buttonStyle(.link) }
    }
#else
    import UIKit

    /// The platform's native image type.
    typealias PlatformImage = UIImage

    extension Image {
        init(platformImage: PlatformImage) { self.init(uiImage: platformImage) }
    }

    /// Puts plain text on the general pasteboard.
    func copyToPasteboard(_ string: String) {
        UIPasteboard.general.string = string
    }

    extension View {
        /// A button drawn as an inline text link.
        func linkButtonStyle() -> some View { buttonStyle(.borderless) }
    }
#endif
