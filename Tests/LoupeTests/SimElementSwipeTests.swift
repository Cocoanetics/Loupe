import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim
@testable import LoupeXCUI

// Keep the shared bridge fixture under the geometry suite's serialization.
extension SimGeometryTests {
    @Suite struct SimElementSwipeTests {
        @Test(arguments: [false, true])
        func elementSwipeStartsAtElementCenter(_ live: Bool) async throws {
            let fixture = GeometryFixture()
            fixture.frame.value = Frame(x: 0, y: 0, width: 1024, height: 900)
            fixture.roots.value = [UINode(id: "sidebar", role: "collection", label: "Projects",
                                         frame: Frame(x: 0, y: 100, width: 320, height: 700))]
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            let driver = SwipeDriver(bridge: bridge)
            let session = XCUISession(options: .default, driverFactory: { _, _ in driver })
            let target = try target(for: .sim, live: live)
            defer { if live { LiveSession.remove(target.locator) } }
            let app = AppBox(target: target, session: session)
            let result = try await ElementBox(query: QueryBox(app: app)).swipe(dx: 0, dy: 300)
            let action = try #require(fixture.actions.value.last)
            #expect(action["kind"] as? String == "swipe")
            #expect(action["x"] as? Double == 160, "the window midpoint is outside the sidebar")
            #expect(action["y"] as? Double == 450)
            #expect(action["dx"] as? Double == 0)
            #expect(action["dy"] as? Double == -300)
            #expect(action["coordinateSpace"] as? String == "screenPoints")
            #expect(action["geometryToken"] as? String == "fresh-token")
            #expect(result.ok, "delivery succeeds even when the fixture's tree does not change")
            #expect(result.message.contains("(160.0, 450.0)"))
            #expect(result.message.contains("Projects"))
        }

        @Test func originIsClosestSafePointToCenter() throws {
            let safe = CGRect(x: 444, y: 104, width: 352, height: 552)
            for (frame, expected) in [
                (Frame(x: 420, y: 80, width: 40, height: 40), CGPoint(x: 444, y: 104)),
                (Frame(x: 500, y: 200, width: 40, height: 60), CGPoint(x: 520, y: 230)),
                (Frame(x: 780, y: 640, width: 100, height: 100),
                 CGPoint(x: safe.maxX.nextDown, y: safe.maxY.nextDown))
            ] {
                let point = try SimDriver.swipeOrigin(frame: frame, safeBounds: safe)
                #expect(point == expected)
                #expect(safe.contains(point))
                #expect(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height).contains(point))
            }
        }

