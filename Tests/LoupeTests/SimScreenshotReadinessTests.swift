import Foundation
import Testing

@testable import LoupeSim

@Suite("Simulator screenshot readiness", .serialized)
struct SimScreenshotReadinessTests {
    @Test func permanentScreenshotFailureDoesNotSleep() async throws {
        try await assertFailsImmediately(Simctl.Output(
            status: 22, out: "", err: "(domain=NSPOSIXErrorDomain, code=22): Invalid argument"))
    }

    @Test func unknownFailureFailsImmediately() async throws {
        try await assertFailsImmediately(Simctl.Output(status: 1, out: "", err: "unknown failure"))
    }

    private func assertFailsImmediately(_ failure: Simctl.Output) async throws {
        let fixture = try SimScreenshotFixture(failures: [failure], images: [:])
        await #expect(throws: (any Error).self) {
            try await fixture.driver().waitUntilResponsive(SimDisplayRecordings.device)
        }
        #expect(fixture.state.value.commands.count == 1)
        #expect(fixture.state.value.sleeps.isEmpty)
    }

    @Test func transientReadinessRecovers() async throws {
        let fixture = try SimScreenshotFixture(failures: [SimDisplayRecordings.transient],
                                               images: [1: SimDisplayRecordings.png()])
        try await fixture.driver().waitUntilResponsive(SimDisplayRecordings.device)
        #expect(fixture.state.value.commands.count == 2)
        #expect(fixture.state.value.sleeps == [1])
    }

    @Test func readinessDeadline() async throws {
        let fixture = try SimScreenshotFixture(failures: Array(repeating: SimDisplayRecordings.transient, count: 8),
                                               images: [:])
        await #expect(throws: (any Error).self) {
            try await fixture.driver().waitUntilResponsive(SimDisplayRecordings.device, timeout: 2.5)
        }
        #expect(fixture.state.value.commands.count == 3)
        #expect(fixture.state.value.sleeps == [1, 1, 0.5])
        #expect(fixture.state.value.budgets == [2.5, 1.5, 0.5])
    }

    @Test func cancellationPropagates() async throws {
        let calls = Locked(0)
        var captureIO = SimulatorCaptureIO.live
        captureIO.run = { _, _ in
            calls.withLock { $0 += 1 }
            throw CancellationError()
        }
        captureIO.sleep = { _ in Issue.record("slept after cancellation") }
        let driver = SimDriver(captureIO: captureIO)
        await #expect(throws: CancellationError.self) {
            try await driver.waitUntilResponsive(SimDisplayRecordings.device)
        }
        #expect(calls.value == 1)
    }

    @Test func cancellationDuringSleepPropagates() async throws {
        var captureIO = SimulatorCaptureIO.live
        captureIO.run = { _, _ in SimDisplayRecordings.transient }
        captureIO.sleep = { _ in throw CancellationError() }
        let driver = SimDriver(captureIO: captureIO)
        await #expect(throws: CancellationError.self) {
            try await driver.waitUntilResponsive(SimDisplayRecordings.device)
        }
    }
}
