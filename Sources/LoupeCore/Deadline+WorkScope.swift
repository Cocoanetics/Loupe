import Foundation

extension Deadline {
    /// Why a caller stopped waiting for an unfinished operation.
    public enum AbandonmentReason: String, Codable, Sendable {
        case deadlineExceeded
        case callerCancelled
    }

    public struct Abandonment: Codable, Sendable, Equatable {
        public let operationID: UUID
        public let parentID: UUID?
        /// A redacted label, when the deadline supplied one.
        public let label: String?
        public let reason: AbandonmentReason
        /// Historical abandonment remains recorded after the operation finishes.
        public let isComplete: Bool
    }

    /// An immutable observation, not a subscription. IDs cannot reconnect to work
    /// after decoding or a process restart.
    public struct WorkSnapshot: Codable, Sendable, Equatable {
        public let scopeID: UUID
        public let abandonments: [Abandonment]
        public let outstandingOperationIDs: [UUID]
        public let rootExited: Bool
        public let pendingCleanup: Bool

        public var hasOutstandingWork: Bool { !outstandingOperationIDs.isEmpty }
        public var isDrained: Bool { rootExited && !hasOutstandingWork && !pendingCleanup }
    }

    /// A live, in-process drain notification. Multiple and late observers are
    /// supported. Cancelling an observer neither cancels work nor ends its wait.
    public struct Completion: Sendable {
        fileprivate let state: WorkState
        public var snapshot: WorkSnapshot { state.snapshot }

        public func waitUntilDrained() async {
            await withCheckedContinuation { state.observeDrain($0) }
        }
    }

    /// Single-use observation of a call and its inherited deadline descendants.
    /// Establish this outside the entire tool invocation, even if it returns a
    /// failed report instead of throwing. Legacy unscoped calls still behave as
    /// before, but offer no live observation.
    public final class WorkScope: Sendable {
        fileprivate let state = WorkState()

        public init() {}
        public var snapshot: WorkSnapshot { state.snapshot }
        public var completion: Completion { Completion(state: state) }

        /// Cleanup runs after this scope's producers drain, and is included in
        /// public completion. It is awaited on the ordinary path; when producers
        /// outlive the root it is retained by an independent task. Cleanup never
        /// waits for an enclosing host scope or for its own completion token.
        public func run<T>(
            cleanup: (@Sendable () async -> Void)? = nil,
            _ body: () async throws -> T
        ) async rethrows -> T {
            state.begin(cleanup: cleanup != nil)
            let enclosing = WorkToken.register(id: state.id, label: nil)
            state.onDrain { enclosing.finish() }
            let context = WorkContext(states: (Deadline.workContext?.states ?? []) + [state], parentID: state.id)
            do {
                let result = try await Deadline.$workContext.withValue(context) { try await body() }
                await close(context: context, cleanup: cleanup)
                return result
            } catch {
                await close(context: context, cleanup: cleanup)
                throw error
            }
        }

        private func close(context: WorkContext, cleanup: (@Sendable () async -> Void)?) async {
            let producersFinished = state.closeRoot()
            guard let cleanup else { return }
            if producersFinished {
                await Deadline.$workContext.withValue(context) { await cleanup() }
                state.finishCleanup()
            } else {
                // Unstructured so caller cancellation cannot cancel cleanup,
                // while retaining logging and host task locals.
                Task { [state] in
                    await state.waitForProducers()
                    await Deadline.$workContext.withValue(context) { await cleanup() }
                    state.finishCleanup()
                }
            }
        }
    }

    /// Run blocking native work on a thread of its own, listed in the enclosing
    /// ``WorkScope`` until it returns.
    ///
    /// For a call that may block for as long as the user's UI wants it to — an
    /// `AXShowMenu` does not return while its menu is open — and so belongs on
    /// neither the main actor nor the cooperative pool. The caller does not wait;
    /// the scope's completion does, so a thread still blocked when the call ends
    /// shows up as outstanding work rather than vanishing.
    public static func detachThread(_ label: String, _ body: @escaping @Sendable () -> Void) {
        let token = WorkToken.register(label: label)
        let thread = Thread {
            body()
            token.finish()
        }
        thread.name = "Loupe: \(label)"
        thread.start()
    }

