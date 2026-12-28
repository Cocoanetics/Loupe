import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("Simulator compound operation scope")
struct SimOperationTests {
    actor Signal {
        var signalled = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func wait() async {
            if signalled { return }
            await withCheckedContinuation { waiters.append($0) }
        }
        func signal() {
            signalled = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    @Test func overrideIsImmutableAndCompoundCallsSerialize() async throws {
        let driver = SimDriver()
        let entered = Signal()
        let resume = Signal()
        let events = Locked<[String]>([])
        let first = Task {
            try await driver.withOperation(displayID: 3) {
                events.withLock { $0.append("override-start") }
                await entered.signal()
                await resume.wait()
                if case .id(3) = driver.invocationSelection {} else { Issue.record("override lost") }
                try await driver.withOperation {
                    if case .id(3) = driver.invocationSelection {} else { Issue.record("nested override lost") }
                }
                events.withLock { $0.append("override-end") }
            }
        }
        await entered.wait()
        let second = Task {
            try await driver.withOperation {
                if case .automatic = driver.invocationSelection {} else { Issue.record("override leaked") }
                events.withLock { $0.append("default") }
            }
        }
        await resume.signal()
        try await first.value
        try await second.value
        #expect(events.value == ["override-start", "override-end", "default"])
    }

    @Test func cancelledOwnerReleasesAndCancelledWaiterDoesNoWork() async throws {
        let driver = SimDriver()
        let entered = Signal()
        let owner = Task {
            try await driver.withOperation(displayID: 1) {
                await entered.signal()
                try await Task.sleep(for: .seconds(60))
            }
        }
        await entered.wait()
        let waiter = Task {
            try await driver.withOperation(displayID: 3) { Issue.record("cancelled waiter ran") }
        }
        waiter.cancel()
        owner.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        await #expect(throws: CancellationError.self) { try await owner.value }
        try await driver.withOperation {
            if case .automatic = driver.invocationSelection {} else { Issue.record("cancelled override leaked") }
        }
    }

    @Test func captureOverrideDoesNotChangeConfiguredDefault() async throws {
        let images = try [1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2853, height: 2007)]
        let fixture = try SimScreenshotFixture(recordings: ["open"], images: images)
        let driver = fixture.driver(selection: .id(1))
        driver.ready.value = .init(device: SimDisplayRecordings.device, scale: 2,
            scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: nil, notes: [])
        let override = try await driver.withOperation(displayID: 3) {
            try await driver.capture(.init(settle: false))
        }
        let normal = try await driver.capture(.init(settle: false))
        #expect(override.simulatorContext?.displayID == 3)
        #expect(normal.simulatorContext?.displayID == 1)
        #expect(fixture.state.value.commands.count == 2)
        #expect(driver.liveBridge.value == nil)
    }

    @Test func invalidSelectorIsRejectedBeforeWork() async {
        let driver = SimDriver()
        await #expect(throws: LoupeError.self) {
            try await driver.withOperation(displayID: 0) { Issue.record("invalid selector ran") }
        }
    }
}

extension SimOperationTests {
    @Test func enclosingDriverLeaseSurvivesAnotherDriverScope() async throws {
        let images = try [1: SimDisplayRecordings.png()]
        let fixture = try SimScreenshotFixture(images: images)
        let first = fixture.driver()
        let second = SimDriver()
        first.ready.value = .init(device: SimDisplayRecordings.device, scale: 3,
            scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: nil, notes: [])
        let expected = try await first.capture(.init(settle: false)).simulatorContext
        try await Deadline.run(seconds: 2, "A to B to A nesting") {
            try await first.withOperation(displayID: 1, expectedContext: expected) {
                try await second.withOperation(displayID: 3) {
                    let capture = try await first.capture(.init(settle: false))
                    #expect(capture.simulatorContext?.displayID == 1)
                    #expect(first.expectedContext == expected)
                    if case .id(3) = second.invocationSelection {} else { Issue.record("second override lost") }
                }
                #expect(first.expectedContext == expected)
            }
        }
        try await first.withOperation {
            #expect(first.expectedContext == nil)
            if case .automatic = first.invocationSelection {} else { Issue.record("first override leaked") }
        }
        try await second.withOperation {
            if case .automatic = second.invocationSelection {} else { Issue.record("second override leaked") }
        }
    }
}
