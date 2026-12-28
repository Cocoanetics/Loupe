import CoreGraphics
import Foundation
import LoupeCore

/// Identity, measured pixels and matching metrics are one observation. Geometry
/// integration can consume this without borrowing the cached main-screen scale.
struct SimulatorScreenshotFrame: Sendable {
    let png: Data
    let display: SimulatorDisplay?
    let pixelSize: CGSize

    init(png: Data, display: SimulatorDisplay?) throws {
        let image = try ImageOps.decode(png)
        if let display {
            let native = display.nativeSize
            guard (native[0] == Double(image.width) && native[1] == Double(image.height))
                    || (native[1] == Double(image.width) && native[0] == Double(image.height)) else {
                throw LoupeError.failed("display \(display.displayId) metrics do not match its screenshot")
            }
        }
        self.png = png
        self.display = display
        pixelSize = CGSize(width: image.width, height: image.height)
    }

    func matches(_ other: Self) -> Bool {
        display == other.display && pixelSize == other.pixelSize && png == other.png
    }
}

extension SimDriver {
    /// The common path still runs exactly the original screenshot command. One
    /// structured ambiguity failure enables discovery, with one recovery only.
    /// Once discovered, selection is refreshed before *every* actual screenshot.
    func rawScreenshot(_ device: SimulatorDevice, deadline: Date? = nil) async throws -> SimulatorScreenshotFrame {
        try Task.checkCancellation()
        let deadline = [deadline, Bridge.observationDeadline].compactMap { $0 }.min()
        if case .id = invocationSelection {
            return try await selectedScreenshot(device, deadline: deadline)
        }
        if needsDisplaySelection.value {
            return try await selectedScreenshot(device, deadline: deadline)
        }
        do {
            return try await screenshot(device, display: nil, deadline: deadline)
        } catch let failure as Simctl.ScreenshotFailure where failure.kind == .ambiguous {
            needsDisplaySelection.value = true
            return try await selectedScreenshot(device, deadline: deadline)
        }
    }

    private func selectedScreenshot(_ device: SimulatorDevice, deadline: Date?) async throws
        -> SimulatorScreenshotFrame {
        let inventory = try await captureIO.inventory(device.udid, remaining(deadline, maximum: 20))
        let selected = try inventory.selected(invocationSelection, device: device.udid)
        return try await screenshot(device, display: selected, deadline: deadline)
    }

    private func screenshot(_ device: SimulatorDevice, display: SimulatorDisplay?, deadline: Date?) async throws
        -> SimulatorScreenshotFrame {
        try Task.checkCancellation()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-sim-\(UUID()).png")
        defer { try? FileManager.default.removeItem(at: url) }
        var args = ["io", device.udid, "screenshot", "--type=png"]
        if let display { args.append("--display=\(display.displayId)") }
        args += ["--", url.path]
        let output = try await captureIO.run(args, remaining(deadline, maximum: 60))
        try Task.checkCancellation()
        guard output.succeeded else { throw Simctl.ScreenshotFailure(args: args, output: output) }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            throw LoupeError.failed("simctl exited 0 but wrote no screenshot for \(device.name): \(output.diagnostics)")
        }
        return try SimulatorScreenshotFrame(png: data, display: display)
    }

    private func remaining(_ deadline: Date?, maximum: Double) throws -> Double {
        let budget = deadline.map { min(maximum, $0.timeIntervalSince(captureIO.now())) } ?? maximum
        guard budget > 0 else { throw LoupeError.timeout("simulator screenshot readiness deadline expired") }
        return budget
    }

    func settledScreenshot(_ device: SimulatorDevice, timeout: Double) async throws
        -> (frame: SimulatorScreenshotFrame, settled: Bool) {
        var previous = try await rawScreenshot(device)
        guard timeout > 0 else { return (previous, false) }
        let deadline = captureIO.now().addingTimeInterval(timeout)
        while captureIO.now() < deadline {
            try await captureIO.sleep(max(0, min(0.25, deadline.timeIntervalSince(captureIO.now()))))
            try Task.checkCancellation()
            let next = try await rawScreenshot(device)
            if next.matches(previous) { return (next, true) }
            previous = next
        }
        return (previous, false)
    }

    /// Waits for the framebuffer, not for launchd.
    ///
    /// `Booted` is reported long before SpringBoard has drawn anything, and a
    /// screenshot taken in that window either fails or returns a black frame. The
    /// screenshot itself is therefore the readiness test — it is the exact
    /// capability the caller is about to use, which beats any proxy signal.
    func waitUntilResponsive(_ device: SimulatorDevice, timeout: Double = 120) async throws {
        let deadline = captureIO.now().addingTimeInterval(timeout)
        var lastError = "unknown"
        while captureIO.now() < deadline {
            try Task.checkCancellation()
            do {
                _ = try await rawScreenshot(device, deadline: deadline)
                if captureIO.now() <= deadline { return }
                break
            } catch let failure as Simctl.ScreenshotFailure where failure.kind == .transient {
                lastError = failure.localizedDescription
            }
            let remaining = deadline.timeIntervalSince(captureIO.now())
            if remaining > 0 { try await captureIO.sleep(min(1, remaining)) }
        }
        throw LoupeError.timeout(
            "\(device.name) (\(device.udid)) booted but never produced a screenshot within "
                + "\(timeout)s. Last error: \(lastError)")
    }
}
