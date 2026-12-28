import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("Simulator full framebuffer capture")
struct SimCaptureGeometryTests {
    @Test(arguments: [2.0, 3.0])
    func fullCaptureCropAndAnnotationsStayInScreenSpace(_ scale: Double) throws {
        let driver = SimDriver()
        let size = CGSize(width: 1024 * scale, height: 1366 * scale)
        let context = try #require(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let png = try ImageOps.encode(#require(context.makeImage()))
        let ready = SimDriver.Ready(
            device: SimulatorDevice(udid: "fixture", name: "iPad", state: "Booted",
                                    runtime: "iOS", runtimeIdentifier: "fixture"),
            scale: scale, scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: size, notes: [])
        let full = try driver.capturedScreenshot(png, options: .init(), ready: ready, notes: [])
        #expect(full.png == png)
        #expect(full.pointSize == CGSize(width: 1024, height: 1366))
        #expect(full.crop == nil)
        // This is the app's nonzero-origin frame, not the display origin.
        let window = Frame(x: 420, y: 80, width: 400, height: 600)
        let cropped = try driver.capturedScreenshot(png, options: .init(region: window), ready: ready, notes: [])
        #expect(cropped.crop?.points == window)
        #expect(cropped.crop?.pixels.x == 420 * scale)
        #expect(cropped.pointSize == CGSize(width: 400, height: 600))
        let pixelCrop = try driver.capturedScreenshot(
            png, options: .init(region: cropped.crop?.pixels, regionUnits: .pixels), ready: ready, notes: [])
        #expect(pixelCrop.png == cropped.png)
        let annotation = Annotation(number: 1, id: "control", role: "button", label: "Target",
                                    frame: Frame(x: 600, y: 360, width: 40, height: 40))
        let fullAnnotated = try ImageOps.decode(ImageOps.annotate(
            full.png, annotations: [annotation], scale: scale))
        let cropAnnotated = try ImageOps.decode(ImageOps.annotate(
            cropped.png, annotations: [annotation], scale: scale, origin: cropped.crop?.points))
        // Compare a patch crossing the annotated control's lower border. On the
        // crop it lies at window-relative (180,280), on the full image at (600,360).
        let fullPatch = try #require(fullAnnotated.cropping(to: CGRect(
            x: 600 * scale, y: 395 * scale, width: 40 * scale, height: 10 * scale)))
        let cropPatch = try #require(cropAnnotated.cropping(to: CGRect(
            x: 180 * scale, y: 315 * scale, width: 40 * scale, height: 10 * scale)))
        #expect(try ImageOps.encode(fullPatch) == ImageOps.encode(cropPatch))
        let fullAgain = try driver.capturedScreenshot(png, options: .init(), ready: ready, notes: [])
        #expect(fullAgain.png == full.png)
        #expect(fullAgain.crop == nil)
    }
}

extension SimCaptureGeometryTests {
    @Test(arguments: [RegionUnits.points, .pixels])
    func foldDuringSettlingRetainsUncroppedFinalContext(_ units: RegionUnits) async throws {
        let images = try [1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2853, height: 2007)]
        let fixture = try SimScreenshotFixture(recordings: ["closed", "open", "half-open"], images: images)
        let driver = fixture.driver()
        driver.needsDisplaySelection.value = true
        driver.ready.value = .init(device: SimDisplayRecordings.device, scale: 2,
            scaleVerification: .init(verified: true, source: "old", reason: "old"), profilePixels: nil, notes: [])
        let region = units == .points ? Frame(x: 10, y: 20, width: 100, height: 80)
            : Frame(x: 30, y: 60, width: 300, height: 240)
        let shot = try await driver.capture(.init(region: region, regionUnits: units, settle: true, settleTimeout: 2))
        let context = try #require(shot.simulatorContext)
        #expect(context.displayID == 3)
        #expect(context.framebufferPixels == Frame(x: 0, y: 0, width: 2853, height: 2007))
        #expect(context.nativePixels == Frame(x: 0, y: 0, width: 2007, height: 2853))
        #expect(context.displayPoints == Frame(x: 0, y: 0, width: 951, height: 669))
        #expect(context.scale == 3 && context.scaleVerified)
        #expect(context.generation == nil)
        #expect(shot.pointSize == CGSize(width: 100, height: 80))
        #expect(shot.crop?.points == Frame(x: 10, y: 20, width: 100, height: 80))
        #expect(driver.liveBridge.value == nil)
        let data = try JSONEncoder().encode(context)
        #expect(try JSONDecoder().decode(SimulatorCaptureContext.self, from: data) == context)
    }

    @Test func inactivePanelRawCaptureHasNoInteractiveGeneration() async throws {
        let fixture = try SimScreenshotFixture(recordings: ["open"], images: [1: SimDisplayRecordings.png()])
        let driver = fixture.driver(selection: .id(1))
        driver.ready.value = .init(device: SimDisplayRecordings.device, scale: 3,
            scaleVerification: .init(verified: true, source: "old", reason: "old"), profilePixels: nil, notes: [])
        let shot = try await driver.capture(.init(settle: false))
        #expect(shot.simulatorContext?.active == false)
        #expect(shot.simulatorContext?.generation == nil)
        #expect(driver.liveBridge.value == nil)
    }
}
