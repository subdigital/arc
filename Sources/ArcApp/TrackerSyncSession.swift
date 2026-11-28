import ArcCore
import CloudKit
import Foundation
import Observation

/// Owns the disposable tracker worker independently of windows and settings views.
@MainActor @Observable
final class TrackerSyncSession {
    enum Status: String {
        case off = "Off"
        case active = "Active"
        case paused = "Paused"
        case attention = "Needs Attention"
    }

    struct Configuration: Sendable {
        let trackerID: UUID
        let container: String
        let account: @Sendable () async throws -> String
        let makeTransport: @Sendable (TrackerSyncScope, TrackerSyncFence.Lease) -> any TrackerSyncEnrollmentTransport & TrackerSyncAssetTransport

        func scope(for account: String) -> TrackerSyncScope {
            .init(trackerID: trackerID, container: container, environment: TrackerSyncDevelopment.environment, account: account)
        }
    }

    struct AttachmentAccess: Sendable {
        let transport: any TrackerSyncAssetTransport
        let lease: TrackerSyncFence.Lease
    }

    private(set) var status: Status = .off
    private(set) var detail = "Checking this disposable database…"
    private(set) var canEnroll = false
    private(set) var canRetry = false
    private(set) var isBound = false
    private(set) var isManuallyPaused = false
    private(set) var isChangingPause = false

    let trackerID: UUID
    @ObservationIgnored private(set) var attachmentAccess: AttachmentAccess?
    @ObservationIgnored private let store: ArcStore
    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let notifications: NotificationCenter
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let sessionLock: FileHandle?
    @ObservationIgnored private let fence: TrackerSyncFence
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var activity: Task<Void, Never>?

    init(
        store: ArcStore, configuration: Configuration, sessionLock: FileHandle? = nil,
        notifications: NotificationCenter = .default, pollInterval: Duration = .seconds(10),
        fence: TrackerSyncFence = TrackerSyncFence()
    ) {
        self.store = store
        self.configuration = configuration
        self.sessionLock = sessionLock
        self.notifications = notifications
        self.pollInterval = pollInterval
        self.fence = fence
        trackerID = configuration.trackerID
    }

    isolated deinit { stop() }

