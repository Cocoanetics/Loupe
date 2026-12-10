import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

// In the geometry suite, which is serialized: the fixture's URL protocol is
// shared by every test that uses it.
extension SimGeometryTests {
    @Test func doubleTapSendsTheRunnersDoubleTapAtTheElementCentre() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        _ = try await SimDriver().performViaBridge(.doubleTap(node: "control"), via: bridge)
        #expect(fixture.paths.value.first == "/describe")
        #expect(fixture.paths.value.last == "/act")
        let action = try #require(fixture.actions.value.last)
        #expect(action["kind"] as? String == "doubleTap")
        #expect(action["x"] as? Double == 620)
        #expect(action["y"] as? Double == 380)
        #expect(action["coordinateSpace"] as? String == "screenPoints")
        #expect(action["geometryToken"] as? String == "fresh-token")
        #expect(action["duration"] == nil)
    }

    @Test func longPressSendsItsDuration() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        _ = try await SimDriver().performViaBridge(.longPress(node: "control", duration: 2), via: bridge)
        let action = try #require(fixture.actions.value.last)
        #expect(action["kind"] as? String == "longPress")
        #expect(action["x"] as? Double == 620)
        #expect(action["y"] as? Double == 380)
        #expect(action["duration"] as? Double == 2)
    }

    @Test(arguments: ["doubleTap", "longPress"])
    func touchGesturesRefuseAnElementOutsideTheWindow(_ kind: String) async throws {
        let fixture = GeometryFixture()
        fixture.nodeFrame.value = Frame(x: 600, y: 900, width: 40, height: 40)
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let action: UIAction = kind == "doubleTap"
            ? .doubleTap(node: "control") : .longPress(node: "control", duration: 1)
        await #expect(throws: LoupeError.self) {
            _ = try await SimDriver().performViaBridge(action, via: bridge)
        }
        #expect(fixture.actions.value.isEmpty)
    }

    @Test(arguments: [0.0, -1, 150, .infinity])
    func longPressRefusesAnOutOfRangeDurationBeforeTheBridge(_ duration: Double) async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        await #expect(throws: LoupeError.self) {
            _ = try await SimDriver().performViaBridge(.longPress(node: "control", duration: duration), via: bridge)
        }
        #expect(fixture.paths.value.isEmpty)
    }
}
