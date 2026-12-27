import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim
@testable import LoupeXCUI

@Suite("Simulator window geometry", .serialized)
struct SimGeometryTests {
    @Test(arguments: ["geometry", "screen-point-input", "display-context"])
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

    /// Several windows of different sizes leave the window open. An element settles it, and
    /// the runner has to be able to find it again.
    @Test(arguments: ["press", "setValue", "doubleTap", "longPress", "scroll", "scrollTo"])
    func elementActionsUseTheWindowOfTheirElement(_ kind: String) async throws {
        let fixture = GeometryFixture()
        fixture.status.value = "ambiguous"
        fixture.elementWindow.value = "window-1"
        fixture.roots.value = [UINode(id: "e", role: "application", children: [
            UINode(id: "e/0", role: "window", rawRole: "window"),
            UINode(id: "e/1", role: "window", rawRole: "window", children: [
                UINode(id: "e/1/0", role: "button", rawRole: "button", label: "Notification",
                       identifier: "banner", frame: Frame(x: 100, y: 300, width: 40, height: 40))
            ])
        ])]
        let action: UIAction
        switch kind {
            case "press": action = .press(node: "Notification")
            case "setValue": action = .setValue(node: "Notification", value: "hello")
            case "doubleTap": action = .doubleTap(node: "Notification")
            case "longPress": action = .longPress(node: "Notification", duration: 1)
            case "scroll": action = .scroll(dx: 0, dy: 100, node: "Notification")
            default: action = .scrollTo(node: "Notification")
        }
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        _ = try await SimDriver().performViaBridge(action, via: bridge)
        #expect(fixture.geometryReads.value == 2)
        #expect(fixture.requestedElements.value.count == 2)
        for element in fixture.requestedElements.value {
            #expect(element["id"] as? String == "e/1/0")
            #expect(element["rawRole"] as? String == "button")
            #expect(element["identifier"] as? String == "banner")
            #expect(element["label"] as? String == "Notification")
            #expect(element["x"] as? Double == 120)
            #expect(element["y"] as? Double == 320)
        }
        #expect(fixture.actions.value.count == (kind == "scrollTo" ? 0 : 1))
        if kind != "scrollTo" {
            #expect(fixture.actions.value.last?["geometryToken"] as? String == "fresh-token")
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

    @Test func equalSizeKeyboardWindowsResolveToTheAppWindow() async throws {
        let fixture = GeometryFixture()
        fixture.status.value = "keyboard"
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        for _ in 0..<2 {
            _ = try await driver.performViaBridge(
                .click(x: 200, y: 300, space: .windowPoints, viaCursor: false), via: bridge)
        }
        _ = try await driver.performViaBridge(.press(node: "control"), via: bridge)
        _ = try await driver.performViaBridge(.scroll(dx: 0, dy: 100), via: bridge)
        #expect(fixture.actions.value.count == 4)
        for body in fixture.actions.value {
            #expect(body["x"] as? Double == 620)
            #expect(body["y"] as? Double == 380)
            #expect(body["geometryToken"] as? String == "fresh-token")
        }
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
    @Test func staleElementNeverGetsInput() async throws {
        let fixture = GeometryFixture()
        fixture.elementIsStale.value = true
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let error = await #expect(throws: LoupeError.self) {
            _ = try await SimDriver().performViaBridge(.press(node: "control"), via: bridge)
        }
        #expect(error?.errorDescription?.contains("stale element") == true)
        #expect(fixture.actions.value.isEmpty)
        // Input by coordinate is not about an element.
        _ = try await SimDriver().performViaBridge(
            .click(x: 200, y: 300, space: .windowPoints, viaCursor: false), via: bridge)
        #expect(fixture.requestedElements.value.count == 1)
        #expect(fixture.actions.value.count == 1)
    }

    @Test func inputIncludesClosedWindowAndDisplayEdges() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        for (space, input, expected) in [
            (CoordinateSpace.normalized, CGPoint(x: 1, y: 0.5), CGPoint(x: 820, y: 380)),
            (.normalized, CGPoint(x: 0.5, y: 1), CGPoint(x: 620, y: 680)),
            (.windowPoints, CGPoint(x: 400, y: 300), CGPoint(x: 820, y: 380)),
            (.windowPixels, CGPoint(x: 800, y: 1200), CGPoint(x: 820, y: 680)),
            (.screenPoints, CGPoint(x: 1024, y: 1366), CGPoint(x: 1024, y: 1366))
        ] {
            _ = try await SimDriver().performViaBridge(
                .click(x: input.x, y: input.y, space: space, viaCursor: false), via: bridge)
            let body = try #require(fixture.actions.value.last)
            #expect(body["x"] as? Double == Double(expected.x))
            #expect(body["y"] as? Double == Double(expected.y))
        }
        for (space, point) in [(CoordinateSpace.windowPoints, CGPoint(x: 400.01, y: 300)),
                               (.screenPoints, CGPoint(x: 1024.01, y: 1366))] {
            await #expect(throws: LoupeError.self) {
                _ = try await SimDriver().performViaBridge(
                    .click(x: point.x, y: point.y, space: space, viaCursor: false), via: bridge)
            }
        }
        #expect(fixture.actions.value.count == 5)
    }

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
