import Foundation
import LoupeCore
import LoupeSim

extension LiveSessionServer {

    /// Answer one authenticated request. Separate from the socket handling, so it
    /// can be exercised against a driver without a listener.
    func respond(to request: LiveSession.Request, on driver: any UIDriver) async throws
        -> LiveSession.Response {
        switch request.verb {
            case "ping":
                return LiveSession.Response(succeeded: true, info: driver.targetDescription)
            case "capture":
                return try await scoped(request, on: driver) { try await capture(request, on: driver) }
            case "describe":
                return try await scoped(request, on: driver) {
                    let nodes = try await driver.describe(request.describe?.options ?? .default)
                    return LiveSession.Response(succeeded: true, nodes: nodes)
                }
            case "act":
                return try await scoped(request, on: driver) { try await act(request, on: driver) }
            case "record-start":
                return try await scoped(request, on: driver) {
                    guard let record = request.record else {
                        throw LoupeError.failed("record-start needs a file")
                    }
                    try await recorder.start(
                        on: driver, url: URL(fileURLWithPath: record.url), options: record.options)
                    return LiveSession.Response(succeeded: true, info: "recording")
                }
            case "record-stop":
                let result = try await recorder.stop()
                return LiveSession.Response(
                    succeeded: true, recording: LiveSession.RecordingResultWire(result))
            case "close":
                shouldStop = true
                return LiveSession.Response(succeeded: true, info: "closing")
            default:
                throw LoupeError.failed("unknown verb '\(request.verb)'")
        }
    }

    /// Hold the simulator and one display selection for the whole request. The
    /// request's display lasts as long as the request: the session's own default is
    /// what the next one sees.
    private func scoped(
        _ request: LiveSession.Request, on driver: any UIDriver,
        _ body: () async throws -> LiveSession.Response
    ) async throws -> LiveSession.Response {
        try Loupe.validateDisplay(request.display)
        if let simulator = driver as? SimDriver {
            return try await simulator.withOperation(displayID: request.display, body)
        }
        if let display = request.display {
            throw Loupe.displayNeedsSimulator(display, target: "@\(name) (\(target))")
        }
        return try await body()
    }

    /// The session checked its own default when it opened. An override is new to it, and
    /// must not run a step that never looks at a display before being found wrong.
    private func requireDisplay(of request: LiveSession.Request, on driver: any UIDriver) async throws {
        guard request.display != nil else { return }
        try await (driver as? SimDriver)?.requireSelectedDisplay()
    }

    /// With `describe`, the tree that belongs to the picture comes along.
    private func capture(_ request: LiveSession.Request, on driver: any UIDriver) async throws
        -> LiveSession.Response {
        let options = request.capture?.options ?? .default
        guard let describe = request.describe?.options else {
            let shot = try await driver.capture(options)
            return LiveSession.Response(succeeded: true, capture: LiveSession.CaptureResultWire(shot))
        }
        let (shot, roots) = try await Loupe.observe(driver, capture: options, describe: describe)
        return LiveSession.Response(
            succeeded: true, capture: LiveSession.CaptureResultWire(shot), nodes: roots)
    }

    /// Either the single `action`, or `actions` with an optional picture afterwards.
    private func act(_ request: LiveSession.Request, on driver: any UIDriver) async throws
        -> LiveSession.Response {
        guard let steps = request.actions else {
            guard let action = request.action?.action else {
                throw LoupeError.failed("unrecognized action")
            }
            try await requireDisplay(of: request, on: driver)
            // Route through Loupe.perform so a session honors waitFor too.
            let result = try await Loupe.perform(action, on: driver)
            return LiveSession.Response(
                succeeded: true, action: LiveSession.ActionResultWire(result))
        }
        // All of them decoded before the first runs: a step this build does not
        // know must not leave the ones before it half done.
        let actions = try steps.map { step in
            guard let action = step.action else { throw LoupeError.failed("unrecognized action") }
            return action
        }
        try await requireDisplay(of: request, on: driver)
        let (results, shot) = try await Loupe.run(
            actions, on: driver, captureAfter: request.capture?.options)
        return LiveSession.Response(
            succeeded: true, capture: shot.map { LiveSession.CaptureResultWire($0) },
            actions: results.map { LiveSession.ActionResultWire($0) })
    }
}
