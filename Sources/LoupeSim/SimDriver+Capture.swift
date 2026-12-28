import CoreGraphics
import Foundation
import LoupeCore

extension SimDriver {
    // MARK: - Capture

    // Simulator screenshots always cover the full framebuffer. A full-image pixel
    // (px, py) becomes screenPoints (px / scale, py / scale), with no app-window
    // origin added. Cropping changes only the output image, never layout or input.
    // Responsive window audits must resize through public native system controls
    // and record live bounds around full-display captures; see Docs/simulator-audits.md.

    public func capture(_ options: CaptureOptions) async throws -> Capture {
        try await withOperation { try await captureUnscoped(options) }
    }

    private func captureUnscoped(_ options: CaptureOptions) async throws -> Capture {
        let ready = try await ensureReady()
        var notes = ready.notes

        if options.fullPage {
            // Not an unsupported *action*: `fullPage` is documented in LoupeCore as
            // web-only, so ignoring it is the contract. Say so next to the image
            // rather than silently dropping it.
            notes.append("fullPage is web-only; captured the visible screen")
        }

        let frame: SimulatorScreenshotFrame
        if options.settle {
            let result = try await settledScreenshot(ready.device, timeout: options.settleTimeout)
            frame = result.frame
            if !result.settled {
                notes.append(
                    String(
                        format: "screen was still changing after %.1fs — the capture may contain an "
                            + "in-flight animation", options.settleTimeout))
            }
        } else {
            frame = try await rawScreenshot(ready.device)
        }

        return try capturedScreenshot(frame, options: options, ready: ready, notes: notes)
    }

    /// Selected metrics travel with the final frame, including after a fold while settling.
    func capturedScreenshot(_ frame: SimulatorScreenshotFrame, options: CaptureOptions, ready: Ready,
                            notes: [String]) throws -> Capture {
        var matched = ready
        if let display = frame.display {
            matched.scale = display.pointScale
            matched.scaleVerification = .init(verified: true, source: "devicectl+framebuffer",
                                               reason: "selected display matches framebuffer")
            matched.profilePixels = frame.pixelSize
        }
        return try capturedScreenshot(frame.png, options: options, ready: matched, notes: notes, display: frame.display)
    }

    /// Shared finalization keeps full-display capture/crop semantics testable without simctl.
    func capturedScreenshot(_ original: Data, options: CaptureOptions, ready: Ready, notes initialNotes: [String],
                            display: SimulatorDisplay? = nil)
        throws -> Capture {
        var png = original
        var notes = initialNotes
        let image = try ImageOps.decode(png)
        var verified = ready.scaleVerification.verified
        if let profile = ready.profilePixels {
            verified = (profile.width == Double(image.width) && profile.height == Double(image.height))
                || (profile.height == Double(image.width) && profile.width == Double(image.height))
        }
        if !verified {
            notes.append("backing scale is unverified for this framebuffer; use sim geometry for fresh display metrics")
        }
        var pointSize = CGSize(
            width: Double(image.width) / ready.scale,
            height: Double(image.height) / ready.scale)

        let fullPoints = Frame(x: 0, y: 0, width: pointSize.width, height: pointSize.height)
        let context = SimulatorCaptureContext(
            displayID: display?.displayId, displayUUID: display?.uniqueId, active: display?.active,
            nativePixels: display.map { Frame(x: 0, y: 0, width: $0.nativeSize[0], height: $0.nativeSize[1]) },
            framebufferPixels: Frame(x: 0, y: 0, width: Double(image.width), height: Double(image.height)),
            displayPoints: fullPoints, scale: ready.scale, scaleVerified: verified,
            scaleSource: ready.scaleVerification.source)
        var applied: CaptureCrop?
        if let region = options.regionInPoints(scale: ready.scale) {
            let cropped = try Self.crop(image, to: region, scale: ready.scale)
            png = cropped.png
            pointSize = cropped.pointSize
            applied = cropped.crop
            if cropped.clamped {
                notes.append(
                    String(
                        format: "requested region was clamped to the %.0f×%.0f pt screen",
                        Double(image.width) / ready.scale, Double(image.height) / ready.scale))
            }
            notes.append(cropped.crop.note)
        }

        return Capture(
            png: png,
            pointSize: pointSize,
            scale: ready.scale,
            target: targetDescription,
            notes: notes,
            crop: applied, simulatorContext: context)
    }

    /// A cropped screenshot and what it took to produce it.
    private struct CroppedScreenshot {
        let png: Data
        let pointSize: CGSize
        /// True when the requested region reached past the screen and was pulled
        /// back to it, which the caller turns into a capture note.
        let clamped: Bool
        /// What was kept, after clamping.
        let crop: CaptureCrop
    }

    /// Crops a decoded screenshot to a region given in *points*.
    ///
    /// `CGImage`'s own coordinate space is top-left origin, which is exactly what
    /// ``Frame`` uses, so no flip is needed here.
    private static func crop(_ image: CGImage, to region: Frame, scale: Double)
        throws -> CroppedScreenshot {
        guard !region.isEmpty else {
            throw LoupeError.failed("capture region has zero width or height")
        }
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let requested = CGRect(
            x: region.x * scale,
            y: region.y * scale,
            width: region.width * scale,
            height: region.height * scale
        ).integral
        let rect = requested.intersection(bounds)
        guard !rect.isNull, rect.width >= 1, rect.height >= 1 else {
            throw LoupeError.failed(
                String(
                    format: "region %.0f,%.0f %.0f×%.0f pt lies outside the %.0f×%.0f pt screen",
                    region.x, region.y, region.width, region.height,
                    bounds.width / scale, bounds.height / scale))
        }
        guard let cropped = image.cropping(to: rect) else {
            throw LoupeError.failed("could not crop the screenshot to the requested region")
        }
        return CroppedScreenshot(
            png: try ImageOps.encode(cropped),
            pointSize: CGSize(width: rect.width / scale, height: rect.height / scale),
            clamped: rect != requested,
            crop: CaptureCrop(
                points: Frame(
                    x: rect.minX / scale, y: rect.minY / scale,
                    width: rect.width / scale, height: rect.height / scale),
                pixels: Frame(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height)))
    }

    // MARK: - Describe

    /// The element tree, via the XCUITest bridge.
    ///
    /// `simctl` exposes no accessibility at all, and what Simulator.app forwards
    /// to macOS is flattened past usefulness — a tab bar arrives as a childless
    /// group. So Loupe ships a UI-test runner, installs it on the device and
    /// asks XCUITest, which is the only thing that sees the whole tree. See
    /// ``Bridge``.
    public func describe(_ options: DescribeOptions) async throws -> [UINode] {
        try await withOperation { try await describeViaBridge(options) }
    }
}
