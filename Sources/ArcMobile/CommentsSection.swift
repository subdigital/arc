#if os(iOS)
    import ArcCore
    import ArcMarkdown
    import ArcUI
    import SwiftUI

    /// Comment threads with replies, the author or agent name, and editing your own comments (task 6.4).
    struct CommentsSection: View {
        @Environment(AppModel.self) private var app
        let ticketID: String
        let comments: [Comment]
        @Binding var editor: TextEditorRequest?

        var body: some View {
            Section {
                ForEach(CommentThreads.group(comments), id: \.root.id) { thread in
                    CommentBody(comment: thread.root, editor: $editor) { reply(to: thread.root) }
                    ForEach(thread.replies) { reply in
                        CommentBody(comment: reply, editor: $editor, onReply: nil)
                            .padding(.leading, 20)
                    }
                }
                Button("Add Comment", systemImage: "text.bubble") {
                    editor = TextEditorRequest(title: "Comment", text: "", saveTitle: "Post") { text in
                        await app.perform {
                            try await app.store.addComment(ticketId: ticketID, body: text, author: .user)
                        } != nil
                    }
                }
                .accessibilityIdentifier("detail.addComment")
            } header: {
                Text(comments.isEmpty ? "Comments" : "Comments (\(comments.count))")
            }
            .listRowBackground(Theme.bgElevated)
        }

        private func reply(to root: Comment) {
            editor = TextEditorRequest(title: "Reply", text: "", saveTitle: "Reply") { text in
                await app.perform {
                    try await app.store.addComment(ticketId: ticketID, body: text, author: .user, parentId: root.id)
                } != nil
            }
        }
    }

    enum CommentThreads {
        /// Top-level comments in order, each with every reply beneath it, however deep.
        static func group(_ comments: [Comment]) -> [(root: Comment, replies: [Comment])] {
            let ids = Set(comments.map(\.id))
            let byID = Dictionary(comments.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            func rootID(of comment: Comment) -> String {
                var current = comment
                var hops = 0
                while let parent = current.parentId, let next = byID[parent], hops < 50 {
                    current = next
                    hops += 1
                }
                return current.id
            }
            var replies: [String: [Comment]] = [:]
            for comment in comments where comment.parentId.map(ids.contains) == true {
                replies[rootID(of: comment), default: []].append(comment)
            }
            return comments.filter { $0.parentId.map(ids.contains) != true }.map { ($0, replies[$0.id] ?? []) }
        }
    }

    private struct CommentBody: View {
        @Environment(AppModel.self) private var app
        let comment: Comment
        @Binding var editor: TextEditorRequest?
        let onReply: (() -> Void)?

        var body: some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: comment.author == .agent ? "sparkles" : "person.crop.circle")
                        .foregroundStyle(comment.author == .agent ? Theme.accent : Theme.textSecondary)
                    Text(authorName).fontWeight(.medium).foregroundStyle(Theme.textPrimary)
                    Text(comment.createdAt.formatted(.relative(presentation: .named)))
                    if comment.updatedAt != nil { Text("(edited)") }
                    Spacer()
                    Menu {
                        if let onReply { Button("Reply", systemImage: "arrowshape.turn.up.left", action: onReply) }
                        if comment.author == .user {
                            Button("Edit", systemImage: "pencil") { edit() }
                        }
                        Button("Copy", systemImage: "doc.on.doc") {
                            app.copyToPasteboard(comment.body)
                            app.showToast("Copied comment")
                        }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 32, height: 28)
                    }
                    .accessibilityLabel("Comment Actions")
                }
                .font(Theme.metaFont)
                .foregroundStyle(Theme.textTertiary)
                MarkdownView(
                    comment.body,
                    tickets: app.markdownTickets,
                    style: Theme.markdownStyle,
                    resolveImage: app.markdownAttachmentResolver
                )
                if let onReply {
                    Button("Reply", action: onReply)
                        .font(Theme.metaFont)
                        .buttonStyle(.borderless)
                }
            }
            .padding(.vertical, 4)
        }

        private var authorName: String {
            if let name = comment.authorName, !name.isEmpty { return name }
            return comment.author == .agent ? "Agent" : "You"
        }

        private func edit() {
            let id = comment.id
            editor = TextEditorRequest(title: "Edit Comment", text: comment.body) { text in
                await app.perform { try await app.store.updateComment(id: id, body: text) } != nil
            }
        }
    }

    /// What the Markdown editor sheet is editing and how to save it.
    struct TextEditorRequest: Identifiable {
        let id = UUID()
        var title: String
        var text: String
        var saveTitle = "Save"
        /// Returns whether saving succeeded; the sheet stays open when it did not.
        var save: @MainActor (String) async -> Bool
    }

    /// A full-screen Markdown editor for descriptions and comments.
    struct TextEditorSheet: View {
        @Environment(\.dismiss) private var dismiss
        let request: TextEditorRequest
        @State private var text = ""
        @State private var isSaving = false
        @FocusState private var focused: Bool

        var body: some View {
            NavigationStack {
                TextEditor(text: $text)
                    .font(.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 12)
                    .background(Theme.bgContent)
                    .focused($focused)
                    .accessibilityIdentifier("editor.text")
                    .navigationTitle(request.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(request.saveTitle) { save() }
                                .disabled(
                                    isSaving
                                        || (request.saveTitle != "Save"
                                            && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                )
                                .accessibilityIdentifier("editor.save")
                        }
                    }
            }
            .interactiveDismissDisabled(text != request.text)
            .onAppear {
                text = request.text
                focused = true
            }
        }

        private func save() {
            isSaving = true
            Task {
                if await request.save(text) { dismiss() }
                isSaving = false
            }
        }
    }
#endif
