import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim
@testable import LoupeXCUI

@Suite("Simulator window geometry", .serialized)
struct SimGeometryTests {
    @Test(arguments: ["geometry", "screen-point-input"])
    func coordinateSemanticsRequireBothCapabilities(_ capability: String) {
        let health = Bridge.Health(
            bundleID: "fixture", protocolVersion: Bridge.protocolVersion,
            capabilities: Array(Bridge.requiredCapabilities.subtracting([capability])),
            runnerRevision: Bridge.runnerRevision)
        #expect(!health.compatible)
    }

    @Test func nonzeroWindowOriginReachesBridgeInScreenPoints() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        for (space, x, y) in [
            (CoordinateSpace.windowPoints, 200.0, 300.0), (.windowPixels, 400, 600),
            (.normalized, 0.5, 0.5), (.screenPoints, 620, 380)
        ] {
            _ = try await driver.performViaBridge(.click(x: x, y: y, space: space, viaCursor: false), via: bridge)
        }
        #expect(fixture.actions.value.count == 4)
        for body in fixture.actions.value {
            #expect(body["x"] as? Double == 620)
            #expect(body["y"] as? Double == 380)
            #expect(body["coordinateSpace"] as? String == "screenPoints")
            #expect(body["geometryToken"] as? String == "fresh-token")
        }
    }

    @Test func leftRightRotationResizeAndScaleAreFreshOnReusedConnection() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        for (frame, scale) in [
            (Frame(x: 20, y: 80, width: 400, height: 600), 2.0),
            (Frame(x: 420, y: 80, width: 400, height: 600), 3.0),
            (Frame(x: 80, y: 200, width: 600, height: 400), 3.0)
        ] {
            fixture.frame.value = frame
            fixture.scale.value = scale
            _ = try await driver.performViaBridge(
                .click(x: frame.width * scale / 2, y: frame.height * scale / 2,
                       space: .windowPixels, viaCursor: false), via: bridge)
            let delivered = try #require(fixture.actions.value.last)
            #expect(delivered["x"] as? Double == frame.centerX)
            #expect(delivered["y"] as? Double == frame.centerY)
        }
        #expect(fixture.geometryReads.value == 6)
    }

    @Test(arguments: ["ambiguous", "missing", "background", "no-visible-window",
                      "zero-window", "unverified", "invalid-display"])
    func unusableGeometryRefusesWindowInput(_ status: String) async throws {
        let fixture = GeometryFixture()
        fixture.status.value = status
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        do {
            _ = try await SimDriver().performViaBridge(
                .click(x: 200, y: 300, space: .windowPixels, viaCursor: false), via: bridge)
            Issue.record("unusable geometry accepted: \(status)")
        } catch {
            #expect(fixture.actions.value.isEmpty)
        }
    }

    @Test func passiveBundleReadListsAmbiguousCandidates() async throws {
        let fixture = GeometryFixture()
        fixture.status.value = "ambiguous"
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let result = try await bridge.geometry(bundleID: "another.app")
        #expect(result.status == "ambiguous")
        #expect(result.selectedWindow == nil)
        #expect(result.windows.count == 2)
        #expect(fixture.paths.value == ["/geometry"])
        #expect(fixture.requestedBundle.value == "another.app")
    }

    @Test func transitionsAndStaleDeliveryAreRejected() async throws {
        for transitioning in [false, true] {
            let fixture = GeometryFixture()
            fixture.transitioning.value = transitioning
            fixture.rejectDelivery.value = !transitioning
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            do {
                _ = try await SimDriver().performViaBridge(
                    .click(x: 0.5, y: 0.5, space: .normalized, viaCursor: false), via: bridge)
                Issue.record("stale/transitioning geometry accepted")
            } catch {
                #expect(String(describing: error).contains(transitioning ? "transitioning" : "stale geometry"))
            }
        }
    }

    @Test func explicitScreenPointsDoNotRequireAnUnambiguousWindow() async throws {
        let fixture = GeometryFixture()
        fixture.status.value = "ambiguous"
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        _ = try await SimDriver().performViaBridge(
            .click(x: 620, y: 380, space: .screenPoints, viaCursor: false), via: bridge)
        #expect(fixture.actions.value.last?["x"] as? Double == 620)
    }

    @Test func invalidInputAndScaleNeverReachDelivery() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        for (x, y, space) in [(Double.infinity, 300.0, CoordinateSpace.windowPoints),
                              (-0.1, 0.5, .normalized), (2000, 500, .screenPoints)] {
            await #expect(throws: LoupeError.self) {
                _ = try await driver.performViaBridge(.click(x: x, y: y, space: space, viaCursor: false), via: bridge)
            }
        }
        fixture.scale.value = 0
        await #expect(throws: LoupeError.self) {
            _ = try await driver.performViaBridge(
                .click(x: 200, y: 300, space: .windowPixels, viaCursor: false), via: bridge)
        }
        #expect(fixture.actions.value.isEmpty)
    }

    @Test func elementPressAndTapAndTypeKeepRawScreenFrames() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        _ = try await driver.performViaBridge(.press(node: "control"), via: bridge)
        _ = try await driver.performViaBridge(.setValue(node: "control", value: "hello"), via: bridge)
        #expect(fixture.actions.value.map { $0["kind"] as? String } == ["tap", "tapAndType"])
        #expect(fixture.actions.value.last?["text"] as? String == "hello")
        for action in fixture.actions.value {
            #expect(action["x"] as? Double == 620)
            #expect(action["y"] as? Double == 380)
        }
        let nodes = try await bridge.describe()
        #expect(nodes.first?.frame == Frame(x: 600, y: 360, width: 40, height: 40))
    }

    @Test(arguments: ["press", "setValue", "scrollTo"])
    func elementActionsRefreshGeometryAfterResolution(_ kind: String) async throws {
        let fixture = GeometryFixture()
        // Model a describe that outlives every previously issued token without
        // slowing the suite with a ten-second wait.
        fixture.expireTokensOnDescribe.value = true
        let action: UIAction
        switch kind {
            case "press": action = .press(node: "control")
            case "setValue": action = .setValue(node: "control", value: "hello")
            default:
                action = .scrollTo(node: "control")
                fixture.nodeFrame.value = Frame(x: 600, y: 900, width: 40, height: 40)
        }
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        _ = try await SimDriver().performViaBridge(action, via: bridge)
        #expect(fixture.paths.value == ["/describe", "/geometry", "/geometry", "/act"])
        #expect(fixture.actions.value.last?["geometryToken"] as? String == "fresh-token-1")
    }

    @Test func scrollEndpointsAndContainmentUseSelectedWindow() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        _ = try await driver.performViaBridge(.scroll(dx: -10000, dy: 10000), via: bridge)
        let action = try #require(fixture.actions.value.last)
        #expect(action["x"] as? Double == 620)
        #expect(action["y"] as? Double == 380)
        #expect(action["dx"] as? Double == 175)
        #expect(action["dy"] as? Double == -276)
        _ = try await driver.performViaBridge(.scrollTo(node: "control"), via: bridge)
        #expect(fixture.actions.value.count == 1)
        // Inside the display but outside this app window: must scroll, not claim visible.
        fixture.nodeFrame.value = Frame(x: 200, y: 900, width: 40, height: 40)
        _ = try await driver.performViaBridge(.scrollTo(node: "control"), via: bridge)
        #expect(fixture.actions.value.count == 2)
        #expect(fixture.actions.value.last?["dx"] as? Double == 175)
        #expect(fixture.actions.value.last?["dy"] as? Double == -276)
    }

    @Test(arguments: [Surface.sim, .mac, .web])
    func cursorClickUsesTheSurfaceFrameSpace(_ surface: Surface) async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = CursorGeometryDriver(bridge: surface == .sim ? bridge : nil)
        let session = XCUISession(options: .default, driverFactory: { _, _ in driver })
        let app = AppBox(target: Target(surface: surface, locator: "fixture"), session: session)
        _ = try await ElementBox(query: QueryBox(app: app)).cursorClick()
        let action = try #require(driver.actions.value.last)
        guard case .click(let x, let y, let space, let viaCursor) = action else {
            Issue.record("cursorClick did not click")
            return
        }
        #expect(x == 620 && y == 380 && viaCursor)
        #expect(space == (surface == .web ? .windowPoints : .screenPoints))
        if surface == .sim {
            #expect(fixture.actions.value.last?["x"] as? Double == 620)
            #expect(fixture.actions.value.last?["y"] as? Double == 380)
        }
    }
}

