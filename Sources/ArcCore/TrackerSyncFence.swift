import Foundation
import GRDB
import Synchronization

#if DEBUG
    import OSLog
#endif

/// An account notification invalidates every lease synchronously, including reads outside the worker task.
package final class TrackerSyncFence: Sendable {
    private let generation = Mutex(UUID())

    #if DEBUG
        private let traceOrdering: Bool
        private static let logger = Logger(subsystem: "com.ficklebits.arc", category: "TrackerSyncOrdering")
        @TaskLocal private static var operation: UUID?
    #endif

    package init(traceOrdering: Bool = false) {
        #if DEBUG
            self.traceOrdering = traceOrdering
        #endif
    }

    package func invalidate(accountNotification: Bool = false) {
        #if DEBUG
            if traceOrdering && accountNotification { Self.logger.notice("account-notification") }
        #endif
        generation.withLock {
            #if DEBUG
                let invalidated = $0
            #endif
            $0 = UUID()
            #if DEBUG
                if traceOrdering {
                    Self.logger.notice(
                        "lease-invalidated lease=\(invalidated.uuidString, privacy: .public) notification=\(accountNotification)"
                    )
                }
            #endif
        }
    }

    package func lease() -> Lease {
        Lease(fence: self, generation: generation.withLock { $0 })
    }

    package struct Lease: Sendable {
        fileprivate let fence: TrackerSyncFence
        fileprivate let generation: UUID

        static func independent() -> Self { TrackerSyncFence().lease() }

        package func check() throws {
            try Task.checkCancellation()
            try withValidLease {}
        }

        func checkAccount(using transport: any TrackerSyncTransport) async throws {
            try check()
            try await transport.validateAccount()
            try check()
        }

        // Operation IDs are transient; never use account, record, asset, or outbox identifiers here.
        nonisolated(nonsending) func traceOperation<T>(_ name: StaticString, _ body: () async throws -> T) async throws
            -> T
        {
            #if DEBUG
                if fence.traceOrdering {
                    return try await TrackerSyncFence.$operation.withValue(UUID()) {
                        traceEvent(name, "operation-enter")
                        do {
                            let result = try await body()
                            traceEvent(name, "operation-returned")
                            return result
                        } catch is CancellationError {
                            traceEvent(name, "operation-cancelled")
                            throw CancellationError()
                        } catch {
                            traceEvent(name, "operation-threw")
                            throw error
                        }
                    }
                }
            #endif
            return try await body()
        }

        package nonisolated(nonsending) func traceRequest<T>(_ name: StaticString, _ body: () async throws -> T)
            async throws -> T
        {
            #if DEBUG
                if fence.traceOrdering {
                    let request = UUID()
                    traceEvent(name, "request-enter", request: request)
                    do {
                        let result = try await body()
                        traceEvent(name, "request-returned", request: request)
                        return result
                    } catch {
                        traceEvent(name, "request-threw", request: request)
                        throw error
                    }
                }
            #endif
            return try await body()
        }

        #if DEBUG
            private func traceEvent(
                _ name: StaticString, _ event: StaticString, request: UUID? = nil,
                operation: UUID? = TrackerSyncFence.operation
            ) {
                TrackerSyncFence.logger.notice(
                    "\(event.description, privacy: .public) kind=\(name.description, privacy: .public) lease=\(generation.uuidString, privacy: .public) op=\(operation?.uuidString ?? "-", privacy: .public) request=\(request?.uuidString ?? "-", privacy: .public)"
                )
            }
        #endif

        package func traceAccountRejection(_ reason: StaticString) {
            #if DEBUG
                if fence.traceOrdering { traceEvent(reason, "account-rejected") }
            #endif
        }

        func publicationTrace(_ name: StaticString) -> (@Sendable () -> Void)? {
            #if DEBUG
                if fence.traceOrdering {
                    let operation = TrackerSyncFence.operation
                    return { traceEvent(name, "published", operation: operation) }
                }
            #endif
            return nil
        }

        /// Serialize commit against invalidation. Waiting for SQLite and computing the transaction
        /// do not hold the fence, so an account notification can invalidate a queued or slow write.
        func write<T: Sendable>(
            to store: ArcStore, committing name: StaticString? = nil, _ body: @Sendable (Database) throws -> T
        ) async throws -> T {
            #if DEBUG
                // GRDB runs this on a dispatch queue, so capture the async caller's operation explicitly.
                let operation = TrackerSyncFence.operation
            #endif
            do {
                try check()
                return try await store.pool.writeWithoutTransaction { db in
                    try db.beginTransaction(.immediate)
                    do {
                        try check()
                        let result = try body(db)
                        try withValidLease {
                            try db.commit()
                            #if DEBUG
                                if fence.traceOrdering, let name {
                                    traceEvent(name, "committed", operation: operation)
                                }
                            #endif
                        }
                        return result
                    } catch {
                        try? db.rollback()
                        throw error
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ArcError.wrapping(error)
            }
        }

        package func withValidLease<T>(_ body: () throws -> T) throws -> T {
            try fence.generation.withLock {
                guard $0 == generation else { throw CancellationError() }
                return try body()
            }
        }
    }
}
