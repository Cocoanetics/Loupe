import Foundation

/// Run `body`, or stop waiting for it.
///
/// Deliberately not a `TaskGroup`: a group waits for every child before it
/// returns, so racing an uncancellable call against a sleep still hangs — which
/// is the exact shape of the failures this exists for. ScreenCaptureKit can
/// accept a request and never call back, and an accessibility walk of a large
/// window can outlive anyone's patience; neither notices cancellation. So the
/// loser is abandoned rather than awaited.
///
/// Abandoned is not finished: the body may still be running against the
/// target after the caller has its error. It stays listed in
/// `Deadline.WorkScope` until it really ends, and an embedder should wait for
/// that scope's completion before reusing the native resource.
///
/// Abandoning a task is a real cost, and the alternative is worse: without this
/// a `loupe capture mac:…` that hits the ScreenCaptureKit stall sits there
/// forever with no error, no output, and nothing to act on.
public enum Deadline {

    public static func run<T: Sendable>(
        seconds: Double,
        _ what: @autoclosure @Sendable () -> String,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let description = what()
        return try await execute(
            seconds: seconds,
            label: description,
            timeoutError: {
                LoupeError.failed(
                    "\(description) did not answer within \(Int(seconds))s, so nothing was read. "
                        + "The caller stopped waiting; native work may still be running. "
                        + "Use Deadline.WorkScope completion before reusing native resources: "
                        + "a retry before then may overlap it. If it repeats, the app is not answering.")
            },
            body)
    }

    /// The same, with the error built when the deadline fires rather than up
    /// front — so it can say what the body was doing at that moment.
    public static func run<T: Sendable>(
        seconds: Double,
        timeoutError: @escaping @Sendable () -> any Error,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await execute(seconds: seconds, label: nil, timeoutError: timeoutError, body)
    }

    // Internal timer seam lets lifecycle tests choose the winning boundary
    // without relying on wall-clock delays. It is inherited by work tasks.
    @TaskLocal static var timerWait: (@Sendable () async -> Void)?

    private static func execute<T: Sendable>(
        seconds: Double,
        label: String?,
        timeoutError: @escaping @Sendable () -> any Error,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        // `isFinite` as well as `> 0`: an infinite or absurd deadline would
        // otherwise overflow the nanosecond conversion and trap.
        guard seconds > 0, seconds.isFinite else { return try await body() }
        let token = WorkToken.register(label: label)
        let gate = Gate<T>(token: token)
        // Unstructured rather than detached so the body keeps the caller's
        // task-locals (the call's context and trace); it still does not inherit
        // the caller's cancellation, which is handled explicitly below.
        let work = Task {
            await $workContext.withValue(token.childContext) {
                do { gate.finishWork(.success(try await body())) } catch { gate.finishWork(.failure(error)) }
            }
        }
        let wait = timerWait
        let timer = Task.detached {
            if let wait {
                await wait()
            } else {
                let nanoseconds = (seconds * 1_000_000_000).rounded()
                try? await Task.sleep(
                    nanoseconds: nanoseconds < Double(UInt64.max) ? UInt64(nanoseconds) : .max)
            }
            guard !Task.isCancelled else { return }
            gate.stopWaiting(reason: .deadlineExceeded, error: timeoutError)
            // Abandoned, not forgotten: a body that honours cancellation stops
            // here instead of carrying on driving the target.
            work.cancel()
        }
        defer { timer.cancel() }
        // Cancelling the caller stops the wait at once and cancels the body. The
        // continuation alone never notices, so Ctrl-C would otherwise sit out the
        // whole deadline.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { gate.attach($0) }
        } onCancel: {
            gate.stopWaiting(reason: .callerCancelled, error: { CancellationError() })
            work.cancel()
            timer.cancel()
        }
    }
}

/// Carries a non-`Sendable` value across the one task boundary `Deadline.run`
/// introduces.
///
/// Justified narrowly: the value is produced by the body, crosses once, and is
/// then used only by the caller — it is never shared between the two tasks, and
/// the abandoned task cannot touch it because it never receives it. Anything
/// with wider reach should not use this.
public struct Unchecked<Value>: @unchecked Sendable {
    public let value: Value
    public init(_ value: Value) { self.value = value }
}

/// Whichever of the two tasks finishes first wins; the other's result is dropped.
///
/// Hand-rolled rather than an actor because the continuation may be attached
/// after the winner has already finished, and that ordering has to be handled
/// synchronously or the result is lost and the caller waits forever.
private final class Gate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var pending: Result<T, any Error>?
    private var done = false
    private let token: WorkToken

    init(token: WorkToken) { self.token = token }

    func attach(_ continuation: CheckedContinuation<T, any Error>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(with: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func finishWork(_ result: Result<T, any Error>) {
        lock.lock()
        let won = !done
        done = true
        lock.unlock()
        token.finish()
        if won { deliver(result) }
    }

    func stopWaiting(reason: Deadline.AbandonmentReason, error: () -> any Error) {
        lock.lock()
        guard !done else { return lock.unlock() }
        done = true
        // Serialized with body completion, and recorded before publishing the
        // verdict. Recording only touches internal state, never client code.
        token.abandon(reason)
        lock.unlock()
        deliver(.failure(error()))
    }

    private func deliver(_ result: Result<T, any Error>) {
        lock.lock()
        if let continuation {
            self.continuation = nil
            lock.unlock()
            continuation.resume(with: result)
        } else {
            pending = result
            lock.unlock()
        }
    }
}
