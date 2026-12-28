import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim

extension SimGeometryTests {
    @Test(arguments: [2.0, 3.0])
    func facadeAnnotatedCaptureUsesTheAppliedCropOrigin(_ scale: Double) async throws {
        let size = CGSize(width: 1024 * scale, height: 1366 * scale)
        let context = try #require(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let png = try ImageOps.encode(#require(context.makeImage()))
        let window = Frame(x: 420, y: 80, width: 400, height: 600)
        let wanted = UINode(id: "wanted", role: "button", frame: Frame(x: 600, y: 360, width: 40, height: 40),
                            actions: ["press"])
        let outside = UINode(id: "outside", role: "button", frame: Frame(x: 100, y: 10, width: 40, height: 40),
                             actions: ["press"])
        let driver = FacadeCaptureDriver(png: png, scale: scale, nodes: [wanted, outside])
        var options = Loupe.Options()
        options.driverFactory = { _, _ in driver }
        let target = Target(surface: .sim, locator: "fixture")
        let full = try await Loupe.annotatedCapture(target, options: options)
        #expect(full.capture.png == png)
        #expect(full.capture.crop == nil)
        let fullImage = try ImageOps.decode(full.png)
        let patch = CGRect(x: 600 * scale, y: 395 * scale, width: 40 * scale, height: 10 * scale)
        let fullPatch = try ImageOps.encode(#require(fullImage.cropping(to: patch)))
        let rawPatch = try ImageOps.encode(#require(try ImageOps.decode(png).cropping(to: patch)))
        #expect(fullPatch != rawPatch, "the compared patch must contain an actual annotation stroke")
        for capture in [CaptureOptions(region: window), CaptureOptions(
            region: Frame(x: 420 * scale, y: 80 * scale, width: 400 * scale, height: 600 * scale),
            regionUnits: .pixels), CaptureOptions(region: Frame(x: -20, y: 80, width: 840, height: 600))] {
            let cropped = try await Loupe.annotatedCapture(target, options: options, capture: capture)
            let kept = try #require(cropped.capture.crop)
            #expect(cropped.annotations.map(\.id) == ["wanted"], "off-crop elements must not get clamped badges")
            #expect(cropped.annotations.first?.frame == wanted.frame, "frames remain in screen space")
            let image = try ImageOps.decode(cropped.png)
            let localPatch = CGRect(x: (600 - kept.points.x) * scale, y: (395 - kept.points.y) * scale,
                                    width: patch.width, height: patch.height)
            #expect(try ImageOps.encode(#require(image.cropping(to: localPatch))) == fullPatch)
        }
    }
}

private struct FacadeCaptureDriver: UIDriver {
    let targetDescription = "sim:fixture"
    let png: Data
    let scale: Double
    let nodes: [UINode]

    func capture(_ options: CaptureOptions) async throws -> Capture {
        let ready = SimDriver.Ready(
            device: SimulatorDevice(udid: "fixture", name: "fixture", state: "Booted",
                                    runtime: "fixture", runtimeIdentifier: "fixture"),
            scale: scale, scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: CGSize(width: 1024 * scale, height: 1366 * scale), notes: [])
        return try SimDriver().capturedScreenshot(png, options: options, ready: ready, notes: [])
    }
    func describe(_ options: DescribeOptions) async throws -> [UINode] { nodes }
    func perform(_ action: UIAction) async throws -> ActionResult { throw LoupeError.failed("unused") }
}

extension SimGeometryTests {
    @Test(arguments: [1, 2])
    func annotationsRetryImageTreeAndConversionTogether(_ transitions: Int) async throws {
        let fixture = GeometryFixture()
        fixture.transitionsAfterDescribe.value = transitions
        let png = try SimDisplayRecordings.png(width: 2048, height: 2732)
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge, screenshot: png)
        var options = Loupe.Options()
        options.driverFactory = { _, _ in driver }
        do {
            let result = try await Loupe.annotatedCapture(Target(surface: .sim, locator: "fixture"),
                                                         options: options, capture: .init(settle: false))
            #expect(transitions == 1)
            #expect(result.capture.simulatorContext?.generation?.revision == 2)
        } catch {
            #expect(transitions == 2)
            #expect(String(describing: error).contains("capture and describe again"))
        }
        #expect(fixture.screenshotCount.value == 2)
        #expect(fixture.paths.value.filter { $0 == "/describe" }.count == 2)
    }

    @Test func expectedCaptureRejectsABAAndRawContextBeforeTouch() async throws {
        let fixture = GeometryFixture()
        let png = try SimDisplayRecordings.png(width: 2048, height: 2732)
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge, screenshot: png)
        let paired = try await driver.contextualCapture(.init(settle: false))
        let raw = try await driver.capture(.init(settle: false))
        fixture.contextGeneration.value += 2
        for context in [paired.capture.simulatorContext, raw.simulatorContext] {
            await #expect(throws: LoupeError.self) {
                try await driver.withOperation(expectedContext: context) {
                    _ = try await driver.perform(.click(x: 620, y: 380, space: .screenPoints, viaCursor: false))
                }
            }
        }
        #expect(fixture.actualTouches.value == 0)
    }
}

extension SimGeometryTests {
    @Test func observationRetryRefreshesHostOrientationBeforePairingCapture() async throws {
        let fixture = GeometryFixture()
        fixture.observeHostSelection.value = true
        fixture.rotateAfterDescribe.value = true
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge,
            screenshot: try SimDisplayRecordings.png(width: 2048, height: 2732),
            rotatedScreenshot: try SimDisplayRecordings.png(width: 2732, height: 2048))
        let observation = try await driver.contextualCapture(.init(settle: false))
        #expect(fixture.inventoryReads.value == 2)
        #expect(observation.description.geometry.displayContext.hostSelection?.currentOrientation == "rot90")
        #expect(observation.capture.simulatorContext?.framebufferPixels
                == Frame(x: 0, y: 0, width: 2732, height: 2048))
        try await driver.withOperation(expectedContext: observation.capture.simulatorContext) {
            _ = try await driver.perform(.click(x: 0.5, y: 0.5, space: .normalized, viaCursor: false))
        }
        #expect(fixture.actualTouches.value == 1)
        let generation = try #require(observation.capture.simulatorContext?.generation)
        #expect(generation.revision == UInt64(fixture.contextGeneration.value))
    }
}
