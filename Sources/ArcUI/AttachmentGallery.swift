import ArcCore
import SwiftUI

#if canImport(AppKit)
    import AppKit
    private typealias GalleryImage = NSImage
    extension Image {
        fileprivate init(galleryImage: GalleryImage) { self.init(nsImage: galleryImage) }
    }
#else
    import UIKit
    private typealias GalleryImage = UIImage
    extension Image {
        fileprivate init(galleryImage: GalleryImage) { self.init(uiImage: galleryImage) }
    }
#endif

/// Where the gallery opens: the image attachments to page through and the one shown first.
public struct AttachmentGalleryRequest: Identifiable, Hashable {
    public let images: [Attachment]
    public let index: Int
    public var id: String { images.indices.contains(index) ? images[index].id : "gallery" }

    /// `nil` when `attachmentID` isn't among the image attachments.
    public init?(attachments: [Attachment], opening attachmentID: String) {
        let images = attachments.filter { $0.kind == .file && $0.isImage }
        guard let index = images.firstIndex(where: { $0.id == attachmentID }) else { return nil }
        self.images = images
        self.index = index
    }
}

/// Where an arrow key or swipe moves the gallery. Clamped, so the ends don't wrap.
package func galleryIndex(after index: Int, step: Int, count: Int) -> Int {
    guard count > 0 else { return 0 }
    return min(max(index + step, 0), count - 1)
}

/// The text under an image: its title, or nothing when the title is just the file name.
package func galleryCaption(for attachment: Attachment) -> String? {
    let title = attachment.title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty || title == attachment.filename ? nil : title
}

/// A full-size viewer for a ticket's image attachments. Left and right arrows (or a swipe) move between
/// images, and Escape (or the close button) dismisses it. Each image's title is shown as its caption.
public struct AttachmentGallery: View {
    @Environment(\.dismiss) private var dismiss
    private let images: [Attachment]
    @State private var index: Int
    @FocusState private var focused: Bool

    public init(request: AttachmentGalleryRequest) {
        images = request.images
        _index = State(initialValue: request.index)
    }

    public var body: some View {
        ZStack {
            Theme.bgSidebar.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                #if os(iOS)
                    TabView(selection: $index) {
                        ForEach(images.indices, id: \.self) { GalleryPage(attachment: images[$0]).tag($0) }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                #else
                    GalleryPage(attachment: images[index]).id(images[index].id)
                #endif
                caption
            }
            #if os(macOS)
                HStack {
                    arrow("chevron.left", step: -1)
                    Spacer()
                    arrow("chevron.right", step: 1)
                }
                .padding(.horizontal, 12)
            #endif
        }
        #if os(macOS)
            .frame(minWidth: 640, idealWidth: 900, minHeight: 480, idealHeight: 650)
        #endif
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(.leftArrow) { move(-1) }
        .onKeyPress(.rightArrow) { move(1) }
        .onKeyPress(.escape) {
            dismiss()
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("attachmentGallery")
    }

    private var header: some View {
        HStack {
            if images.count > 1 {
                Text("\(index + 1) of \(images.count)").font(Theme.metaFont).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close gallery")
            .accessibilityIdentifier("attachmentGallery.close")
        }
        .padding(12)
    }

    @ViewBuilder private var caption: some View {
        if let text = galleryCaption(for: images[index]) {
            Text(text)
                .font(Theme.rowFont)
                .foregroundStyle(Theme.textPrimary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(12)
                .accessibilityIdentifier("attachmentGallery.caption")
        }
    }

    #if os(macOS)
        @ViewBuilder private func arrow(_ symbol: String, step: Int) -> some View {
            let target = galleryIndex(after: index, step: step, count: images.count)
            if target != index {
                Button {
                    index = target
                } label: {
                    Image(systemName: symbol).font(.title).foregroundStyle(Theme.textSecondary).padding(8)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(step < 0 ? "Previous image" : "Next image")
            } else {
                Color.clear.frame(width: 1, height: 1)
            }
        }
    #endif

    private func move(_ step: Int) -> KeyPress.Result {
        let target = galleryIndex(after: index, step: step, count: images.count)
        guard target != index else { return .handled }
        withAnimation { index = target }
        return .handled
    }
}

/// One image, fetched on demand (synced attachments may not be downloaded yet).
private struct GalleryPage: View {
    @Environment(AppModel.self) private var app
    let attachment: Attachment
    @State private var image: GalleryImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Image(galleryImage: image).resizable().scaledToFit()
            } else if failed {
                VStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text("Image unavailable")
                }
                .foregroundStyle(Theme.textSecondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 8)
        .task(id: attachment.id) {
            do {
                let file = try await AppModel.attachmentFile(attachment.id, in: app.store, sync: app.trackerSync)
                let data = try await Task.detached { try Data(contentsOf: file) }.value
                if let loaded = GalleryImage(data: data) { image = loaded } else { failed = true }
            } catch {
                failed = true
            }
        }
        .accessibilityLabel("Image \(attachment.title)")
    }
}
