import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim

@Suite("Display selection in session requests")
struct SessionDisplayRequestTests {
    private let target = Target(surface: .sim, locator: "fixture")
    private static let still = LiveSession.CaptureWire(CaptureOptions(settle: false))

    private func capture(display: Int? = nil) -> LiveSession.Request {
        .init(token: "", verb: "capture", capture: Self.still, display: display)
    }

    private func batch(_ steps: Int, display: Int?) -> LiveSession.Request {
        .init(token: "", verb: "act", capture: Self.still, display: display,
              actions: (0..<steps).map { _ in .init(.settle(timeout: 0)) })
    }

    @Test func anOverrideLastsForOneRequest() async throws {
        let harness = try DisplayHarness()
        let driver = harness.driver(selection: .id(3))
        let server = LiveSessionServer(name: "s", target: target)
        _ = try await server.respond(to: capture(), on: driver)
        let other = try await server.respond(to: capture(display: 1), on: driver)
        _ = try await server.respond(to: capture(), on: driver)
        #expect(harness.displays == [3, 1, 3])
        #expect(other.capture?.simulatorContext?.displayID == 1)
        // The single-action form an earlier client sends.
        let legacy = LiveSession.Request(token: "", verb: "act", action: .init(.settle(timeout: 0)))
        #expect(try await server.respond(to: legacy, on: driver).action != nil)
        #expect(harness.displays.last == 3)
    }

    @Test func aCompoundRequestIsNeverInterleaved() async throws {
        let harness = try DisplayHarness()
        let driver = harness.driver(pause: true)
        let server = LiveSessionServer(name: "s", target: target)
        async let first = server.respond(to: batch(3, display: 3), on: driver)
        async let second = server.respond(to: batch(3, display: 1), on: driver)
        let (one, two) = try await (first, second)
        #expect(one.actions?.count == 3 && two.actions?.count == 3)
        #expect(one.capture?.simulatorContext?.displayID == 3)
        #expect(two.capture?.simulatorContext?.displayID == 1)
        let threes: [Int?] = [3, 3, 3, 3], ones: [Int?] = [1, 1, 1, 1]
        #expect(harness.displays == threes + ones || harness.displays == ones + threes)
    }

    /// Opening a link is one of the steps that never look at a display. The fixture
    /// device does not exist, so reaching simctl would fail with its own message.
    @Test func anUnknownOverrideIsRefusedBeforeAnyStep() async throws {
        let harness = try DisplayHarness()
        let driver = harness.driver()
        let server = LiveSessionServer(name: "s", target: target)
        let step = LiveSession.ActionWire(.navigate("myapp://settings"))
        for request in [
            LiveSession.Request(token: "", verb: "act", action: step, display: 99),
            LiveSession.Request(token: "", verb: "act", capture: Self.still, display: 99, actions: [step])
        ] {
            let message = await failure { _ = try await server.respond(to: request, on: driver) }
            #expect(message == "simulator fixture has no display 99; available IDs: 1, 3")
        }
        #expect(harness.displays.isEmpty)
        let queries = harness.fixture.state.value.queries
        _ = try await server.respond(to: batch(1, display: nil), on: driver)
        #expect(harness.fixture.state.value.queries == queries, "no display asked for, none looked up")
    }

    @Test func anOlderSessionIsRefusedBeforeItIsSentAnything() async throws {
        let name = "display-\(UUID())"
        // Port 1 refuses connections, which would drop the descriptor.
        try LiveSession.save(.init(
            name: name, target: "sim:fixture", port: 1, token: "t", pid: ProcessInfo.processInfo.processIdentifier))
        defer { LiveSession.remove(name) }
        let session = Target(surface: .live, locator: name)
        let options = Loupe.Options(display: 3)
        for work in [
            { _ = try await Loupe.act(session, actions: [.press(node: "Save")], options: options) },
            { _ = try await Loupe.describe(session, options: options) },
            { _ = try await Loupe.capture(session, options: options) }
        ] as [() async throws -> Void] {
            #expect(await failure(work)?.contains("older Loupe that cannot select display 3") == true)
        }
        #expect(FileManager.default.fileExists(atPath: LiveSession.descriptorURL(name).path))
        #expect(throws: Never.self) { try LiveSessionDriver(name: name) }
    }

    @Test func aStepNobodyKnowsStopsTheBatchBeforeItStarts() async throws {
        let harness = try DisplayHarness()
        var request = batch(2, display: 3)
        request.actions?[1].kind = "from-the-future"
        let message = await failure {
            _ = try await LiveSessionServer(name: "s", target: target).respond(to: request, on: harness.driver())
        }
        #expect(message == "unrecognized action")
        #expect(harness.displays.isEmpty)
    }

