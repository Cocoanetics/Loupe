import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim
@testable import LoupeXCUI

@Suite("Display selection through the facade")
struct DisplayFacadeTests {
    private let target = Target(surface: .sim, locator: "fixture")
    private let still = CaptureOptions(settle: false)

    @Test func everyScreenshotOfACallUsesItsDisplay() async throws {
        let harness = try DisplayHarness()
        let shot = try await Loupe.capture(target, options: harness.options(display: 3), capture: still)
        #expect(shot.simulatorContext?.displayID == 3)
        #expect(shot.simulatorContext?.active == false, "an unlit panel can still be photographed")
        let (_, after) = try await Loupe.act(
            target, actions: [.settle(timeout: 0), .settle(timeout: 0)],
            options: harness.options(display: 3), captureAfter: still)
        #expect(after?.simulatorContext?.displayID == 3)
        #expect(harness.displays == [3, 3, 3, 3])
        #expect(harness.requested.value == [3, 3])
    }

    @Test func omittedDisplayRunsTheOriginalCommands() async throws {
        let harness = try DisplayHarness()
        _ = try await Loupe.act(
            target, actions: [.settle(timeout: 0)], options: harness.options(), captureAfter: still)
        #expect(harness.displays == [nil, nil])
        #expect(harness.fixture.state.value.queries == 0)
        #expect(harness.requested.value == [nil])
    }

    @Test func unknownDisplayNamesTheSimulatorAndItsDisplays() async throws {
        let harness = try DisplayHarness()
        let message = await failure {
            _ = try await Loupe.capture(target, options: harness.options(display: 99), capture: still)
        }
        #expect(message == "simulator fixture has no display 99; available IDs: 1, 3")
        #expect(harness.displays.isEmpty)
        let waiting = await failure {
            _ = try await Loupe.act(
                target, actions: [.waitFor(nodes: ["Save"], failIf: [], gone: false, timeout: 0)],
                options: harness.options(display: 99))
        }
        #expect(waiting?.contains("available IDs: 1, 3") == true, "a wait must not just say it never appeared")
    }

    @Test(arguments: ["mac:Finder", "web:https://example.com"])
    func otherSurfacesRefuseADisplayBeforeADriverExists(_ text: String) async throws {
        let harness = try DisplayHarness()
        let target = try Target.parse(text)
        let message = await failure { _ = try await Loupe.capture(target, options: harness.options(display: 3)) }
        #expect(message?.contains("display 3 selects a simulator display") == true)
        #expect(message?.contains("\(text) is not a simulator") == true)
        for display in [0, -1] {
            let message = await failure {
                _ = try await Loupe.capture(self.target, options: harness.options(display: display))
            }
            #expect(message?.contains("positive integer") == true)
        }
        #expect(harness.requested.value.isEmpty)
    }

    @Test(arguments: [1, 3])
    func aMultiDisplayDeviceRefusesEverythingButPictures(_ display: Int) async throws {
        let harness = try DisplayHarness()
        let options = harness.options(display: display)
        let messages = [
            await failure { _ = try await Loupe.describe(target, options: options) },
            await failure { _ = try await Loupe.annotatedCapture(target, options: options) },
            await failure { _ = try await Loupe.elementAt(target, x: 1, y: 1, options: options) },
            await failure {
                _ = try await Loupe.act(
                    target, actions: [.press(node: "Save")], options: options, captureAfter: .default)
            }
        ]
        for message in messages {
            #expect(message?.contains("unverified selected display \(display)") == true, "\(message ?? "succeeded")")
        }
        #expect(harness.displays.isEmpty)
        #expect(harness.drivers.value.allSatisfy { $0.liveBridge.value == nil }, "nothing may reach a runner")
    }

    @Test func recordingWithADisplayIsRefusedBeforeAnyWork() async throws {
        let harness = try DisplayHarness()
        let url = URL(fileURLWithPath: "/tmp/never-\(UUID()).mov")
        let region = RecordRegion.frame(Frame(x: 0, y: 0, width: 10, height: 10))
        let requested = await failure {
            _ = try await Loupe.record(
                target, to: url, options: harness.options(display: 3), region: region, stop: .after(0))
        }
        #expect(requested?.contains("recording cannot select simulator display 3") == true)
        #expect(harness.requested.value.isEmpty)

        // A driver whose own default is explicit, as in a session: before the crop's picture.
        let inherited = await failure {
            _ = try await Loupe.recordSession(on: harness.driver(selection: .id(3)), Loupe.Session(
                url: url, record: .default, region: region, actions: [], stop: .after(0)))
        }
        #expect(inherited?.contains("recording cannot select simulator display 3") == true)
        #expect(harness.fixture.state.value.queries == 0)
        #expect(harness.displays.isEmpty)
    }

    struct ScriptCase: Sendable {
        /// `--display`, for every app the script opens.
        var requested: Int?
        /// Remembered along with the default target, for that one alone.
        var remembered: Int?
        /// What the default target and another one get.
        var expected: [Int?]
    }

