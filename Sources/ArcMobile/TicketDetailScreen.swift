#if os(iOS)
    import ArcCore
    import ArcMarkdown
    import ArcUI
    import PhotosUI
    import QuickLook
    import SwiftUI
    import UniformTypeIdentifiers

    /// One ticket: properties, description, sub-tickets, relations, attachments and comments (tasks 6.1–6.5, 7.3).
    struct TicketDetailScreen: View {
        @Environment(AppModel.self) private var app
        let ticketID: String
        @State private var detail: TicketDetail?
        @State private var missing = false
        @State private var milestones: [Milestone] = []
        @State private var editor: TextEditorRequest?
        @State private var relationPicking: RelationKind?
        @State private var choosingLabels = false
        @State private var addingLink = false
        @State private var linkURL = ""
        @State private var importingFile = false
        @State private var photoItems: [PhotosPickerItem] = []
        @State private var previewURL: URL?
        @State private var gallery: AttachmentGalleryRequest?
        @State private var titleDraft = ""
        @FocusState private var titleFocused: Bool

        var body: some View {
            Group {
                if let detail {
                    content(detail)
                } else if missing {
                    ContentUnavailableView(
                        "Ticket Not Found", systemImage: "questionmark.square.dashed",
                        description: Text("It may have been deleted on another device."))
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Theme.bgContent)
            .navigationTitle(detail?.ticket.identifier ?? "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let detail {
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            TicketActions(ticket: detail.ticket)
                        } label: {
                            Image(systemName: "ellipsis")
                        }
                        .accessibilityLabel("Ticket Actions")
                    }
                }
            }
            .task(id: app.feed.generation) { await load() }
            .environment(
                \.openURL,
                OpenURLAction { url in
                    MobileLinks.route(url, app: app) { id in Task { await preview(attachment: id) } }
                }
            )
            .quickLookPreview($previewURL)
            .fullScreenCover(item: $gallery) { AttachmentGallery(request: $0) }
            .sheet(item: $editor) { request in TextEditorSheet(request: request) }
            .sheet(item: $relationPicking) { kind in
                TicketPickerSheet(title: kind.title, excluding: [ticketID]) { other in
                    guard let other else { return }
                    Task { await addRelation(kind, other: other.id) }
                }
                .environment(app)
            }
            .sheet(isPresented: $choosingLabels) {
                if let detail { LabelPickerSheet(ticketID: ticketID, current: detail.labels).environment(app) }
            }
            .alert("Add Link", isPresented: $addingLink) {
                TextField("https://", text: $linkURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                Button("Add") { addLink() }
                Button("Cancel", role: .cancel) { linkURL = "" }
            }
            .fileImporter(isPresented: $importingFile, allowedContentTypes: [.item], allowsMultipleSelection: true) {
                result in
                if case .success(let urls) = result { Task { await attachFiles(urls) } }
            }
            .onChange(of: photoItems) { Task { await attachPhotos() } }
        }

        private func load() async {
            do {
                let loaded = try await app.store.ticketDetail(id: ticketID)
                if loaded.ticket.projectId != detail?.ticket.projectId {
                    milestones = (try? await app.store.milestones(projectId: loaded.ticket.projectId)) ?? []
                }
                detail = loaded
                if !titleFocused { titleDraft = loaded.ticket.title }
            } catch {
                detail = nil
                missing = true
            }
        }

        // MARK: Layout

        private func content(_ detail: TicketDetail) -> some View {
            List {
                Section {
                    header(detail)
                    description(detail)
                }
                .listRowBackground(Theme.bgContent)
                .listRowSeparator(.hidden)

                Section("Properties") { properties(detail) }
                    .listRowBackground(Theme.bgElevated)

                subtickets(detail)
                relations(detail)
                attachments(detail)
                CommentsSection(ticketID: ticketID, comments: detail.comments, editor: $editor)
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }

        private func header(_ detail: TicketDetail) -> some View {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TicketNumber(detail.ticket.identifier).monospacedDigit()
                    Text("·")
                    Text(detail.project.name)
                    if let parent = detail.parent {
                        Text("›")
                        Button(parent.identifier) { app.open(ticket: parent.id) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                    }
                }
                .font(Theme.metaFont)
                .foregroundStyle(Theme.textTertiary)
                TextField("Title", text: $titleDraft, axis: .vertical)
                    .font(Theme.titleFont)
                    .foregroundStyle(Theme.textPrimary)
                    .focused($titleFocused)
                    .submitLabel(.done)
                    .onChange(of: titleDraft) {
                        // A newline from the return key ends editing instead of entering the title.
                        if titleDraft.contains("\n") {
                            titleDraft = titleDraft.replacingOccurrences(of: "\n", with: "")
                            titleFocused = false
                        }
                    }
                    .onChange(of: titleFocused) { if !titleFocused { saveTitle(detail) } }
                    .accessibilityIdentifier("detail.title")
                StatusChip(status: detail.ticket.status) { status in
                    Task { await app.setStatus(status, for: ticketID) }
                }
                .padding(.top, 2)
                .accessibilityIdentifier("detail.headerStatus")
            }
            .padding(.vertical, 4)
        }

        private func saveTitle(_ detail: TicketDetail) {
            let trimmed = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                titleDraft = detail.ticket.title
                return
            }
            guard trimmed != detail.ticket.title else { return }
            Task { await app.perform { try await app.store.updateTicket(id: ticketID, TicketPatch(title: trimmed)) } }
        }

        @ViewBuilder private func description(_ detail: TicketDetail) -> some View {
            let edit = {
                editor = TextEditorRequest(title: "Description", text: detail.ticket.description) { text in
                    await app.perform { try await app.store.updateTicket(id: ticketID, TicketPatch(description: text)) }
                        != nil
                }
            }
            if detail.ticket.description.isEmpty {
                Button("Add description…", action: edit)
                    .foregroundStyle(Theme.textTertiary)
                    .accessibilityIdentifier("detail.addDescription")
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    MarkdownView(
                        detail.ticket.description,
                        tickets: app.markdownTickets,
                        style: Theme.markdownStyle,
                        resolveImage: app.markdownAttachmentResolver,
                        imageRevision: detail.attachments.hashValue,
                        onSourceChange: { updated in
                            Task {
                                await app.perform {
                                    try await app.store.updateTicket(id: ticketID, TicketPatch(description: updated))
                                }
                            }
                        }
                    )
                    Button("Edit Description", systemImage: "pencil", action: edit)
                        .font(Theme.metaFont)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail.editDescription")
                }
            }
        }

        @ViewBuilder private func properties(_ detail: TicketDetail) -> some View {
            let ticket = detail.ticket
            Picker(
                selection: Binding(
                    get: { ticket.status }, set: { status in Task { await app.setStatus(status, for: ticketID) } })
            ) {
                ForEach(TicketStatus.allCases, id: \.self) { status in
                    StatusMenuLabel(status: status).tag(status)
                }
            } label: {
                Label {
                    Text("Status")
                } icon: {
                    StatusGlyph(status: ticket.status, size: 16)
                }
            }
            .accessibilityIdentifier("detail.status")
            Picker(
                selection: Binding(
                    get: { ticket.priority },
                    set: { priority in Task { await app.setPriority(priority, for: ticketID) } })
            ) {
                ForEach(TicketPriority.menuOrder, id: \.self) { priority in
                    Label(priority.displayName, systemImage: priority.menuSymbol).tag(priority)
                }
            } label: {
                Label {
                    Text("Priority")
                } icon: {
                    PriorityGlyph(priority: ticket.priority, size: 16)
                }
            }
            .accessibilityIdentifier("detail.priority")
            Picker(
                selection: Binding(
                    get: { ticket.projectId }, set: { id in Task { await app.move(ticketID, toProject: id) } })
            ) {
                ForEach(app.projects + (app.projects.contains { $0.id == ticket.projectId } ? [] : [detail.project])) {
                    project in
                    Text(project.name).tag(project.id)
                }
            } label: {
                Label("Project", systemImage: "folder")
            }
            Button {
                app.parentPicking = [ticketID]
            } label: {
                LabeledContent {
                    Text(detail.parent.map { "\($0.identifier) \($0.title)" } ?? "None").lineLimit(1)
                } label: {
                    Label("Parent", systemImage: "arrow.turn.left.up")
                }
            }
            .foregroundStyle(Theme.textPrimary)
            Button {
                choosingLabels = true
            } label: {
                LabeledContent {
                    Text(detail.labels.isEmpty ? "None" : detail.labels.map(\.name).joined(separator: ", ")).lineLimit(
                        1)
                } label: {
                    Label("Labels", systemImage: "tag")
                }
            }
            .foregroundStyle(Theme.textPrimary)
            if !milestones.isEmpty || ticket.milestoneId != nil {
                Picker(
                    selection: Binding(
                        get: { ticket.milestoneId },
                        set: { id in
                            Task {
                                await app.perform {
                                    try await app.store.updateTicket(id: ticketID, TicketPatch(milestoneId: .set(id)))
                                }
                            }
                        })
                ) {
                    Text("None").tag(String?.none)
                    ForEach(milestones) { milestone in Text(milestone.name).tag(Optional(milestone.id)) }
                } label: {
                    Label("Milestone", systemImage: "flag")
                }
            }
            Toggle(
                isOn: Binding(
                    get: { ticket.waitingOn == .user },
                    set: { on in
                        Task { await app.setWaitingOn(on ? .user : nil, for: [ticketID]) }
                    })
            ) {
                Label("Waiting on Me", systemImage: "person.crop.circle.badge.clock")
            }
            .disabled(ticket.status.isClosed)
            LabeledContent("Created", value: ticket.createdAt.formatted(date: .abbreviated, time: .shortened))
                .foregroundStyle(Theme.textSecondary)
            LabeledContent("Updated", value: ticket.updatedAt.formatted(date: .abbreviated, time: .shortened))
                .foregroundStyle(Theme.textSecondary)
        }

        private func subtickets(_ detail: TicketDetail) -> some View {
            Section {
                ForEach(detail.children) { child in
                    NavigationLink(value: Route.ticket(child.id)) {
                        HStack(spacing: 10) {
                            StatusGlyph(status: child.status)
                            Text(child.title).foregroundStyle(Theme.textPrimary).lineLimit(2)
                            Spacer()
                            TicketNumber(child.identifier).font(Theme.metaFont).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .contextMenu { TicketActions(ticket: child) }
                }
                Button("Add Sub-ticket", systemImage: "plus") {
                    app.creation = CreationRequest(projectID: detail.ticket.projectId, parentID: ticketID)
                }
                .accessibilityIdentifier("detail.addSubticket")
            } header: {
                HStack {
                    Text("Sub-tickets")
                    if !detail.children.isEmpty {
                        let done = detail.children.filter { $0.status == .done }.count
                        Text("\(done)/\(detail.children.count)").foregroundStyle(Theme.textTertiary)
                        Spacer()
                        Button("Show as List") { app.path.append(.children(ticketID)) }
                            .font(Theme.metaFont)
                            .textCase(nil)
                    }
                }
            }
            .listRowBackground(Theme.bgElevated)
        }

        private func relations(_ detail: TicketDetail) -> some View {
            Section("Relations") {
                let rows = RelationKind.allCases.flatMap { kind in kind.refs(in: detail.relations).map { (kind, $0) } }
                ForEach(rows, id: \.1.id) { kind, ref in
                    NavigationLink(value: Route.ticket(ref.id)) {
                        HStack(spacing: 10) {
                            Text(kind.title).font(Theme.metaFont).foregroundStyle(Theme.textTertiary).frame(
                                width: 92, alignment: .leading)
                            StatusGlyph(status: ref.status)
                            Text(ref.title).lineLimit(1)
                            Spacer()
                            TicketNumber(ref.identifier).font(Theme.metaFont).foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { Task { await removeRelation(kind, other: ref.id) } }
                    }
                }
                Menu {
                    ForEach(RelationKind.allCases) { kind in
                        Button(kind.title) { relationPicking = kind }
                    }
                } label: {
                    Label("Add Relation", systemImage: "plus")
                }
                .accessibilityIdentifier("detail.addRelation")
            }
            .listRowBackground(Theme.bgElevated)
        }

        private func attachments(_ detail: TicketDetail) -> some View {
            Section("Links & Files") {
                ForEach(detail.attachments) { attachment in
                    Button {
                        Task { await open(attachment, in: detail.attachments) }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(attachment.title).foregroundStyle(Theme.textPrimary).lineLimit(1)
                                if let url = attachment.url, attachment.kind == .link {
                                    Text(url).font(Theme.metaFont).foregroundStyle(Theme.textTertiary).lineLimit(1)
                                }
                            }
                        } icon: {
                            Image(
                                systemName: attachment.kind == .link ? "link" : (attachment.isImage ? "photo" : "doc"))
                        }
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) {
                            Task { await app.perform { try await app.store.removeAttachment(id: attachment.id) } }
                        }
                    }
                }
                Menu {
                    Button("Link…", systemImage: "link") { addingLink = true }
                    Button("File…", systemImage: "folder") { importingFile = true }
                } label: {
                    Label("Add Link or File", systemImage: "plus")
                }
                PhotosPicker(selection: $photoItems, matching: .images) {
                    Label("Add Photos", systemImage: "photo.on.rectangle")
                }
            }
            .listRowBackground(Theme.bgElevated)
        }

        // MARK: Actions

        private func addRelation(_ kind: RelationKind, other: String) async {
            let (from, to) = kind.isOutgoing ? (ticketID, other) : (other, ticketID)
            await app.perform { try await app.store.addRelation(from: from, to: to, type: kind.type) }
        }

        private func removeRelation(_ kind: RelationKind, other: String) async {
            let (from, to) = kind.isOutgoing ? (ticketID, other) : (other, ticketID)
            await app.perform { try await app.store.removeRelation(from: from, to: to, type: kind.type) }
        }

        private func open(_ attachment: Attachment, in all: [Attachment]) async {
            if attachment.kind == .link, let string = attachment.url, let url = URL(string: string) {
                if MarkdownLinker.isTicketURL(url) {
                    _ = MobileLinks.route(url, app: app, attachment: nil)
                } else {
                    await UIApplication.shared.open(url)
                }
                return
            }
            if let request = AttachmentGalleryRequest(attachments: all, opening: attachment.id) {
                gallery = request
                return
            }
            await preview(attachment: attachment.id)
        }

        private func preview(attachment id: String) async {
            previewURL = await app.localFile(forAttachment: id)
        }

        private func addLink() {
            var text = linkURL.trimmingCharacters(in: .whitespacesAndNewlines)
            linkURL = ""
            guard !text.isEmpty else { return }
            if !text.contains("://") { text = "https://" + text }
            Task { await app.perform { try await app.store.addLink(ticketId: ticketID, title: nil, url: text) } }
        }

        private func attachFiles(_ urls: [URL]) async {
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                await app.perform { try await app.store.addFile(ticketId: ticketID, file: url) }
            }
        }

        private func attachPhotos() async {
            let items = photoItems
            guard !items.isEmpty else { return }
            photoItems = []
            var images: [PastedImage] = []
            for (index, item) in items.enumerated() {
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
                let type = item.supportedContentTypes.first { $0.conforms(to: .image) }
                let ext = type?.preferredFilenameExtension ?? "jpg"
                images.append(PastedImage(data: data, filename: "Photo \(index + 1).\(ext)"))
            }
            await app.attach(images, to: ticketID)
        }
    }

    /// A relation as seen from the ticket being shown.
    enum RelationKind: String, CaseIterable, Identifiable {
        case blocks, blockedBy, related, duplicateOf, duplicatedBy

        var id: String { rawValue }

        var title: String {
            switch self {
            case .blocks: "Blocks"
            case .blockedBy: "Blocked by"
            case .related: "Related to"
            case .duplicateOf: "Duplicate of"
            case .duplicatedBy: "Duplicated by"
            }
        }

        var type: RelationType {
            switch self {
            case .blocks, .blockedBy: .blocks
            case .related: .related
            case .duplicateOf, .duplicatedBy: .duplicate
            }
        }

        /// Whether this ticket is the `from` side of the stored relation.
        var isOutgoing: Bool { self != .blockedBy && self != .duplicatedBy }

        func refs(in relations: TicketRelations) -> [TicketRef] {
            switch self {
            case .blocks: relations.blocks
            case .blockedBy: relations.blockedBy
            case .related: relations.related
            case .duplicateOf: relations.duplicateOf
            case .duplicatedBy: relations.duplicatedBy
            }
        }
    }

    /// Labels on one ticket; typing a new name creates it (task 6.5).
    private struct LabelPickerSheet: View {
        @Environment(AppModel.self) private var app
        @Environment(\.dismiss) private var dismiss
        let ticketID: String
        let current: [TicketLabel]
        @State private var all: [TicketLabel] = []
        @State private var chosen: Set<String> = []
        @State private var newName = ""

        var body: some View {
            NavigationStack {
                List {
                    Section {
                        HStack {
                            TextField("New label", text: $newName)
                                .onSubmit(addNew)
                            Button("Add", action: addNew)
                                .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    Section {
                        ForEach(all) { label in
                            Button {
                                if chosen.contains(label.name) {
                                    chosen.remove(label.name)
                                } else {
                                    chosen.insert(label.name)
                                }
                            } label: {
                                HStack {
                                    Circle().fill(Color(hexString: label.color)).frame(width: 10, height: 10)
                                    Text(label.name).foregroundStyle(Theme.textPrimary)
                                    Spacer()
                                    if chosen.contains(label.name) {
                                        Image(systemName: "checkmark").foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationTitle("Labels")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
                }
                .task {
                    all = (try? await app.store.labels()) ?? []
                    chosen = Set(current.map(\.name))
                }
            }
        }

        private func addNew() {
            let name = newName.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return }
            chosen.insert(name)
            newName = ""
            Task {
                _ = await app.perform { try await app.store.addLabel(ticketId: ticketID, name: name) }
                all = (try? await app.store.labels()) ?? all
            }
        }

        private func save() {
            let names = Array(chosen)
            Task {
                await app.perform { try await app.store.setLabels(ticketId: ticketID, names: names) }
                dismiss()
            }
        }
    }
#endif
