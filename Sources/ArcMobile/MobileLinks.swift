#if os(iOS)
    import ArcCore
    import ArcMarkdown
    import ArcUI
    import SwiftUI

    /// Where a tapped link goes: tickets open in the app, attachments in Quick Look, the rest in the system.
    @MainActor
    enum MobileLinks {
        static func route(_ url: URL, app: AppModel, attachment: ((String) -> Void)?) -> OpenURLAction.Result {
            if url.scheme?.lowercased() == "arc", url.host?.lowercased() == "attachment" {
                guard let id = Attachment.referenceID(from: url), let attachment else { return .discarded }
                attachment(id)
                return .handled
            }
            if url.isFileURL || (url.scheme == nil && url.path.hasPrefix("/")) {
                // Synced Markdown must not open arbitrary paths on this device.
                return .discarded
            }
            guard MarkdownLinker.isTicketURL(url) else { return .systemAction }
            guard let destination = MarkdownLinker.ticketDestination(from: url) else { return .discarded }
            Task { await app.open(ticketLink: destination) }
            return .handled
        }
    }

    extension AppModel {
        /// The local copy of an attachment, downloading it from iCloud first when needed (task 7.4).
        func localFile(forAttachment id: String) async -> URL? {
            await perform { try await AppModel.attachmentFile(id, in: store, sync: trackerSync) }
        }
    }
#endif
