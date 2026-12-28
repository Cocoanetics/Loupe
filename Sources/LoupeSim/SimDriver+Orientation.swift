import Foundation
import LoupeCore

extension SimDriver {
    /// Read device orientation and any selected app observations without activating that app.
    public func orientation(timeout: TimeInterval = 10) async throws -> SimulatorOrientationResult {
        return try await withOperation {
            try Self.validateOrientationTimeout(timeout)
            let bridge = try await bridge()
            return try await bridge.orientation(nil, timeout: timeout)
        }
    }

    public func setOrientation(
        _ orientation: SimulatorOrientation, timeout: TimeInterval = 10
    ) async throws -> SimulatorOrientationResult {
        return try await withOperation {
            try Self.validateOrientationTimeout(timeout)
            let bridge = try await bridge()
            return try await bridge.orientation(orientation, timeout: timeout)
        }
    }

    /// Validate strings before preparing, booting, or otherwise touching a device.
    public func setOrientation(
        _ value: String, timeout: TimeInterval = 10
    ) async throws -> SimulatorOrientationResult {
        return try await withOperation {
            let orientation = try SimulatorOrientation(value)
            return try await setOrientation(orientation, timeout: timeout)
        }
    }

    public static func validateOrientationTimeout(_ timeout: TimeInterval) throws {
        guard timeout.isFinite, timeout > 0, timeout <= 300 else {
            throw LoupeError.failed("orientation timeout must be finite, greater than 0 and at most 300 seconds")
        }
    }
}

extension Bridge {
    func orientation(
        _ requested: SimulatorOrientation?, timeout: TimeInterval
    ) async throws -> SimulatorOrientationResult {
        try await Self.pollOrientation(requested, timeout: timeout) { path, orientation, remaining in
            let reply = try await send(
                path, body: orientation.map { ["orientation": $0.rawValue] } ?? [:],
                timeout: remaining)
            return try JSONDecoder().decode(
                SimulatorOrientationResult.self, from: JSONSerialization.data(withJSONObject: reply))
        }
    }

    /// The same poller is exercised with deterministic readbacks in host tests.
    static func pollOrientation(
        _ requested: SimulatorOrientation?, timeout: TimeInterval,
        request: (String, SimulatorOrientation?, TimeInterval) async throws -> SimulatorOrientationResult
    ) async throws -> SimulatorOrientationResult {
        try await pollOrientation(requested, timeout: timeout, clock: ContinuousClock(), request: request)
    }

    static func pollOrientation<Timing: Clock>(
        _ requested: SimulatorOrientation?, timeout: TimeInterval, clock: Timing,
        request: (String, SimulatorOrientation?, TimeInterval) async throws -> SimulatorOrientationResult
    ) async throws -> SimulatorOrientationResult where Timing.Duration == Duration {
        try SimDriver.validateOrientationTimeout(timeout)
        let deadline = clock.now.advanced(by: .seconds(timeout))
        var prior: SimulatorState?
        var last: SimulatorState?
        var stableSince: Timing.Instant?
        do {
            var first = true
            while clock.now < deadline {
                try Task.checkCancellation()
                let remaining = clock.now.duration(to: deadline).timeInterval
                let reply = try await request(first && requested != nil ? "/orientation" : "/state",
                                              first ? requested : nil, remaining)
                if first { prior = reply.prior }
                first = false
                let observed = reply.observed
                defer { last = observed }
                guard let requested else {
                    return SimulatorOrientationResult(requested: nil, prior: nil, observed: observed)
                }
                if observed.deviceOrientation == requested.rawValue {
                    // Foreground apps can temporarily lack frames during a layout transition.
                    // Only an absent/background app permits completion without stable geometry.
                    let geometryAvailable = observed.app?.geometry.available == true
                    if !geometryAvailable, observed.app?.isForeground != true {
                        return SimulatorOrientationResult(requested: requested, prior: prior, observed: observed)
                    }
                    if geometryAvailable, observed == last {
                        if let stableSince, stableSince.duration(to: clock.now) >= .milliseconds(400) {
                            return SimulatorOrientationResult(requested: requested, prior: prior, observed: observed)
                        }
                    } else {
                        stableSince = geometryAvailable ? clock.now : nil
                    }
                } else {
                    stableSince = nil
                }
                let delay = min(Duration.milliseconds(200), clock.now.duration(to: deadline))
                if delay > .zero { try await clock.sleep(until: clock.now.advanced(by: delay), tolerance: nil) }
            }
            throw LoupeError.timeout("orientation readback did not settle within \(timeout)s")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SimulatorOrientationError(
                message: "\(error)", requested: requested, prior: prior, lastObserved: last)
        }
    }
}

private extension Duration {
    var timeInterval: TimeInterval {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
