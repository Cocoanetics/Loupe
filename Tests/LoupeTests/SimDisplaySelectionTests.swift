import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("Simulator display selection", .serialized)
struct SimDisplaySelectionTests {
    @Test(arguments: [("closed", 1), ("open", 3), ("half-open", 3)])
    func recordedPosturesUseActiveDisplay(_ name: String, _ expected: Int) throws {
        let inventory = try SimDisplayRecordings.inventory(name)
        #expect(try inventory.selected(.automatic, device: "fixture").displayId == expected)
        // Both backlights are on in the actual recordings. Active is decisive.
        #expect(inventory.displays.count == 2)
    }

    @Test(arguments: [(20.0, "15"), (15.0, "15"), (2.5, "3"), (0.5, "1")])
    func displayQueryTimeoutUsesIntegralCLISeconds(_ budget: Double, _ expected: String) throws {
        let args = Simctl.displayQueryArguments("fixture", output: URL(fileURLWithPath: "/tmp/displays.json"),
                                                timeout: budget)
        let index = try #require(args.firstIndex(of: "--timeout"))
        #expect(args[index + 1] == expected)
    }

    @Test func explicitSelectionAndUnknownDisplayListsAvailableIDs() throws {
        let inventory = try SimDisplayRecordings.inventory("open")
        #expect(try inventory.selected(.id(1), device: "fixture").displayId == 1)
        #expect(try inventory.selected(.id(3), device: "fixture").displayId == 3)
        do {
            _ = try inventory.selected(.id(99), device: "fixture")
            Issue.record("unknown ID accepted")
        } catch {
            #expect(error.localizedDescription.contains("available IDs: 1, 3"))
        }
    }

    @Test func unorderedNoncontiguousIDsAndMalformedState() throws {
        let original = try SimDisplayRecordings.data("closed")
        var root = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var result = try #require(root["result"] as? [String: Any])
        var entries = try #require(result["displays"] as? [[String: Any]])
        entries[0]["displayId"] = 41
        entries[1]["displayId"] = 9
        result["displays"] = entries.reversed().map { $0 }
        root["result"] = result
        let unordered = try SimulatorDisplayInventory(data: JSONSerialization.data(withJSONObject: root))
        #expect(try unordered.selected(.automatic, device: "fixture").displayId == 41)
        for state in ["unknown", NSNull()] as [Any] {
            entries[0]["active"] = state
            result["displays"] = entries
            root["result"] = result
            let data = try JSONSerialization.data(withJSONObject: root)
            #expect(throws: (any Error).self) { try SimulatorDisplayInventory(data: data) }
        }
        for active in [true, false] {
            entries[0]["active"] = active
            entries[1]["active"] = active
            result["displays"] = entries
            root["result"] = result
            let invalid = try SimulatorDisplayInventory(data: JSONSerialization.data(withJSONObject: root))
            #expect(throws: (any Error).self) { try invalid.selected(.automatic, device: "fixture") }
        }
    }

