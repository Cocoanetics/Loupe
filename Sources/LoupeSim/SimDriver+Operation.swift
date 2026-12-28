import Foundation
import LoupeCore

/// FIFO ownership spans awaits. Cancellation removes queued callers, and an owner
/// releases only after its work actually ends (including thrown cancellation).
actor SimulatorOperationGate {
    private var held = false
    private var waiters: [(UUID, CheckedContinuation<Void, any Error>)] = []

    func acquire() async throws {
        try Task.checkCancellation()
        if !held { held = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
        // If cancellation races a grant, the caller owns the gate and must release it.
    }

    private func cancel(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.0 == id }) else { return }
        waiters.remove(at: index).1.resume(throwing: CancellationError())
    }

    func release() {
        if waiters.isEmpty { held = false } else { waiters.removeFirst().1.resume() }
    }
}

extension SimDriver {
    final class Lease: Sendable {
        let active = Locked(true)
    }

    struct Invocation: Sendable {
        let lease: Lease
        let driver: ObjectIdentifier
        let selection: SimulatorDisplaySelection
        let expected: SimulatorCaptureContext?
    }

    @TaskLocal static var invocation: Invocation?

    var invocationSelection: SimulatorDisplaySelection {
        guard let current = Self.invocation, current.driver == ObjectIdentifier(self), current.lease.active.value else {
            return displaySelection
        }
        return current.selection
    }

    var expectedContext: SimulatorCaptureContext? {
        guard let current = Self.invocation, current.driver == ObjectIdentifier(self), current.lease.active.value else {
            return nil
        }
        return Self.invocation?.expected
    }

    /// Groups action resolution, delivery and resulting captures without changing
    /// driver defaults. Nil inherits the enclosing invocation, then configured default.
    /// Keep work sequential inside the closure; nested calls reuse its ownership.
    public func withOperation<T>(displayID: Int? = nil, expectedContext: SimulatorCaptureContext? = nil,
                                 _ body: () async throws -> T) async throws -> T {
        if let displayID, displayID <= 0 { throw LoupeError.failed("simctl display ID must be positive") }
        if let current = Self.invocation, current.driver == ObjectIdentifier(self), current.lease.active.value {
            let nested = Invocation(lease: current.lease, driver: current.driver,
                                    selection: displayID.map(SimulatorDisplaySelection.id) ?? current.selection,
                                    expected: expectedContext ?? current.expected)
            return try await Self.$invocation.withValue(nested) { try await body() }
        }
        try await operationGate.acquire()
        let lease = Lease()
        do {
            try Task.checkCancellation()
            let invocation = Invocation(lease: lease, driver: ObjectIdentifier(self),
                                        selection: displayID.map(SimulatorDisplaySelection.id) ?? displaySelection,
                                        expected: expectedContext)
            let result = try await Self.$invocation.withValue(invocation) { try await body() }
            lease.active.value = false
            await operationGate.release()
            return result
        } catch {
            lease.active.value = false
            await operationGate.release()
            throw error
        }
    }
}
