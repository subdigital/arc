import AppKit
import Testing

@testable import ArcApp
@testable import ArcUI

@MainActor
@Suite struct MarkdownTextEditorTests {
    @Test func readsPNGDataFromPasteboard() throws {
        let data = try pngData()
        let pasteboard = NSPasteboard.withUniqueName()
        let item = NSPasteboardItem()
        item.setData(data, forType: .png)
        pasteboard.writeObjects([item])

        #expect(PastedImages.read(from: pasteboard) == [PastedImage(data: data, filename: "pasted-image.png")])
    }

    @Test func readsImageFileURLsFromPasteboard() throws {
        let data = try pngData()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("arc-pasted-\(UUID().uuidString).png")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let pasteboard = NSPasteboard.withUniqueName()
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        pasteboard.writeObjects([item])

        #expect(PastedImages.read(from: pasteboard) == [PastedImage(data: data, filename: url.lastPathComponent)])
    }

    @Test func textViewInterceptsImagePasteAndInsertsReturnedMarkdown() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        let item = NSPasteboardItem()
        item.setData(try pngData(), forType: .png)
        pasteboard.writeObjects([item])

        let textView = PlaceholderTextView()
        textView.pasteboard = pasteboard
        textView.string = "Before "
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        textView.pasteImages = { images in
            #expect(images.count == 1)
            return ["![image](file:///image.png)"]
        }

        #expect(textView.pasteImagesFromPasteboard())
        for _ in 0..<10 where textView.string == "Before " {
            await Task.yield()
        }
        #expect(textView.string == "Before ![image](file:///image.png)")
    }

    private func pngData() throws -> Data {
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        let tiff = try #require(image.tiffRepresentation)
        let bitmap = try #require(NSBitmapImageRep(data: tiff))
        return try #require(bitmap.representation(using: .png, properties: [:]))
    }
}