    @Test func postureChangesOnSameDriver() async throws {
        let images = try [1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2853, height: 2007)]
        let fixture = try SimScreenshotFixture(recordings: ["closed", "open", "half-open"],
                                               failures: [SimDisplayRecordings.ambiguous], images: images)
        let driver = fixture.driver()
        let first = try await driver.rawScreenshot(SimDisplayRecordings.device)
        let next = try await driver.rawScreenshot(SimDisplayRecordings.device)
        let half = try await driver.rawScreenshot(SimDisplayRecordings.device)
        #expect(first.display?.displayId == 1)
        #expect(next.display?.displayId == 3)
        #expect(half.display?.displayId == 3)
        #expect(fixture.state.value.queries == 3)
        #expect(fixture.state.value.commands.count == 4)
    }

    @Test func foldDuringSettlingReturnsFinalIdentityAndGeometry() async throws {
        let images = try [1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2853, height: 2007)]
        let fixture = try SimScreenshotFixture(recordings: ["closed", "open", "open"], images: images)
        let driver = fixture.driver()
        driver.needsDisplaySelection.value = true
        let result = try await driver.settledScreenshot(SimDisplayRecordings.device, timeout: 2)
        #expect(result.settled)
        #expect(result.frame.display?.displayId == 3)
        #expect(result.frame.pixelSize.width == 2853)
        #expect(result.frame.pixelSize.height == 2007)
        #expect(fixture.state.value.queries == 3)
        let ready = SimDriver.Ready(device: SimDisplayRecordings.device, scale: 7,
                                    scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
                                    profilePixels: nil, notes: [])
        let capture = try driver.capturedScreenshot(result.frame, options: .init(), ready: ready, notes: [])
        #expect(capture.scale == 3)
        #expect(capture.pointSize.width == 951)
        #expect(capture.pointSize.height == 669)
    }

    @Test func preparationAndReadinessUseSelectedFrameMetrics() async throws {
        let images = try [1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2853, height: 2007)]
        let fixture = try SimScreenshotFixture(recordings: ["open", "closed"],
                                               failures: [SimDisplayRecordings.ambiguous], images: images)
        let driver = fixture.driver()
        var notes: [String] = []
        let scale = try await driver.resolveScale(for: SimDisplayRecordings.device, notes: &notes)
        #expect(scale.value == 3)
        #expect(scale.profilePixels?.width == 2853)
        try await driver.waitUntilResponsive(SimDisplayRecordings.device)
        #expect(fixture.state.value.queries == 2)
        #expect(fixture.state.value.commands[1].contains("--display=3"))
        #expect(fixture.state.value.commands[2].contains("--display=1"))
    }

    @Test func frameIdentityAndGeometryPreventFalseSettling() throws {
        let png = try SimDisplayRecordings.png()
        let display = try SimDisplayRecordings.inventory("closed").selected(.automatic, device: "fixture")
        let frame = try SimulatorScreenshotFrame(png: png, display: display)
        let otherID = SimulatorDisplay(displayId: 99, uniqueId: display.uniqueId, active: display.active,
                                       nativeSize: display.nativeSize, pointScale: display.pointScale,
                                       currentOrientation: display.currentOrientation)
        let other = try SimulatorScreenshotFrame(png: png, display: otherID)
        #expect(!frame.matches(other))
        let metrics = SimulatorDisplay(displayId: display.displayId, uniqueId: display.uniqueId, active: true,
                                       nativeSize: display.nativeSize, pointScale: 2, currentOrientation: "rot90")
        #expect(try !frame.matches(SimulatorScreenshotFrame(png: png, display: metrics)))
    }

    @Test func singleDisplayCommandCountUnchanged() async throws {
        let fixture = try SimScreenshotFixture(images: [1: SimDisplayRecordings.png()])
        let driver = fixture.driver()
        _ = try await driver.rawScreenshot(SimDisplayRecordings.device)
        _ = try await driver.rawScreenshot(SimDisplayRecordings.device)
        #expect(fixture.state.value.queries == 0)
        #expect(fixture.state.value.commands.count == 2)
        for args in fixture.state.value.commands {
            #expect(Array(args.dropLast()) == ["io", "fixture", "screenshot", "--type=png", "--"])
        }
    }

    @Test func explicitIDIsValidatedBeforeScreenshotAndAmbiguityRecoveryIsBounded() async throws {
        let unknown = try SimScreenshotFixture(images: [:])
        await #expect(throws: (any Error).self) {
            try await unknown.driver(selection: .id(99)).rawScreenshot(SimDisplayRecordings.device)
        }
        #expect(unknown.state.value.commands.isEmpty)
        let bounded = try SimScreenshotFixture(failures: Array(repeating: SimDisplayRecordings.ambiguous, count: 3),
                                               images: [:])
        await #expect(throws: (any Error).self) {
            try await bounded.driver().rawScreenshot(SimDisplayRecordings.device)
        }
        #expect(bounded.state.value.commands.count == 2)
        #expect(bounded.state.value.queries == 1)
        #expect(bounded.state.value.sleeps.isEmpty)
    }
}