        @Test func missingInvalidOrDisjointFramesRefuseDelivery() async throws {
            let fixture = GeometryFixture()
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            for frame in [nil, Frame(x: 600, y: 360, width: 0, height: 40),
                          Frame(x: 200, y: 200, width: 40, height: 40),
                          Frame(x: 420, y: 80, width: 24, height: 24)] {
                fixture.roots.value = [UINode(id: "sidebar", role: "collection", frame: frame)]
                await #expect(throws: LoupeError.self) {
                    _ = try await SimDriver().performViaBridge(.scroll(dx: 0, dy: 300, node: "sidebar"), via: bridge)
                }
            }
            #expect(fixture.actions.value.isEmpty)
            #expect(throws: LoupeError.self) {
                try SimDriver.swipeOrigin(frame: Frame(x: .nan, y: 360, width: 40, height: 40),
                                          safeBounds: CGRect(x: 444, y: 104, width: 352, height: 552))
            }
        }

        @Test(arguments: ["swipeUp", "swipeDown", "swipeLeft", "swipeRight"])
        func edgeClampedSwipesRefuseDelivery(_ spelling: String) async throws {
            let fixture = GeometryFixture()
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            let driver = SwipeDriver(bridge: bridge)
            var runner = ScriptRunner(defaultTarget: Target(surface: .sim, locator: "fixture"))
            runner.driverFactory = { _, _ in driver }
            // Centres beyond, on, or just inside each safe edge must not produce a tap.
            for clearance in [-4.0, 0, 0.5, 5] {
                switch spelling {
                    case "swipeUp":
                        fixture.nodeFrame.value = Frame(x: 600, y: 84 + clearance, width: 40, height: 40)
                    case "swipeDown":
                        fixture.nodeFrame.value = Frame(x: 600, y: 636 - clearance, width: 40, height: 40)
                    case "swipeLeft":
                        fixture.nodeFrame.value = Frame(x: 424 + clearance, y: 360, width: 40, height: 40)
                    default:
                        fixture.nodeFrame.value = Frame(x: 776 - clearance, y: 360, width: 40, height: 40)
                }
                let outcome = await runner.run(source: """
                    import XCUIAutomation
                    XCUIApplication().buttons.firstMatch.\(spelling)()
                    """)
                #expect(!outcome.isSuccess)
                if case .failed(let message) = outcome.result {
                    #expect(message.contains("scroll gesture is too short"))
                }
                #expect(fixture.actions.value.isEmpty)
                #expect(!fixture.paths.value.contains("/act"))
            }
        }

        @Test(arguments: ["swipeUp", "swipeDown", "swipeLeft", "swipeRight"])
        func scriptDirectionsAndClampingArePreserved(_ spelling: String) async throws {
            let fixture = GeometryFixture()
            fixture.expireTokensOnDescribe.value = true
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            let driver = SwipeDriver(bridge: bridge)
            var runner = ScriptRunner(defaultTarget: Target(surface: .sim, locator: "fixture"))
            runner.driverFactory = { _, _ in driver }
            let outcome = await runner.run(source: """
                import XCUIAutomation
                XCUIApplication().buttons.firstMatch.\(spelling)()
                """)
            #expect(outcome.isSuccess)
            let action = try #require(fixture.actions.value.last)
            let dx = try #require(action["dx"] as? Double)
            let dy = try #require(action["dy"] as? Double)
            #expect(action["x"] as? Double == 620)
            #expect(action["y"] as? Double == 380)
            switch spelling {
                case "swipeUp": #expect(dx == 0 && dy == -276)
                case "swipeDown": #expect(dx == 0 && dy > 0 && dy < 276)
                case "swipeLeft": #expect(dx == -176 && dy == 0)
                default: #expect(dx > 0 && dx < 176 && dy == 0)
            }
            #expect(CGRect(x: 444, y: 104, width: 352, height: 552).contains(CGPoint(x: 620 + dx, y: 380 + dy)))
            #expect(fixture.paths.value.suffix(4) == ["/describe", "/geometry", "/geometry", "/act"])
        }

        @Test(arguments: [Surface.mac, .web], [false, true])
        func otherSurfacesKeepUntargetedScroll(_ surface: Surface, _ live: Bool) async throws {
            let fixture = GeometryFixture()
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            let driver = SwipeDriver(bridge: bridge, deliver: false)
            let session = XCUISession(options: .default, driverFactory: { _, _ in driver })
            let target = try target(for: surface, live: live)
            defer { if live { LiveSession.remove(target.locator) } }
            let app = AppBox(target: target, session: session)
            _ = try await ElementBox(query: QueryBox(app: app)).swipe(dx: 300, dy: 0)
            guard case .scroll(let dx, let dy, let node) = try #require(driver.actions.value.last) else {
                Issue.record("swipe did not scroll")
                return
            }
            #expect(dx == 300 && dy == 0 && node == nil)
        }

        @Test func targetedScrollSurvivesWireAndStepRoundTrips() throws {
            let action = UIAction.scroll(dx: 0, dy: 300, node: "sidebar@left")
            let wire = LiveSession.ActionWire(action)
            let decoded = try JSONDecoder().decode(LiveSession.ActionWire.self, from: JSONEncoder().encode(wire))
            #expect(decoded.action?.step == action.step)
            #expect(try UIAction.parse(step: action.step).step == action.step)
        }

        private func target(for surface: Surface, live: Bool) throws -> Target {
            let target = Target(surface: surface, locator: "fixture")
            guard live else { return target }
            let name = "swipe-\(UUID().uuidString)"
            try LiveSession.save(.init(name: name, target: target.description, port: 1,
                                       token: "unused", pid: ProcessInfo.processInfo.processIdentifier))
            return Target(surface: .live, locator: name)
        }
    }
}

private final class SwipeDriver: UIDriver {
    let targetDescription = "swipe fixture"
    let actions = Locked<[UIAction]>([])
    let bridge: Bridge
    let deliver: Bool
    init(bridge: Bridge, deliver: Bool = true) { self.bridge = bridge; self.deliver = deliver }
    func capture(_ options: CaptureOptions) async throws -> Capture { throw LoupeError.failed("unused") }
    func describe(_ options: DescribeOptions) async throws -> [UINode] { try await bridge.describe() }
    func perform(_ action: UIAction) async throws -> ActionResult {
        actions.value += [action]
        if deliver { return try await SimDriver().performViaBridge(action, via: bridge)! }
        return ActionResult(message: "recorded")
    }
}
