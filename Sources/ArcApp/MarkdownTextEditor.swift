import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct PastedImage: Codable, Equatable, Sendable {
    let data: Data
    let filename: String
}

@MainActor
enum PastedImages {
    static func read(from pasteboard: NSPasteboard = .general) -> [PastedImage] {
        let itemImages = (pasteboard.pasteboardItems ?? []).compactMap(image(from:))
        if !itemImages.isEmpty { return itemImages }
        guard let image = NSImage(pasteboard: pasteboard), let data = pngData(from: image) else { return [] }
        return [PastedImage(data: data, filename: "pasted-image.png")]
    }

    private static func image(from item: NSPasteboardItem) -> PastedImage? {
        if let value = item.string(forType: .fileURL),
           let url = URL(string: value),
           url.isFileURL,
           UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
           let data = try? Data(contentsOf: url)
        {
            return PastedImage(data: data, filename: url.lastPathComponent)
        }
        if let data = item.data(forType: .png) {
            return PastedImage(data: data, filename: "pasted-image.png")
        }
        if let data = item.data(forType: .tiff),
           let image = NSImage(data: data),
           let png = pngData(from: image)
        {
            return PastedImage(data: png, filename: "pasted-image.png")
        }
        return nil
    }

    private static func pngData(from image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff)
        else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}

/// A multiline plain-text editor whose placeholder uses the text view's exact text origin.
struct MarkdownTextEditor: NSViewRepresentable {
    @Binding private var text: String
    private let placeholder: String
    private let font: NSFont
    private let isFocused: Binding<Bool>?
    private let onPasteImages: (([PastedImage]) async -> [String])?

    init(
        text: Binding<String>,
        placeholder: String = "",
        font: NSFont = .systemFont(ofSize: 14),
        isFocused: Binding<Bool>? = nil,
        onPasteImages: (([PastedImage]) async -> [String])? = nil
    ) {
        _text = text
        self.placeholder = placeholder
        self.font = font
        self.isFocused = isFocused
        self.onPasteImages = onPasteImages
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, isFocused: isFocused)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = PlaceholderTextView()
        textView.delegate = context.coordinator
        textView.string = text
        textView.font = font
        textView.textColor = NSColor(Theme.textPrimary)
        textView.insertionPointColor = NSColor(Theme.accent)
        textView.placeholder = placeholder
        textView.placeholderColor = NSColor(Theme.textTertiary)
        textView.drawsBackground = false
        textView.isRichText = false
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        textView.pasteImages = onPasteImages
        textView.setAccessibilityLabel("Description (Markdown)")

        let scrollView = NSScrollView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.documentView = textView
        context.coordinator.startMonitoringClicksOutside(scrollView: scrollView, textView: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isFocused = isFocused
        guard let textView = scrollView.documentView as? PlaceholderTextView else { return }
        textView.pasteImages = onPasteImages
        if textView.string != text {
            textView.string = text
        }
        if isFocused?.wrappedValue == true, textView.window?.firstResponder !== textView {
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopMonitoringClicksOutside()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var isFocused: Binding<Bool>?
        private weak var scrollView: NSScrollView?
        private weak var textView: NSTextView?
        private var clickMonitor: Any?

        init(text: Binding<String>, isFocused: Binding<Bool>?) {
            self.text = text
            self.isFocused = isFocused
        }

        func startMonitoringClicksOutside(scrollView: NSScrollView, textView: NSTextView) {
            self.scrollView = scrollView
            self.textView = textView
            clickMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] event in
                nonisolated(unsafe) let event = event
                MainActor.assumeIsolated {
                    self?.handleClick(event)
                }
                return event
            }
        }

        func stopMonitoringClicksOutside() {
            if let clickMonitor {
                NSEvent.removeMonitor(clickMonitor)
                self.clickMonitor = nil
            }
        }

        private func handleClick(_ event: NSEvent) {
            guard isFocused?.wrappedValue == true,
                  let scrollView,
                  let textView,
                  let window = scrollView.window,
                  event.window === window,
                  window.firstResponder === textView,
                  let contentView = window.contentView
            else { return }

            let location = contentView.convert(event.locationInWindow, from: nil)
            if let hitView = contentView.hitTest(location),
               hitView === scrollView || hitView.isDescendant(of: scrollView)
            {
                return
            }

            window.makeFirstResponder(nil)
        }

        func textDidBeginEditing(_ notification: Notification) {
            isFocused?.wrappedValue = true
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }

        func textDidEndEditing(_ notification: Notification) {
            isFocused?.wrappedValue = false
        }
    }
}

final class PlaceholderTextView: NSTextView {
    var pasteImages: (([PastedImage]) async -> [String])?
    var pasteboard: NSPasteboard = .general
    var placeholder = "" {
        didSet { needsDisplay = true }
    }

    var placeholderColor = NSColor.placeholderTextColor {
        didSet { needsDisplay = true }
    }

    override var string: String {
        didSet { needsDisplay = true }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command,
           event.charactersIgnoringModifiers?.lowercased() == "v",
           pasteImagesFromPasteboard()
        {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func paste(_ sender: Any?) {
        if !pasteImagesFromPasteboard() {
            super.paste(sender)
        }
    }

    @discardableResult
    func pasteImagesFromPasteboard() -> Bool {
        guard let pasteImages else { return false }
        let images = PastedImages.read(from: pasteboard)
        guard !images.isEmpty else { return false }
        let insertionRange = selectedRange()
        Task { [weak self] in
            let snippets = await pasteImages(images)
            guard let self, !snippets.isEmpty else { return }
            let markdown = snippets.joined(separator: "\n\n")
            let location = min(insertionRange.location, string.utf16.count)
            let validRange = NSRange(
                location: location,
                length: min(insertionRange.length, string.utf16.count - location)
            )
            insertText(markdown, replacementRange: validRange)
        }
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        placeholder.draw(
            at: textContainerOrigin,
            withAttributes: [
                .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: placeholderColor,
            ]
        )
    }
}
