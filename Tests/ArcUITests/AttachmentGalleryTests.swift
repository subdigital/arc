import ArcCore
import Foundation
import Testing

@testable import ArcUI

@Suite struct AttachmentGalleryTests {
    private func attachment(_ id: String, kind: AttachmentKind = .file, mime: String? = "image/png", title: String = "")
        -> ArcCore.Attachment
    {
        var json: [String: Any] = [
            "id": id, "ticketId": "t", "kind": kind.rawValue, "title": title, "createdAt": 0,
        ]
        json["mimeType"] = mime
        // Attachment's memberwise initializer isn't public; Codable is.
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(ArcCore.Attachment.self, from: data)
    }

    @Test func navigationStopsAtTheEnds() {
        #expect(galleryIndex(after: 0, step: -1, count: 3) == 0)
        #expect(galleryIndex(after: 0, step: 1, count: 3) == 1)
        #expect(galleryIndex(after: 2, step: 1, count: 3) == 2)
        #expect(galleryIndex(after: 0, step: 1, count: 0) == 0)
    }

    @Test func requestPagesThroughImagesOnly() {
        let all = [
            attachment("a"), attachment("doc", mime: "application/pdf"),
            attachment("link", kind: .link, mime: nil), attachment("b"),
        ]
        let request = AttachmentGalleryRequest(attachments: all, opening: "b")
        #expect(request?.images.map(\.id) == ["a", "b"])
        #expect(request?.index == 1)
        #expect(AttachmentGalleryRequest(attachments: all, opening: "doc") == nil)
    }

    @Test func captionIsTheTitleWhenPresent() {
        #expect(galleryCaption(for: attachment("a", title: " Login screen ")) == "Login screen")
        #expect(galleryCaption(for: attachment("a", title: "  ")) == nil)
        var named = attachment("a", title: "shot.png")
        named.filename = "shot.png"
        #expect(galleryCaption(for: named) == nil)
    }
}
