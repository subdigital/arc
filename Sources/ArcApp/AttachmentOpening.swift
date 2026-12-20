import AppKit
import ArcCore
import ArcUI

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
                throw ArcError.notFound(
                    "This local file link is unavailable. Open a synced copy from Attachments if one exists.")
            }
            NSWorkspace.shared.open(url.isFileURL ? url : URL(filePath: url.path))
        }
    }
}