    @TaskLocal static var workContext: WorkContext?
}

struct WorkContext: Sendable {
    let states: [WorkState]
    let parentID: UUID?
}

/// A token is registered before its task is created. A surviving token keeps
/// every ancestor open while its body can still register more descendants.
struct WorkToken: Sendable {
    let id: UUID
    let context: WorkContext
    let label: String?

    static func register(id: UUID = UUID(), label: String?) -> WorkToken {
        let context = Deadline.workContext ?? WorkContext(states: [], parentID: nil)
        let token = WorkToken(id: id, context: context, label: label.map(Secrets.redact))
        for state in context.states { state.register(token.id) }
        return token
    }

    var childContext: WorkContext { WorkContext(states: context.states, parentID: id) }

    func abandon(_ reason: Deadline.AbandonmentReason) {
        for state in context.states {
            state.abandon(id, parentID: context.parentID, label: label, reason: reason)
        }
    }

    func finish() {
        for state in context.states { state.finish(id) }
    }
}

/// All state transitions are synchronous; continuations and callbacks are always
/// delivered after unlocking. No client error factory runs under this lock.
final class WorkState: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var started = false
    private var rootExited = false
    private var cleanup = false
    private var operations: Set<UUID> = []
    private var records: [Deadline.Abandonment] = []
    private var observers: [CheckedContinuation<Void, Never>] = []
    private var producerObservers: [CheckedContinuation<Void, Never>] = []
    private var callbacks: [@Sendable () -> Void] = []

    var snapshot: Deadline.WorkSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return Deadline.WorkSnapshot(
            scopeID: id,
            abandonments: records.map {
                Deadline.Abandonment(operationID: $0.operationID, parentID: $0.parentID,
                                     label: $0.label, reason: $0.reason,
                                     isComplete: !operations.contains($0.operationID))
            },
            outstandingOperationIDs: operations.sorted { $0.uuidString < $1.uuidString },
            rootExited: rootExited, pendingCleanup: cleanup)
    }

    func begin(cleanup: Bool) {
        lock.lock()
        defer { lock.unlock() }
        precondition(!started, "Deadline.WorkScope is single-use")
        started = true
        self.cleanup = cleanup
    }

    func register(_ id: UUID) {
        lock.lock()
        operations.insert(id)
        lock.unlock()
    }

    func abandon(_ id: UUID, parentID: UUID?, label: String?, reason: Deadline.AbandonmentReason) {
        lock.lock()
        records.append(.init(operationID: id, parentID: parentID, label: label, reason: reason, isComplete: false))
        lock.unlock()
    }

    func finish(_ id: UUID) {
        lock.lock()
        operations.remove(id)
        notifyAndUnlock()
    }

    func closeRoot() -> Bool {
        lock.lock()
        rootExited = true
        let finished = operations.isEmpty
        notifyAndUnlock()
        return finished
    }

    func finishCleanup() {
        lock.lock()
        cleanup = false
        notifyAndUnlock()
    }

    func observeDrain(_ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        observers.append(continuation)
        notifyAndUnlock()
    }

    func onDrain(_ callback: @escaping @Sendable () -> Void) {
        lock.lock()
        callbacks.append(callback)
        notifyAndUnlock()
    }

    func waitForProducers() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            producerObservers.append(continuation)
            notifyAndUnlock()
        }
    }

    private func notifyAndUnlock() {
        let producersDone = rootExited && operations.isEmpty
        let drained = producersDone && !cleanup
        let producers = producersDone ? producerObservers : []
        let waiters = drained ? observers : []
        let actions = drained ? callbacks : []
        if producersDone { producerObservers.removeAll() }
        if drained {
            observers.removeAll()
            callbacks.removeAll()
        }
        lock.unlock()
        for waiter in producers + waiters { waiter.resume() }
        for action in actions { action() }
    }
}