extension SimGeometryTests {
    @Test func scrollToKeepsRevealsOnTheRequiredAxis() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let cases: [(Frame, CGPoint)] = [
            // Full-width cells require vertical reveal only.
            (Frame(x: 420, y: 900, width: 400, height: 40), CGPoint(x: 0, y: -276)),
            (Frame(x: 420, y: 0, width: 400, height: 40), CGPoint(x: 0, y: 275)),
            // Full-height columns require horizontal reveal only.
            (Frame(x: 900, y: 80, width: 40, height: 600), CGPoint(x: -176, y: 0)),
            (Frame(x: 200, y: 80, width: 40, height: 600), CGPoint(x: 175, y: 0))
        ]
        for (frame, expected) in cases {
            fixture.nodeFrame.value = frame
            _ = try await SimDriver().performViaBridge(.scrollTo(node: "control"), via: bridge)
            let action = try #require(fixture.actions.value.last)
            #expect(action["dx"] as? Double == Double(expected.x))
            #expect(action["dy"] as? Double == Double(expected.y))
            // Origins and endpoints must still respect the 24-point safe inset.
            let start = CGPoint(x: try #require(action["x"] as? Double), y: try #require(action["y"] as? Double))
            let safe = CGRect(x: 444, y: 104, width: 352, height: 552)
            #expect(safe.contains(start))
            #expect(safe.contains(CGPoint(x: start.x + expected.x, y: start.y + expected.y)))
        }
    }

