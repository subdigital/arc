import AppKit
import ArcCore
import ArcMarkdown

extension AppModel {
    func openAttachment(_ id: String) async {
        await perform {
            let file = try await Self.attachmentFile(id, in: store, sync: trackerSync)
            guard NSWorkspace.shared.open(file) else {
                throw ArcError.invalidArgument("No app could open \(file.lastPathComponent).")
            }
        }
    }

    func openLocalMarkdownLink(_ url: URL) async {
        await perform {
            guard try await !store.isTrackerSyncEnrolled() else {
                throw ArcError.notFound("This local file link is unavailable. Open a synced copy from Attachments if one exists.")
            }
            NSWorkspace.shared.open(url.isFileURL ? url : URL(filePath: url.path))
        }
    }

    var markdownAttachmentResolver: @Sendable (String) async -> ImageLoadResult? {
        { [store, trackerSync] source in await Self.resolveMarkdownImage(source, in: store, sync: trackerSync) }
    }

    @concurrent private static func resolveMarkdownImage(
        _ source: String, in store: ArcStore, sync: TrackerSyncSession?
    ) async -> ImageLoadResult? {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: source)
        if let url, let id = Attachment.referenceID(from: url) {
            do {
                let file = try await attachmentFile(id, in: store, sync: sync)
                try Task.checkCancellation()
                return .loaded(try Data(contentsOf: file))
            } catch {
                return .unavailable
            }
        }
        if source.hasPrefix("/") || url?.isFileURL == true {
            // A synced Markdown string is not permission to read an arbitrary file on the receiving Mac.
            return (try? await store.isTrackerSyncEnrolled()) == false ? nil : .unavailable
        }
        return nil
    }

    @concurrent private static func attachmentFile(
        _ id: String, in store: ArcStore, sync: TrackerSyncSession?
    ) async throws -> URL {
        let access = await sync?.attachmentAccess
        return try await TrackerSyncAttachments(store: store).file(id: id, transport: access?.transport, lease: access?.lease)
    }
}
