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

    @TaskLocal static var invocations: [Invocation] = []

    private var currentInvocation: Invocation? {
        Self.invocations.last { $0.driver == ObjectIdentifier(self) && $0.lease.active.value }
    }

    var invocationSelection: SimulatorDisplaySelection {
        guard let current = currentInvocation else {
            return displaySelection
        }
        return current.selection
    }

    /// The display this invocation, or else the driver's default, names. Nil when automatic.
    public var explicitDisplayID: Int? {
        guard case .id(let identifier) = invocationSelection else { return nil }
        return identifier
    }

    /// Fail when the display this invocation names does not exist. Pictures and input
    /// find out by themselves; launching an app or opening a link never looks.
    /// An automatic selection asks nothing.
    public func requireSelectedDisplay() async throws {
        guard case .id = invocationSelection else { return }
        let device = try await ensureReady().device
        _ = try await captureIO.inventory(device.udid, 20).selected(invocationSelection, device: device.udid)
    }

    var expectedContext: SimulatorCaptureContext? {
        guard let current = currentInvocation else {
            return nil
        }
        return current.expected
    }

    /// Groups action resolution, delivery and resulting captures without changing
    /// driver defaults. Nil inherits the enclosing invocation, then configured default.
    /// Keep work sequential inside the closure; nested calls reuse its ownership.
    public func withOperation<T>(displayID: Int? = nil, expectedContext: SimulatorCaptureContext? = nil,
                                 _ body: () async throws -> T) async throws -> T {
        if let displayID, displayID <= 0 { throw LoupeError.failed("simctl display ID must be positive") }
        if let current = currentInvocation {
            let nested = Invocation(lease: current.lease, driver: current.driver,
                                    selection: displayID.map(SimulatorDisplaySelection.id) ?? current.selection,
                                    expected: expectedContext ?? current.expected)
            return try await Self.$invocations.withValue(Self.invocations + [nested]) { try await body() }
        }
        try await operationGate.acquire()
        let lease = Lease()
        do {
            try Task.checkCancellation()
            let invocation = Invocation(lease: lease, driver: ObjectIdentifier(self),
                                        selection: displayID.map(SimulatorDisplaySelection.id) ?? displaySelection,
                                        expected: expectedContext)
            let result = try await Self.$invocations.withValue(Self.invocations + [invocation]) { try await body() }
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
