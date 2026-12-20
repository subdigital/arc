import ArcCore
import CloudKit
import Darwin
import Foundation
import OSLog
import Observation

/// Owns the tracker worker independently of windows and settings views.
@MainActor @Observable
package final class TrackerSyncSession {
    package enum Status: String {
        case off = "Off"
        case active = "Active"
        case paused = "Paused"
        case attention = "Needs Attention"
    }

    package enum EnrollmentOption {
        case development, productionSetup
    }

    package enum EnrollmentRole {
        case seed, joiner
    }

    package enum SetupChoice {
        case upload, download
    }

    package enum Progress: Equatable {
        case checkingAccount
        case discovering
        case backingUp
        case confirmingUpload
        case preparingDownload
        case working(TrackerSyncWorker.Work)

        package var label: String {
            switch self {
            case .checkingAccount: "Checking your iCloud account…"
            case .discovering: "Looking for Arc data in iCloud…"
            case .backingUp: "Making and checking a backup on this Mac…"
            case .confirmingUpload: "Checking the backup before uploading…"
            case .preparingDownload: "Preparing a separate copy for your iCloud data…"
            case .working(.preparingUpload): "Preparing your first upload…"
            case .working(.uploadingSeed): "Uploading your Arc data…"
            case .working(.finishingUpload): "Finishing your first upload…"
            case .working(.downloading): "Downloading your Arc data…"
            case .working(.exchanging): "Syncing recent changes…"
            }
        }
    }

    package struct Configuration: Sendable {
        package enum Mode: Sendable {
            case development(UUID)
            case production(TrackerSyncProductionStore)
        }

        package let mode: Mode
        package let container: String
        package let account: @Sendable (TrackerSyncFence.Lease) async throws -> String
        package let makeTransport:
            @Sendable (TrackerSyncScope, TrackerSyncFence.Lease) -> any TrackerSyncEnrollmentTransport
                & TrackerSyncAssetTransport
        package var productionSetup: TrackerSyncProductionSetup? = nil

        package init(
            mode: Mode,
            container: String,
            account: @escaping @Sendable (TrackerSyncFence.Lease) async throws -> String,
            makeTransport:
                @escaping @Sendable (TrackerSyncScope, TrackerSyncFence.Lease) -> any TrackerSyncEnrollmentTransport
                & TrackerSyncAssetTransport,
            productionSetup: TrackerSyncProductionSetup? = nil
        ) {
            self.mode = mode
            self.container = container
            self.account = account
            self.makeTransport = makeTransport
            self.productionSetup = productionSetup
        }

        package var productionStore: TrackerSyncProductionStore? {
            if case .production(let store) = mode { return store }
            return nil
        }

        package func scope(trackerID: UUID, account: String) -> TrackerSyncScope {
            .init(
                trackerID: trackerID, container: container,
                environment: productionStore == nil
                    ? TrackerSyncZones.developmentEnvironment : TrackerSyncProductionStore.environment, account: account
            )
        }

        package func isPaused(in store: ArcStore) async throws -> Bool {
            if let productionStore { return try await productionStore.isPaused() }
            return try await TrackerSyncDevelopmentDatabase.isPaused(store)
        }

        package func setPaused(_ paused: Bool, in store: ArcStore) async throws {
            if let productionStore {
                try await productionStore.setPaused(paused)
            } else {
                try await TrackerSyncDevelopmentDatabase.setPaused(paused, in: store)
            }
        }
    }

    private struct EnrollmentRequest {
        let role: EnrollmentRole
        let trackerID: UUID
    }

    package struct AttachmentAccess: Sendable {
        package let transport: any TrackerSyncAssetTransport
        package let lease: TrackerSyncFence.Lease
    }

    package private(set) var status: Status = .off
    package private(set) var detail = "Checking this database…"
    package private(set) var enrollmentOption: EnrollmentOption?
    package var canEnroll: Bool { enrollmentOption != nil }
    package private(set) var canRetry = false
    package private(set) var isBound = false
    package private(set) var isManuallyPaused = false
    package private(set) var isChangingPause = false

    package private(set) var trackerID: UUID?
    package private(set) var productionRoute: TrackerSyncProductionSetup.Route?
    package private(set) var setupChoice: SetupChoice?
    package private(set) var uploadConfirmation: TrackerSyncProductionSetup.UploadConfirmation?
    package private(set) var isSettingUp = false
    package private(set) var progress: Progress?
    package let dataSelection: TrackerSyncDataSelection?
    package var isProduction: Bool { configuration.productionStore != nil }

    @ObservationIgnored package private(set) var attachmentAccess: AttachmentAccess?
    @ObservationIgnored private let store: ArcStore
    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let notifications: NotificationCenter
    @ObservationIgnored private let pollInterval: Duration
    @ObservationIgnored private let developmentSessionLock: FileHandle?
    @ObservationIgnored private var productionSessionLock: FileHandle?
    @ObservationIgnored private let fence: TrackerSyncFence
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var activity: Task<Void, Never>?
    @ObservationIgnored private var rearm: Task<Void, Never>?
    @ObservationIgnored private let rearmInterval: Duration

    private static let logger = Logger(subsystem: "com.ficklebits.arc", category: "TrackerSync")

    package init(
        store: ArcStore, configuration: Configuration, sessionLock: FileHandle? = nil,
        dataSelection: TrackerSyncDataSelection? = nil, notifications: NotificationCenter = .default,
        pollInterval: Duration = .seconds(10),
        rearmInterval: Duration = .seconds(300),
        fence: TrackerSyncFence = TrackerSyncFence()
    ) {
        self.store = store
        self.configuration = configuration
        developmentSessionLock = sessionLock
        self.dataSelection = dataSelection
        self.notifications = notifications
        self.pollInterval = pollInterval
        self.rearmInterval = rearmInterval
        self.fence = fence
        if case .development(let id) = configuration.mode { trackerID = id }
    }

    isolated deinit { stop() }

    package func start() {
        guard observer == nil else { return }
        observer = notifications.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) {
            [weak self, fence] _ in
            // Invalidate at delivery, before hopping to the main actor to cancel and restart the worker.
            fence.invalidate(accountNotification: true)
            Task { @MainActor in self?.accountChanged() }
        }
        schedule()
    }

    package func stop() {
        fence.invalidate()
        activity?.cancel()
        rearm?.cancel()
        rearm = nil
        attachmentAccess = nil
        if let observer { notifications.removeObserver(observer) }
        observer = nil
        productionSessionLock = nil
        progress = nil
        isSettingUp = false
    }

    package func enroll(as role: EnrollmentRole) {
        guard enrollmentOption == .development, let trackerID else { return }
        schedule(enrolling: .init(role: role, trackerID: trackerID))
    }

    package func discoverProduction(for choice: SetupChoice) {
        guard !isSettingUp, enrollmentOption == .productionSetup, dataSelection?.hasPeer != true,
            choice != .download || dataSelection != nil
        else { return }
        setupChoice = choice
        runSetup(.discovering) { session, setup, local, lease in
            let route = try await setup.discover(for: local, lease: lease)
            try lease.check()
            if case .bound = route {
                session.schedule()
                return
            }
            session.productionRoute = route
            if case .blocked(let reason) = route {
                session.show(.attention, reason)
            } else {
                session.show(.off, "Sync is off. No Arc data has been moved.")
            }
        }
    }

    package func prepareProductionUpload() {
        guard case .upload(let offer) = productionRoute else { return }
        setupChoice = .upload
        runSetup(.backingUp) { session, setup, local, lease in
            let confirmation = try await setup.prepareUpload(offer, from: local, lease: lease)
            try lease.check()
            session.uploadConfirmation = confirmation
            session.show(.off, "Arc checked the backup. Your data hasn’t been uploaded.")
        }
    }

    package func confirmProductionUpload() {
        guard let uploadConfirmation else { return }
        runSetup(.confirmingUpload) { session, setup, local, lease in
            try await setup.confirmUpload(uploadConfirmation, from: local, lease: lease)
            try lease.check()
            session.schedule()
        }
    }

    package func downloadProductionPeer() {
        guard let dataSelection, !dataSelection.hasPeer, case .download(let offer) = productionRoute else { return }
        setupChoice = .download
        runSetup(.preparingDownload) { session, setup, local, lease in
            let peer = try await setup.download(offer, separatelyFrom: local, lease: lease)
            try dataSelection.selectDownloadedPeer(peer, lease: lease)
            session.setupChoice = nil
            session.show(
                .off, "Your iCloud data is ready to download when you reopen Arc. This Mac’s Arc data hasn’t changed.")
        }
    }

    package func cancelProductionSetup() {
        guard setupChoice != nil else { return }
        schedule()
    }

    private func runSetup(
        _ phase: Progress,
        operation:
            @escaping @MainActor (
                TrackerSyncSession, TrackerSyncProductionSetup,
                TrackerSyncProductionStore, TrackerSyncFence.Lease
            ) async throws -> Void
    ) {
        guard !isSettingUp, enrollmentOption == .productionSetup, let setup = configuration.productionSetup,
            let local = configuration.productionStore
        else { return }
        isSettingUp = true
        productionRoute = nil
        uploadConfirmation = nil
        show(.off, phase.label, progress: phase)
        let lease = fence.lease()
        activity = Task { [weak self] in
            guard let self else { return }
            do {
                try lease.check()
                try await operation(self, setup, local, lease)
                try lease.check()
                isSettingUp = false
            } catch {
                guard (try? lease.check()) != nil else { return }
                isSettingUp = false
                if error is CancellationError {
                    show(.off, "Setup stopped. Check again to continue.")
                } else {
                    showFailure(error, during: phase)
                }
            }
        }
    }

    package func setPaused(_ paused: Bool) {
        guard isBound, !isChangingPause, paused != isManuallyPaused else { return }
        isChangingPause = true
        schedule(pausing: paused)
    }

    package func retry() {
        guard canRetry, !isChangingPause else { return }
        schedule()
    }

    package nonisolated static func lockDatabaseSession(at path: String) throws -> FileHandle {
        let descriptor = open(
            path + ".tracker-sync-ui.lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw ArcError.invalidArgument("Could not open the sync session lock.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            info.st_uid == geteuid(), info.st_nlink == 1, flock(descriptor, LOCK_EX | LOCK_NB) == 0
        else {
            close(descriptor)
            throw ArcError.invalidArgument("Close the other sync session for this database before reopening it.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func accountChanged() {
        guard observer != nil, !isChangingPause else { return }
        schedule()
    }

    private func schedule(enrolling request: EnrollmentRequest? = nil, pausing: Bool? = nil) {
        fence.invalidate()
        rearm?.cancel()
        rearm = nil
        attachmentAccess = nil
        productionRoute = nil
        setupChoice = nil
        uploadConfirmation = nil
        isSettingUp = false
        progress = nil
        let previousEnrollmentOption = enrollmentOption
        enrollmentOption = nil
        canRetry = false
        if isBound || pausing != nil {
            status = .paused
            detail =
                pausing == true || (pausing == nil && isManuallyPaused)
                ? "Sync is paused on this Mac. You can keep editing locally."
                : "Checking the bound iCloud account. You can keep editing locally."
        } else {
            status = .off
            detail = request == nil ? "Checking this database…" : "Preparing enrollment…"
        }
        let previous = activity
        previous?.cancel()
        activity = Task { [weak self, store, configuration, fence, pollInterval] in
            var didEnroll = false
            do {
                if let pausing { try await configuration.setPaused(pausing, in: store) }
                // Drain a cancelled worker before acquiring the same database lock again.
                await previous?.value
                try Task.checkCancellation()
                let productionStore = configuration.productionStore
                if let request {
                    let lease = fence.lease()
                    let account = try await configuration.account(lease)
                    try lease.check()
                    guard !account.isEmpty, account != CKCurrentUserDefaultName else {
                        throw CloudKitTrackerSyncTransport.AccountError.unavailable
                    }
                    let scope = configuration.scope(trackerID: request.trackerID, account: account)
                    let transport = configuration.makeTransport(scope, lease)
                    let engine = TrackerSyncEnrollment(store: store, transport: transport, lease: lease)
                    switch request.role {
                    case .seed: try await engine.beginSeed()
                    case .joiner: try await engine.beginJoin()
                    }
                    didEnroll = true
                }
                let scope: TrackerSyncScope
                if let productionStore {
                    let state = try await productionStore.state()
                    try Task.checkCancellation()
                    switch state {
                    case .source, .preparedJoin:
                        if configuration.productionSetup != nil { self?.enrollmentOption = .productionSetup }
                        self?.show(.off, "iCloud Sync is off for this Mac’s Arc data.")
                        return
                    case .bound(let boundScope, _):
                        // Only the bound session holding this lock may pause or run sync for the database.
                        if let self, self.productionSessionLock == nil {
                            self.productionSessionLock = try Self.lockDatabaseSession(at: store.path)
                        }
                        scope = boundScope
                        self?.trackerID = scope.trackerID
                    }
                } else {
                    let boundScope = try await store.trackerSyncScope()
                    let isEnrolled = try await store.isTrackerSyncEnrolled()
                    try Task.checkCancellation()
                    guard let boundScope else {
                        guard !isEnrolled else {
                            throw ArcError.conflict("This database has no valid tracker sync scope.")
                        }
                        self?.enrollmentOption = .development
                        self?.show(.off, "Sync is off. Seed or join to opt in for this disposable database.")
                        return
                    }
                    guard case .development(let trackerID) = configuration.mode,
                        boundScope == configuration.scope(trackerID: trackerID, account: boundScope.account),
                        !boundScope.account.isEmpty
                    else {
                        throw ArcError.conflict(
                            "This database is bound to another tracker, container, or CloudKit environment.")
                    }
                    scope = boundScope
                }
                let paused = try await configuration.isPaused(in: store)
                try Task.checkCancellation()
                self?.isManuallyPaused = paused
                self?.isChangingPause = false
                self?.isBound = true
                guard !paused else {
                    self?.show(.paused, "Sync is paused on this Mac. You can keep editing locally.")
                    return
                }
                self?.show(.active, Progress.checkingAccount.label, progress: .checkingAccount)
                while true {
                    try Task.checkCancellation()
                    let lease = fence.lease()
                    let transport = configuration.makeTransport(scope, lease)
                    let worker: TrackerSyncWorker
                    if let productionStore {
                        worker = TrackerSyncWorker(productionStore: productionStore, transport: transport, lease: lease)
                    } else {
                        worker = TrackerSyncWorker(store: store, transport: transport, lease: lease)
                    }
                    do {
                        try await worker.run(
                            pollInterval: pollInterval,
                            onStatus: { [weak self] result in
                                await self?.report(result, access: .init(transport: transport, lease: lease))
                            })
                    } catch let error as CloudKitTrackerSyncTransport.AccountError {
                        try lease.check()
                        fence.invalidate()
                        self?.attachmentAccess = nil
                        self?.canRetry = true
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
                if request != nil, !didEnroll { self?.enrollmentOption = previousEnrollmentOption }
                Self.logger.error("Sync stopped: \(TrackerSyncLog.describe(error), privacy: .public)")
                self?.showFailure(error)
                if request == nil || didEnroll, Self.restartsAfter(error) { self?.rearmAfterFailure() }
            }
        }
    }

    /// Errors that need a person (a conflict, a newer schema, a wrong scope, the
    /// account) stop sync until Retry. Anything else, such as a busy database,
    /// restarts on its own after `rearmInterval`.
    package nonisolated static func restartsAfter(_ error: any Error) -> Bool {
        if error is CancellationError || error is CloudKitTrackerSyncTransport.AccountError { return false }
        guard let arcError = error as? ArcError else { return true }
        switch arcError.code {
        case .conflict, .schemaTooNew, .invalidArgument: return false
        case .databaseBusy, .internal, .notFound: return true
        }
    }

    private func rearmAfterFailure() {
        guard isBound else { return }
        rearm?.cancel()
        rearm = Task { [weak self, rearmInterval] in
            try? await Task.sleep(for: rearmInterval)
            guard !Task.isCancelled, let self, self.canRetry, !self.isChangingPause else { return }
            Self.logger.info("Restarting sync after a failure")
            self.schedule()
        }
    }

    private func report(_ result: TrackerSyncWorker.Status, access: AttachmentAccess) async {
        guard (try? access.lease.check()) != nil else { return }
        switch result {
        case .working(let work):
            canRetry = false
            let phase = Progress.working(work)
            show(.active, phase.label, progress: phase)
        case .active:
            canRetry = false
            attachmentAccess = access
            show(
                .active,
                isProduction
                    ? "Arc will sync new changes automatically." : "Sync is running for this disposable tracker.")
        case .attention(let reason):
            canRetry = true
            attachmentAccess = access
            show(
                .attention,
                isProduction ? "Some Arc data couldn’t sync. Your changes are saved on this Mac. Try again." : reason)
        case .retrying:
            canRetry = true
            attachmentAccess = nil
            show(.paused, "iCloud is temporarily unavailable. Arc will retry automatically.")
        }
    }

    private func showFailure(_ error: any Error, during phase: Progress? = nil) {
        if let accountError = error as? CloudKitTrackerSyncTransport.AccountError {
            showAccountError(accountError)
        } else if !(error is CancellationError) {
            let arcError = error as? ArcError
            let message: String
            if !isProduction || arcError?.code == .databaseBusy || arcError?.code == .schemaTooNew {
                message = arcError?.message ?? "iCloud couldn’t complete sync. Check your connection and try again."
            } else {
                message =
                    switch phase ?? progress {
                    case .discovering: "Arc couldn’t check for your iCloud data. Check your connection and try again."
                    case .backingUp:
                        "Arc couldn’t verify a backup. Make sure this Mac has space and your attached files open, then try again. Nothing was uploaded."
                    case .confirmingUpload:
                        "Arc couldn’t confirm this upload. Your backup or iCloud data may have changed. Check again and make a new backup before uploading."
                    case .preparingDownload:
                        "Arc couldn’t prepare your iCloud data. This Mac’s Arc data hasn’t changed. Check again to retry."
                    default:
                        "Arc couldn’t sync. Your changes are saved on this Mac. Check your connection and attached files, then try again."
                    }
            }
            show(.attention, message)
        }
    }

    private func showAccountError(_ error: CloudKitTrackerSyncTransport.AccountError) {
        switch error {
        case .unavailable:
            let guidance =
                isBound ? "Sign in to the original account to resume." : "Sign in to iCloud and try setup again."
            show(.paused, "iCloud is unavailable. \(guidance) Local edits are kept.")
        case .mismatch:
            show(
                .attention,
                "The iCloud account changed. Sign in to the original account to continue. Your Arc data is still on this Mac."
            )
        }
    }

    private func show(_ status: Status, _ detail: String, progress: Progress? = nil) {
        self.status = status
        self.detail = detail
        self.progress = progress
    }
}