    func start() {
        guard observer == nil else { return }
        observer = notifications.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self, fence] _ in
            // Invalidate at delivery, before hopping to the main actor to cancel and restart the worker.
            fence.invalidate(accountNotification: true)
            Task { @MainActor in self?.accountChanged() }
        }
        schedule()
    }

    func stop() {
        fence.invalidate()
        activity?.cancel()
        attachmentAccess = nil
        if let observer { notifications.removeObserver(observer) }
        observer = nil
    }

    func enroll(as role: TrackerSyncDevelopmentDatabase.Role) {
        guard canEnroll else { return }
        schedule(enrolling: role)
    }

    func setPaused(_ paused: Bool) {
        guard isBound, !isChangingPause, paused != isManuallyPaused else { return }
        isChangingPause = true
        schedule(pausing: paused)
    }

    func retry() {
        guard canRetry, !isChangingPause else { return }
        schedule()
    }

    private func accountChanged() {
        guard observer != nil, !isChangingPause else { return }
        schedule()
    }

    private func schedule(enrolling role: TrackerSyncDevelopmentDatabase.Role? = nil, pausing: Bool? = nil) {
        fence.invalidate()
        attachmentAccess = nil
        canEnroll = false
        canRetry = false
        if isBound || pausing != nil {
            status = .paused
            detail = pausing == true || (pausing == nil && isManuallyPaused)
                ? "Sync is paused on this Mac. You can keep editing locally."
                : "Checking the bound iCloud account. You can keep editing locally."
        } else {
            status = .off
            detail = role == nil ? "Checking this disposable database…" : "Preparing enrollment…"
        }
        let previous = activity
        previous?.cancel()
        activity = Task { [weak self, store, configuration, fence, pollInterval] in
            do {
                if let pausing { try await TrackerSyncDevelopmentDatabase.setPaused(pausing, in: store) }
                // Drain a cancelled worker before acquiring the same database lock again.
                await previous?.value
                try Task.checkCancellation()
                if let role {
                    let lease = fence.lease()
                    let account = try await configuration.account()
                    try lease.check()
                    guard !account.isEmpty else { throw CloudKitTrackerSyncTransport.AccountError.unavailable }
                    let engine = TrackerSyncEnrollment(store: store, transport: configuration.makeTransport(configuration.scope(for: account), lease), lease: lease)
                    switch role {
                    case .seed: try await engine.beginSeed()
                    case .joiner: try await engine.beginJoin()
                    }
                }
                let scope = try await store.trackerSyncScope()
                let paused = try await TrackerSyncDevelopmentDatabase.isPaused(store)
                let isEnrolled = try await store.isTrackerSyncEnrolled()
                try Task.checkCancellation()
                self?.isManuallyPaused = paused
                self?.isChangingPause = false
                guard let scope else {
                    guard !isEnrolled else { throw ArcError.conflict("This database has no valid tracker sync scope.") }
                    self?.canEnroll = true
                    self?.show(.off, "Sync is off. Seed or join to opt in for this disposable database.")
                    return
                }
                guard scope == configuration.scope(for: scope.account), !scope.account.isEmpty else {
                    throw ArcError.conflict("This database is bound to another tracker, container, or CloudKit environment.")
                }
                self?.isBound = true
                guard !paused else {
                    self?.show(.paused, "Sync is paused on this Mac. You can keep editing locally.")
                    return
                }
                while true {
                    try Task.checkCancellation()
                    let lease = fence.lease()
                    let transport = configuration.makeTransport(scope, lease)
                    let worker = TrackerSyncWorker(store: store, transport: transport, lease: lease)
                    do {
                        try await worker.run(pollInterval: pollInterval, onStatus: { [weak self] result in
                            await self?.report(result, access: .init(transport: transport, lease: lease))
                        })
                    } catch let error as CloudKitTrackerSyncTransport.AccountError {
                        try lease.check()
                        fence.invalidate()
                        self?.attachmentAccess = nil
                        self?.showAccountError(error)
                        // Retry only the existing scope. The notification wakes this before the next poll.
                        try await Task.sleep(for: pollInterval)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                fence.invalidate()
                self?.attachmentAccess = nil
                self?.isChangingPause = false
                self?.canRetry = true
                if role != nil { self?.canEnroll = true }
                if let accountError = error as? CloudKitTrackerSyncTransport.AccountError {
                    self?.showAccountError(accountError)
                } else if !(error is CancellationError) {
                    let message = (error as? ArcError)?.message
                        ?? "CloudKit could not complete sync. Check connectivity and try again."
                    self?.show(.attention, message)
                }
            }
        }
    }

    private func report(_ result: TrackerSyncWorker.Status, access: AttachmentAccess) {
        guard (try? access.lease.check()) != nil else { return }
        switch result {
        case .exchanging:
            if status == .off || status == .paused {
                show(.active, "Exchanging changes. Initial seed or join may take longer.")
            }
        case .active:
            attachmentAccess = access
            show(.active, "Sync is running for this disposable tracker.")
        case .attention(let reason):
            attachmentAccess = access
            show(.attention, reason)
        case .retrying:
            attachmentAccess = nil
            show(.paused, "CloudKit is temporarily unavailable. Pending changes will retry automatically.")
        }
    }

    private func showAccountError(_ error: CloudKitTrackerSyncTransport.AccountError) {
        switch error {
        case .unavailable:
            show(.paused, "iCloud is unavailable. Sign in to the original account to resume; local edits are kept.")
        case .mismatch:
            show(.attention, "Sync is paused because the iCloud account changed. Return to the original account or use a separate database.")
        }
    }

    private func show(_ status: Status, _ detail: String) {
        self.status = status
        self.detail = detail
    }
}
