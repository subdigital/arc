import Foundation

/// Image bytes taken from the pasteboard, a picker or the camera, with the file name to store them under.
package struct PastedImage: Codable, Equatable, Sendable {
    package let data: Data
    package let filename: String

    package init(data: Data, filename: String) {
        self.data = data
        self.filename = filename
    }
}

/// An image waiting in a draft until its ticket exists; the description refers to it by `source`.
package struct PendingPastedImage: Codable, Equatable {
    package let id: UUID
    package let image: PastedImage

    package init(id: UUID = UUID(), image: PastedImage) {
        self.id = id
        self.image = image
    }

    package var source: String { "arc-pasted-image://\(id.uuidString)" }
    package var altText: String {
        image.filename
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }
    package var markdown: String { "![\(altText)](\(source))" }
}
