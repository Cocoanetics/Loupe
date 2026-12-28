import Foundation
import LoupeCore
import LoupeSim

// One simulator display per invocation. The selector travels in `Loupe.Options`
// and nowhere else, so the actions of a call and the picture taken after them
// cannot disagree about the panel.
extension Loupe {

    /// Refuse anything but a positive simctl display ID. Nil means automatic.
    public static func validateDisplay(_ display: Int?) throws {
        guard let display, display <= 0 else { return }
        throw invalidDisplay("\(display)")
    }

    /// Refuse a display ID that is out of range, or that `target` cannot use.
    /// A live session counts as the target it was opened on.
    public static func validateDisplay(_ display: Int?, for target: Target) throws {
        guard let display else { return }
        try validateDisplay(display)
        guard try LiveSession.underlyingTarget(of: target).surface == .sim else {
            throw displayNeedsSimulator(display, target: target.description)
        }
    }

    /// The one message for a selector outside the simctl ID domain, on every surface.
    public static func invalidDisplay(_ text: String) -> LoupeError {
        .failed("display must be a positive integer simctl display ID, not '\(text)'")
    }

    static func displayNeedsSimulator(_ display: Int, target: String) -> LoupeError {
        .failed("display \(display) selects a simulator display, but \(target) is not a simulator — "
                + "omit --display/display")
    }

    /// The display a driver was explicitly told to use, for recording next to what it
    /// captured. Nil when it follows the lit one or its session's default.
    public static func explicitDisplay(of driver: any UIDriver) -> Int? {
        (driver as? SimDriver)?.explicitDisplayID ?? (driver as? LiveSessionDriver)?.display
    }

    // MARK: - Recording

    /// `simctl io recordVideo` is not display-selected, so filming with an explicit
    /// selection could crop by one panel and film another. Refused before any work,
    /// whether the call asked for the display or its session was opened with one.
    public static func validateRecording(_ target: Target, options: Options) throws {
        try validateDisplay(options.display)
        if let display = options.display { throw recordingRefusal(display) }
        if target.surface == .live, let display = try LiveSession.load(target.locator).display {
            throw recordingRefusal(display)
        }
    }

    /// The same rule against a driver, whose default the caller may not know.
    static func validateRecording(on driver: any UIDriver) throws {
        if let display = (driver as? SimDriver)?.explicitDisplayID { throw recordingRefusal(display) }
    }

    public static func recordingRefusal(_ display: Int) -> LoupeError {
        SimDriver.recordingRefusal(display)
    }

    // MARK: - Compound calls

    /// Run `actions`, then capture if asked. A session gets both in one request, so
    /// nothing another client sends can come between the action and its picture.
    static func run(
        _ actions: [UIAction], on driver: any UIDriver, captureAfter: CaptureOptions?
    ) async throws -> (results: [ActionResult], capture: Capture?) {
        if let session = driver as? LiveSessionDriver, !actions.isEmpty,
            actions.count > 1 || captureAfter != nil {
            return try await session.act(actions, captureAfter: captureAfter)
        }
        var results: [ActionResult] = []
        for action in actions {
            results.append(try await perform(action, on: driver))
        }
        var shot: Capture?
        if let captureAfter { shot = try await driver.capture(captureAfter) }
        return (results, shot)
    }

    /// ``run(_:on:captureAfter:)`` where the picture is the point.
    static func capture(
        after actions: [UIAction], on driver: any UIDriver, options: CaptureOptions
    ) async throws -> Capture {
        guard let shot = try await run(actions, on: driver, captureAfter: options).capture else {
            throw LoupeError.failed("no capture produced")
        }
        return shot
    }

    /// A picture and the tree that belongs to it, from one selection.
    static func observe(
        _ driver: any UIDriver, capture: CaptureOptions, describe: DescribeOptions
    ) async throws -> (capture: Capture, roots: [UINode]) {
        if let simulator = driver as? SimDriver {
            let observation = try await simulator.contextualCapture(capture, describe: describe)
            return (observation.capture, observation.description.roots)
        }
        if let session = driver as? LiveSessionDriver {
            return try await session.capture(capture, describing: describe)
        }
        let shot = try await driver.capture(capture)
        return (shot, try await driver.describe(describe))
    }
}
