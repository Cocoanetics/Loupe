import Foundation
import Testing

@testable import LoupeSim

@Suite("Simulator orientation")
struct SimulatorOrientationTests {
    @Test func canonicalNames() throws {
        for value in SimulatorOrientation.allCases {
            #expect(try SimulatorOrientation(value.rawValue) == value)
            #expect(try SimulatorOrientation(value.rawValue.uppercased()) == value)
        }
    }

    @Test func rejectsBeforePreparingDevice() async {
        // This locator cannot resolve. A validation regression would attempt simctl and
        // fail with target-not-found instead of the deterministic input error.
        let driver = SimDriver(deviceLocator: "orientation-test-do-not-prepare")
        for value in ["landscape", "90", "-90", "0", "unknown", "face-up", "face-down", "", " portrait", "sideways"] {
            do {
                _ = try await driver.setOrientation(value)
                Issue.record("accepted \(value)")
            } catch {
                #expect(String(describing: error).contains("invalid orientation"))
                #expect(driver.ready.value == nil)
            }
        }
        for timeout in [Double.nan, .infinity, -.infinity, 0, -1, 301] {
            do {
                _ = try await driver.setOrientation(.portrait, timeout: timeout)
                Issue.record("accepted \(timeout)")
            } catch {
                #expect(String(describing: error).contains("timeout must be"))
                #expect(driver.ready.value == nil)
            }
        }
    }

    @Test func noSelectedAppAndRepeatedOrientation() async throws {
        for orientation in SimulatorOrientation.allCases {
            for _ in 0..<2 {
                let state = Self.state(orientation.rawValue)
                let result = try await Bridge.pollOrientation(
                    orientation, timeout: 1, clock: OrientationTestClock()
                ) { path, requested, remaining in
                    #expect(path == "/orientation")
                    #expect(requested == orientation)
                    #expect(remaining > 0 && remaining <= 1)
                    return .init(requested: requested, prior: state, observed: state)
                }
                #expect(result.observed == state)
                #expect(result.prior == state)
            }
        }
    }

    @Test func unchangedAndSquareGeometryAreValid() async throws {
        for width in [390.0, 844.0] {
            let state = Self.state("landscape-left", width: width)
            var requests = 0
            let clock = OrientationTestClock()
            let start = clock.now
            let result = try await Bridge.pollOrientation(
                .landscapeLeft, timeout: 2, clock: clock
            ) { path, requested, _ in
                #expect(path == (requests == 0 ? "/orientation" : "/state"))
                #expect(requested == (requests == 0 ? .landscapeLeft : nil))
                requests += 1
                return .init(requested: requested, prior: state, observed: state)
            }
            #expect(requests >= 3)
            #expect(start.duration(to: clock.now) >= .milliseconds(400))
            #expect(result.observed.app?.geometry.appFrame?.width == width)
            #expect(result.observed.app?.interfaceOrientation == "unknown")
        }
    }

    @Test func changingGeometryMustSettle() async throws {
        let states = [Self.state("landscape-right", width: 390), Self.state("landscape-right", width: 844)]
        var count = 0
        let clock = OrientationTestClock()
        let start = clock.now
        let result = try await Bridge.pollOrientation(.landscapeRight, timeout: 2, clock: clock) { _, requested, _ in
            let state = states[min(count, 1)]
            count += 1
            return .init(requested: requested, prior: nil, observed: state)
        }
        #expect(count >= 4)
        #expect(result.observed == states[1])
        #expect(start.duration(to: clock.now) == .milliseconds(600))
    }

    @Test func mismatchTimeoutRetainsLastReadback() async throws {
        let state = Self.state("portrait", width: 390)
        let clock = OrientationTestClock()
        let start = clock.now
        var budgets: [TimeInterval] = []
        do {
            _ = try await Bridge.pollOrientation(
                .landscapeRight, timeout: 0.25, clock: clock
            ) { _, requested, remaining in
                #expect(remaining > 0 && remaining <= 0.25)
                budgets.append(remaining)
                return .init(requested: requested, prior: state, observed: state)
            }
            Issue.record("mismatched device readback succeeded")
        } catch let error as SimulatorOrientationError {
            #expect(error.lastObserved == state)
            #expect(error.prior == state)
            #expect(error.requested == .landscapeRight)
            #expect(error.message.contains("within 0.25s"))
        }
        #expect(start.duration(to: clock.now) == .milliseconds(250))
        try #require(budgets.count == 2)
        #expect(budgets[0] == 0.25)
        #expect(abs(budgets[1] - 0.05) < 0.000001)
    }