    @Test func scrollToAcceptsVisibleTargetsAtWindowEdges() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        for visible in [fixture.frame.value, Frame(x: 440, y: 100, width: 360, height: 560)] {
            fixture.visibleFrame.value = visible
            fixture.nodeFrame.value = visible
            _ = try await SimDriver().performViaBridge(.scrollTo(node: "control"), via: bridge)
            #expect(fixture.actions.value.isEmpty, "the visible frame need not fit within the safe gesture inset")
        }
    }
}

private final class CursorGeometryDriver: UIDriver {
    let targetDescription = "geometry fixture"
    let actions = Locked<[UIAction]>([])
    let bridge: Bridge?
    init(bridge: Bridge? = nil) { self.bridge = bridge }
    func capture(_ options: CaptureOptions) async throws -> Capture { throw LoupeError.failed("unused") }
    func describe(_ options: DescribeOptions) async throws -> [UINode] {
        [UINode(id: "control", role: "button", frame: Frame(x: 600, y: 360, width: 40, height: 40))]
    }
    func perform(_ action: UIAction) async throws -> ActionResult {
        actions.value += [action]
        if let bridge { return try await SimDriver().performViaBridge(action, via: bridge)! }
        return ActionResult(message: "recorded")
    }
}

private final class GeometryFixture: Sendable {
    let frame = Locked(Frame(x: 420, y: 80, width: 400, height: 600))
    let visibleFrame = Locked<Frame?>(nil)
    let nodeFrame = Locked(Frame(x: 600, y: 360, width: 40, height: 40))
    let scale = Locked(2.0)
    let status = Locked("ready")
    let transitioning = Locked(false)
    let rejectDelivery = Locked(false)
    let expireTokensOnDescribe = Locked(false)
    private let tokenGeneration = Locked(0)
    let geometryReads = Locked(0)
    let requestedBundle = Locked<String?>(nil)
    let actions = Locked<[[String: Any]]>([])
    let paths = Locked<[String]>([])

    func bridge() -> Bridge {
        GeometryProtocol.fixture.value = self
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeometryProtocol.self]
        return Bridge(udid: "fixture", port: 1234, token: "test", session: URLSession(configuration: config))
    }

    func reply(_ path: String, body: [String: Any]) throws -> (Int, Data) {
        paths.value += [path]
        let result: [String: Any]
        let token = tokenGeneration.value == 0 ? "fresh-token" : "fresh-token-\(tokenGeneration.value)"
        let staleToken = expireTokensOnDescribe.value && path == "/act" && body["geometryToken"] as? String != token
        if path == "/geometry" {
            geometryReads.value += 1
            requestedBundle.value = body["bundleID"] as? String
            let windowFrame = status.value == "zero-window" ? Frame(x: 420, y: 80, width: 0, height: 0) : frame.value
            let window: [String: Any] = [
                "id": "window-0", "identifier": "content", "frame": Self.raw(windowFrame),
                "visibleBounds": Self.raw(visibleFrame.value ?? windowFrame), "isHittable": true
            ]
            result = [
                "bundleID": "fixture.app", "appState": status.value == "background" ? 2 : 4,
                "interfaceOrientation": "unknown", "deviceOrientation": "portrait",
                "status": ["zero-window", "unverified"].contains(status.value) ? "ready" : status.value,
                "windows": status.value == "missing" ? [] : (status.value == "ambiguous" ? [window, window] : [window]),
                "selectedWindowID": ["ready", "unverified", "zero-window"].contains(status.value)
                    ? "window-0" : NSNull(),
                "displayFrame": Self.raw(Frame(x: 0, y: 0, width: 1024, height: 1366)),
                "capturePixels": Self.raw(Frame(x: 0, y: 0, width: 1024 * scale.value, height: 1366 * scale.value)),
                "backingScale": scale.value,
                "scaleVerification": ["verified": status.value != "unverified",
                                      "source": "fixture", "reason": "fixture"],
                "signature": transitioning.value ? "\(geometryReads.value)" : "\(windowFrame)-\(scale.value)",
                "token": token
            ]
        } else if path == "/describe" {
            if expireTokensOnDescribe.value { tokenGeneration.value += 1 }
            result = ["roots": [["id": "control", "role": "button", "frame": Self.raw(nodeFrame.value)]]]
        } else {
            actions.value += [body]
            result = rejectDelivery.value || staleToken ? ["error": "stale geometry"] : ["message": "delivered"]
        }
        return (path == "/act" && (rejectDelivery.value || staleToken) ? 400 : 200,
                try JSONSerialization.data(withJSONObject: result))
    }

    private static func raw(_ frame: Frame) -> [String: Double] {
        ["x": frame.x, "y": frame.y, "width": frame.width, "height": frame.height]
    }
}

private final class GeometryProtocol: URLProtocol, @unchecked Sendable {
    static let fixture = Locked<GeometryFixture?>(nil)
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            var data = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            let (status, reply) = try Self.fixture.value!.reply(request.url!.path, body: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