    @Test(arguments: [nil, 3])
    func recordingIsRefusedBeforeTheCropIsPhotographed(_ requested: Int?) async throws {
        let harness = try DisplayHarness()
        // Inherited from the session's default, or asked for by the request.
        let driver = harness.driver(selection: requested == nil ? .id(3) : .automatic)
        driver.ready.value = nil
        let server = LiveSessionServer(name: "s", target: target)
        var record = RecordOptions(maxDuration: 1)
        record.region = .frame(Frame(x: 0, y: 0, width: 10, height: 10))
        record.pinStatusBar = true
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kept-\(UUID()).mov")
        try Data("kept".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let request = LiveSession.Request(
            token: "", verb: "record-start", record: .init(url: url, options: record), display: requested)
        let message = await failure { _ = try await server.respond(to: request, on: driver) }
        #expect(message?.contains("recording cannot select simulator display 3") == true)
        #expect(harness.displays.isEmpty, "the crop must not be photographed")
        #expect(harness.fixture.state.value.queries == 0)
        #expect(driver.ready.value == nil, "the device must not be prepared")
        #expect(await !server.recorder.isRecording)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func anotherSurfaceNamesTheSessionAndItsTarget() async throws {
        let server = LiveSessionServer(name: "notes", target: Target(surface: .mac, locator: "Notes"))
        for request in [capture(display: 3), batch(1, display: 3)] {
            let message = await failure { _ = try await server.respond(to: request, on: PlainDriver()) }
            #expect(message?.contains("@notes (mac:Notes) is not a simulator") == true)
        }
        #expect(try await server.respond(to: batch(2, display: nil), on: PlainDriver()).actions?.count == 2)
        let paired = LiveSession.Request(
            token: "", verb: "capture", capture: Self.still, describe: .init(DescribeOptions()))
        #expect(try await server.respond(to: paired, on: PlainDriver()).nodes?.map(\.id) == ["w0"])
    }

    /// The client, the socket and the server together.
    @Test func aServedSessionKeepsItsDefaultAndHonorsOverrides() async throws {
        let harness = try DisplayHarness()
        let name = "display-\(UUID())"
        var options = Loupe.Options(display: 3)
        options.driverFactory = { _, _ in harness.driver(selection: .id(3)) }
        let server = LiveSessionServer(name: name, target: target, options: options, idleTimeout: 0)
        let serving = Task { try await server.run() }
        defer { LiveSession.remove(name) }
        let deadline = ContinuousClock.now + .seconds(60)
        while !FileManager.default.fileExists(atPath: LiveSession.descriptorURL(name).path),
            ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try LiveSession.load(name).display == 3)

        let session = Target(surface: .live, locator: name)
        let still = CaptureOptions(settle: false)
        let steps = [UIAction.settle(timeout: 0), .settle(timeout: 0)]
        let inherited = try await Loupe.act(session, actions: steps, captureAfter: still)
        #expect(inherited.results.count == 2)
        #expect(inherited.capture?.simulatorContext?.displayID == 3)
        let override = try await Loupe.act(
            session, actions: steps, options: .init(display: 1), captureAfter: still)
        #expect(override.capture?.simulatorContext?.displayID == 1)
        #expect(try await Loupe.capture(session, capture: still).simulatorContext?.displayID == 3)
        #expect(harness.displays == [3, 3, 3, 1, 1, 1, 3])

        let unknown = await failure {
            _ = try await Loupe.capture(session, options: .init(display: 99), capture: still)
        }
        #expect(unknown == "simulator fixture has no display 99; available IDs: 1, 3")
        let recording = await failure {
            _ = try await Loupe.record(session, to: URL(fileURLWithPath: "/tmp/never.mov"), stop: .after(0))
        }
        #expect(recording?.contains("recording cannot select simulator display 3") == true)
        serving.cancel()
        try? await serving.value
    }

    @Test func aSessionOnAnotherSurfaceIsRefusedWithoutConnecting() async throws {
        let name = "display-\(UUID())"
        try LiveSession.save(.init(
            name: name, target: "mac:Finder", port: 1, token: "t", pid: ProcessInfo.processInfo.processIdentifier))
        defer { LiveSession.remove(name) }
        let message = await failure {
            _ = try await Loupe.capture(Target(surface: .live, locator: name), options: .init(display: 3))
        }
        #expect(message?.contains("is not a simulator") == true)
    }
}

@Suite("Display fields on the session wire")
struct SessionDisplayWireTests {
    @Test func requestsWithoutTheNewFieldsDecode() throws {
        let data = Data(#"{"token":"t","verb":"act","action":{"kind":"press","node":"Save"}}"#.utf8)
        let request = try JSONDecoder().decode(LiveSession.Request.self, from: data)
        #expect(request.display == nil && request.actions == nil)
        #expect(request.action?.action?.step == "press:Save")
        let descriptor = Data(#"{"name":"s","target":"sim:x","port":1,"token":"t","pid":1,"startedAt":0}"#.utf8)
        #expect(try JSONDecoder().decode(LiveSession.Descriptor.self, from: descriptor).display == nil)
    }

    @Test func captureContextRoundTripsAndIsNeverInvented() throws {
        let points = Frame(x: 0, y: 0, width: 669, height: 951)
        let context = SimulatorCaptureContext(
            displayID: 3, displayUUID: UUID().uuidString, active: false,
            framebufferPixels: Frame(x: 0, y: 0, width: 2007, height: 2853), displayPoints: points,
            scale: 3, scaleVerified: true, scaleSource: "fixture", generation: .init(epoch: "e", revision: 7))
        let shot = Capture(
            png: Data([1]), pointSize: CGSize(width: 669, height: 951), scale: 3, target: "sim:x",
            simulatorContext: context)
        let data = try JSONEncoder().encode(LiveSession.CaptureResultWire(shot))
        let decoded = try JSONDecoder().decode(LiveSession.CaptureResultWire.self, from: data)
        #expect(decoded.capture.simulatorContext == context)

        let old = Data(#"{"pngBase64":"AQ==","width":1,"height":1,"scale":1,"target":"sim:x","notes":[]}"#.utf8)
        let legacy = try JSONDecoder().decode(LiveSession.CaptureResultWire.self, from: old)
        #expect(legacy.capture.simulatorContext == nil)
    }
}

private struct PlainDriver: UIDriver {
    let targetDescription = "mac:Notes"
    func capture(_ options: CaptureOptions) async throws -> Capture {
        Capture(png: Data([1]), pointSize: CGSize(width: 1, height: 1), scale: 1, target: targetDescription)
    }
    func describe(_ options: DescribeOptions) async throws -> [UINode] { [UINode(id: "w0", role: "window")] }
    func perform(_ action: UIAction) async throws -> ActionResult { ActionResult(message: "ok") }
}