    @Test func missingForegroundFramesResetSettling() async throws {
        let missing = Self.unavailableState(appState: 4)
        let settled = Self.state("landscape-right", width: 844)
        let states = [Self.state("landscape-right", width: 390), missing, settled]
        let clock = OrientationTestClock()
        let start = clock.now
        var count = 0
        let result = try await Bridge.pollOrientation(.landscapeRight, timeout: 2, clock: clock) { _, requested, _ in
            let state = states[min(count, 2)]
            count += 1
            return .init(requested: requested, prior: states[0], observed: state)
        }
        #expect(result.observed == settled)
        #expect(count == 5)
        #expect(start.duration(to: clock.now) == .milliseconds(800))
    }

    @Test func missingForegroundFramesTimeoutWithLastState() async throws {
        let missing = Self.unavailableState(appState: 4)
        let clock = OrientationTestClock()
        let start = clock.now
        do {
            _ = try await Bridge.pollOrientation(.landscapeRight, timeout: 1, clock: clock) { _, requested, _ in
                .init(requested: requested, prior: missing, observed: missing)
            }
            Issue.record("foreground app with missing frames bypassed settling")
        } catch let error as SimulatorOrientationError {
            #expect(error.prior == missing)
            #expect(error.lastObserved == missing)
        }
        #expect(start.duration(to: clock.now) == .seconds(1))
    }

    @Test(arguments: [0, 1, 2, 3])
    func unavailableBackgroundGeometryNeedsNoSettling(_ appState: Int) async throws {
        let state = Self.unavailableState(appState: appState)
        let clock = OrientationTestClock()
        let start = clock.now
        let result = try await Bridge.pollOrientation(.landscapeRight, timeout: 1, clock: clock) { _, requested, _ in
            .init(requested: requested, prior: state, observed: state)
        }
        #expect(result.observed == state)
        #expect(clock.now == start)
    }

    @Test func transportFailureRetainsLastReadback() async throws {
        let state = Self.state("portrait", width: 390)
        var count = 0
        do {
            _ = try await Bridge.pollOrientation(
                .portrait, timeout: 1, clock: OrientationTestClock()
            ) { _, requested, _ in
                count += 1
                if count > 1 { throw URLError(.timedOut) }
                return .init(requested: requested, prior: state, observed: state)
            }
            Issue.record("transport error succeeded")
        } catch let error as SimulatorOrientationError {
            #expect(error.lastObserved == state)
            #expect(error.prior == state)
        }
    }

    @Test func unknownReadback() async throws {
        let state = Self.state("other")
        let result = try await Bridge.pollOrientation(
            nil, timeout: 1, clock: OrientationTestClock()
        ) { path, requested, _ in
            #expect(path == "/state")
            #expect(requested == nil)
            return .init(requested: nil, prior: nil, observed: state)
        }
        #expect(result.observed.deviceOrientation == "other")
    }

    static func state(_ orientation: String, width: Double? = nil) -> SimulatorState {
        let frame = width.map { SimulatorState.Rectangle(x: 0, y: 0, width: $0, height: 844) }
        let app = frame.map {
            SimulatorState.App(bundleID: "test.app", state: 4, interfaceOrientation: "unknown",
                               geometry: .init(available: true, reason: nil, appFrame: $0, windows: [$0]))
        }
        return SimulatorState(deviceOrientation: orientation, app: app)
    }

    private static func unavailableState(appState: Int) -> SimulatorState {
        SimulatorState(deviceOrientation: "landscape-right", app: .init(
            bundleID: "test.app", state: appState, interfaceOrientation: "unknown",
            geometry: .init(available: false, reason: "frames unavailable", appFrame: nil, windows: [])))
    }
}

/// Advances only when the poller sleeps, so executor load cannot consume the test's budget.
private final class OrientationTestClock: Clock, @unchecked Sendable {
    typealias Instant = ContinuousClock.Instant
    let current = Locked(ContinuousClock.now)

    var now: Instant { current.value }
    var minimumResolution: Duration { .nanoseconds(1) }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        current.value = max(current.value, deadline)
    }
}
