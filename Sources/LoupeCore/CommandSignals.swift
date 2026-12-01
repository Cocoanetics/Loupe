import Darwin
import Foundation

/// A command owns its process signals while its task runs. Libraries do not
/// install handlers merely by launching a tool in the caller's process.
public enum CommandSignals {
    public struct Outcome<Value: Sendable>: Sendable {
        public let result: Result<Value, any Error>
        public let signal: Int32?
    }

    /// Cancel on interruption, but await cleanup before restoring the handlers.
    /// Keeping the outcome lets recording commands finalize a partial recording
    /// in their uncancelled caller, while ordinary commands report interruption.
    /// Scopes must not overlap: signal dispositions belong to the whole process.
    public static func run<Value: Sendable>(
        _ operation: sending @escaping () async throws -> Value
    ) async -> Outcome<Value> {
        guard !Task.isCancelled else {
            return Outcome(result: .failure(CancellationError()), signal: nil)
        }
        let state = State()
        let previousInterrupt = Darwin.signal(SIGINT, SIG_IGN)
        let previousTermination = Darwin.signal(SIGTERM, SIG_IGN)
        let sources = [SIGINT, SIGTERM].map { number in
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { state.receive(number) }
            source.resume()
            return source
        }
        defer {
            sources.forEach { $0.cancel() }
            Darwin.signal(SIGINT, previousInterrupt)
            Darwin.signal(SIGTERM, previousTermination)
        }

        let task = Task { try await operation() }
        state.attach { task.cancel() }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        return Outcome(result: result, signal: state.receivedSignal)
    }

    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var firstSignal: Int32?
        private var cancel: (@Sendable () -> Void)?

        var receivedSignal: Int32? { lock.withLock { firstSignal } }

        func receive(_ number: Int32) {
            let action = lock.withLock {
                if firstSignal == nil { firstSignal = number }
                return cancel
            }
            action?()
        }

        func attach(_ action: @escaping @Sendable () -> Void) {
            let interrupted = lock.withLock {
                cancel = action
                return firstSignal != nil
            }
            if interrupted { action() }
        }
    }
}
