import AppKit
import ArcCore
import ArcSync
import ArcUI
import CloudKit
import Foundation

/// One-shot verification of the disposable Development UI tracker without driving interprocess UI events.
enum TrackerSyncFullDevelopment {
    enum Action: String {
        case prepare = "full-prepare"
        case seed = "full-seed"
        case join = "full-join"
        case sync = "full-sync"
        case openFile = "full-open-file"
        case openImage = "full-open-image"
    }

    @MainActor static func run(
        _ action: Action, arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment
    ) async throws {
        #if !DEBUG
            throw ArcError.invalidArgument(
                "Full tracker verification requires a debug build with Development CloudKit signing.")
        #else
            let opensAsset = action == .openFile || action == .openImage
            guard arguments.count == (opensAsset ? 4 : 3), arguments[0] == TrackerSyncDevelopment.flag else {
                throw ArcError.invalidArgument(
                    "Usage: ArcApp \(TrackerSyncDevelopment.flag) \(action.rawValue) <tracker UUID>\(opensAsset ? " <attachment UUID>" : "")"
                )
            }
            let uiArguments = [TrackerSyncDevelopmentUI.flag, arguments[2]]
            let invocation = try TrackerSyncDevelopmentUI.Invocation(arguments: uiArguments, environment: environment)
            let container = try TrackerSyncDevelopment.signedDevelopmentContainer()
            let zoneName = TrackerSyncDevelopmentUI.zoneName(for: invocation.trackerID)
            if action == .prepare { try invocation.database.requireFreshDirectory() }
            let (store, session) = try TrackerSyncDevelopmentUI.open(arguments: uiArguments, environment: environment)
            defer { session.stop() }
            if action == .prepare {
                print("Prepared an empty disposable store for \(zoneName).")
                return
            }

            let fence = TrackerSyncFence(traceOrdering: invocation.traceOrdering)
            let observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) {
                _ in
                fence.invalidate(accountNotification: true)
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let lease = fence.lease()
            let account = try await CloudKitTrackerSyncTransport.account(
                in: CKContainer(identifier: container), lease: lease)
            let scope = TrackerSyncScope(
                trackerID: invocation.trackerID, container: container,
                environment: TrackerSyncDevelopment.environment, account: account)
            let boundScope = try await store.trackerSyncScope()
            if let boundScope, boundScope != scope { throw CloudKitTrackerSyncTransport.AccountError.mismatch }
            if action != .seed && action != .join && boundScope == nil {
                throw ArcError.invalidArgument("Seed or join this disposable store first.")
            }
            guard try await !TrackerSyncDevelopmentDatabase.isPaused(store) else {
                throw ArcError.invalidArgument(
                    "Resume the disposable store in the Development UI before running verification.")
            }

            let transport = CloudKitTrackerSyncTransport(scope: scope, zoneName: zoneName, lease: lease)
            let enrollment = TrackerSyncEnrollment(store: store, transport: transport, lease: lease)
            switch action {
            case .prepare: return
            case .seed:
                if boundScope == nil { try await transport.prepareZone(createIfMissing: true, requireFresh: true) }
                try await enrollment.beginSeed()
            case .join:
                try await transport.prepareZone(createIfMissing: false)
                try await enrollment.beginJoin()
            case .sync: break
            case .openFile, .openImage:
                let id = arguments[3]
                guard UUID(uuidString: id) != nil else {
                    throw ArcError.invalidArgument("Use a valid attachment UUID.")
                }
                let data: Data
                if action == .openFile {
                    let file = try await TrackerSyncAttachments(store: store).file(
                        id: id, transport: transport, lease: lease)
                    data = try Data(contentsOf: file)
                } else {
                    let clock = ContinuousClock()
                    let deadline = clock.now + .seconds(30)
                    session.start()
                    while session.attachmentAccess == nil && clock.now < deadline && !session.canRetry {
                        try lease.check()
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard session.attachmentAccess != nil else { throw ArcError.conflict(session.detail) }
                    let model = AppModel(store: store, trackerSync: session)
                    guard case .loaded(let bytes) = await model.markdownAttachmentResolver("arc://attachment/\(id)"),
                        NSImage(data: bytes) != nil
                    else {
                        throw ArcError.conflict("The Markdown attachment reference did not resolve to an image.")
                    }
                    data = bytes
                }
                try lease.check()
                let asset = TrackerSyncAsset(data: data)
                print("Verified \(asset.size) bytes, SHA-256 \(asset.digest).")
                return
            }
            try await TrackerSyncWorker(store: store, transport: transport, lease: lease).syncOnce()
            print("Completed \(action.rawValue) for \(zoneName).")
        #endif
    }
}