    @Test(arguments: [
        ScriptCase(requested: 3, expected: [3, 3]), ScriptCase(remembered: 3, expected: [3, nil]),
        ScriptCase(requested: 1, remembered: 3, expected: [1, 1]), ScriptCase(expected: [nil, nil])
    ])
    func scriptScreenshotsUseTheDisplay(_ test: ScriptCase) async throws {
        let harness = try DisplayHarness()
        let source = """
            import XCUIAutomation
            XCUIApplication().screenshot().attach(named: "default")
            XCUIApplication(target: "sim:other").screenshot().attach(named: "other")
            """
        var runner = ScriptRunner(
            options: .init(display: test.requested), defaultTarget: target,
            defaultTargetDisplay: test.remembered)
        runner.driverFactory = { _, options in
            harness.requested.withLock { $0.append(options.display) }
            return harness.driver(
                selection: options.display.map(SimulatorDisplaySelection.id) ?? .automatic)
        }
        let outcome = await runner.run(source: source, output: { _ in }, errorOutput: { _ in })
        #expect(outcome.isSuccess, "\(outcome.result)")
        #expect(harness.requested.value == test.expected)
        #expect(Set(harness.displays) == Set(test.expected))
    }
}

@Suite("Display selection in comparisons")
struct DisplayComparisonTests {
    private let target = Target(surface: .sim, locator: "fixture")
    private let still = CaptureOptions(settle: false)

    @Test func afterReusesTheDisplayOnlyWithTheRecordedTarget() async throws {
        let harness = try DisplayHarness()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ComparisonStore(root: root)
        let actions = [UIAction.settle(timeout: 0)]
        _ = try await Loupe.before(
            session: "s", target: target, options: harness.options(display: 3), capture: still,
            actions: actions, store: store)
        #expect(harness.displays == [3, 3])
        #expect(try store.load("s")?.display == 3)

        _ = try await Loupe.after(
            session: "s", options: harness.options(), capture: still, actions: actions, store: store)
        #expect(harness.displays.suffix(2) == [3, 3])
        #expect(try store.load("s")?.notes.isEmpty == true)

        _ = try await Loupe.after(
            session: "s", target: target, options: harness.options(), capture: still, store: store)
        #expect(harness.displays.last == .some(nil), "a named target does not inherit the recorded display")

        _ = try await Loupe.after(session: "s", options: harness.options(display: 1), capture: still, store: store)
        #expect(harness.displays.last == 1)
        #expect(try store.load("s")?.notes == ["before shows simulator display 3, after shows display 1"])

        _ = try await Loupe.before(
            session: "s", target: target, options: harness.options(), capture: still, store: store)
        #expect(try store.load("s")?.display == nil, "a new before must not keep the old display")
    }

    @Test func sessionsRecordedWithoutADisplayStillDecode() throws {
        let data = Data(#"{"name":"s","target":"sim:booted","scale":3,"notes":[]}"#.utf8)
        let session = try JSONDecoder().decode(ComparisonSession.self, from: data)
        #expect(session.display == nil && session.beforeDisplayID == nil)
    }
}

// These share the static bridge fixture, so they run in the geometry suite's order.
extension SimGeometryTests {
    @Test func explicitDisplayReachesDescribeAnnotationHitTestAndInput() async throws {
        let fixture = GeometryFixture()
        fixture.observeHostSelection.value = true
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(
            connection: bridge, screenshot: try SimDisplayRecordings.png(width: 2048, height: 2732))
        var options = Loupe.Options(display: 1)
        options.driverFactory = { _, _ in driver }
        let target = Target(surface: .sim, locator: "fixture")
        let roots = try await Loupe.describe(target, options: options, describe: .init(interestingOnly: false))
        #expect(roots.first?.id == "control")
        #expect(fixture.hostSelection.value?["displayId"] as? Int == 1)
        let annotated = try await Loupe.annotatedCapture(target, options: options, capture: .init(settle: false))
        #expect(annotated.capture.simulatorContext?.displayID == 1)
        let hit = try await Loupe.elementAt(target, x: 620, y: 380, space: .screenPoints, options: options)
        #expect(hit?.id == "control")
        let (results, shot) = try await Loupe.act(
            target, actions: [.press(node: "control")], options: options, captureAfter: .init(settle: false))
        #expect(results.count == 1)
        #expect(shot?.simulatorContext?.displayID == 1)
        #expect(fixture.actualTouches.value == 1)

        options.display = 9
        for work in [
            { _ = try await Loupe.describe(target, options: options) },
            { _ = try await Loupe.act(target, actions: [.press(node: "control")], options: options) }
        ] as [() async throws -> Void] {
            #expect(await failure(work)?.contains("has no display 9; available IDs: 1") == true)
        }
        #expect(fixture.actualTouches.value == 1)
    }

    @Test func pairedSessionCaptureKeepsItsContext() async throws {
        let fixture = GeometryFixture()
        fixture.observeHostSelection.value = true
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(
            connection: bridge, screenshot: try SimDisplayRecordings.png(width: 2048, height: 2732))
        let server = LiveSessionServer(name: "paired", target: Target(surface: .sim, locator: "fixture"))
        let request = LiveSession.Request(
            token: "", verb: "capture", capture: .init(CaptureOptions(settle: false)),
            describe: .init(DescribeOptions(interestingOnly: false)), display: 1)
        let response = try await server.respond(to: request, on: driver)
        #expect(response.nodes?.first?.id == "control")
        let context = try #require(response.capture?.capture.simulatorContext)
        #expect(context.displayID == 1)
        #expect(context.generation != nil, "a paired observation carries the generation input is checked against")
        // Across the wire it still authorizes exactly the input it was observed for.
        let act = LiveSession.Request(
            token: "", verb: "act", capture: .init(CaptureOptions(settle: false)), display: 1,
            actions: [.init(.press(node: "control"))])
        let acted = try await driver.withOperation(expectedContext: context) {
            try await server.respond(to: act, on: driver)
        }
        #expect(acted.actions?.count == 1)
        #expect(acted.capture?.simulatorContext?.displayID == 1)
        #expect(fixture.actualTouches.value == 1)
    }
}
