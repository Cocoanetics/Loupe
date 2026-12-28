import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim

extension SimGeometryTests {
    @Test(arguments: [2.0, 3.0])
    func facadeElementAtUsesSelectedWindowAndScreenFrames(_ scale: Double) async throws {
        let fixture = GeometryFixture()
        fixture.scale.value = scale
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge)
        var options = Loupe.Options()
        options.driverFactory = { _, _ in driver }
        let target = Target(surface: .sim, locator: "fixture")
        let wanted = UINode(id: "wanted", role: "button", frame: fixture.nodeFrame.value, actions: ["press"])
        let decoy = UINode(id: "shifted", role: "button", frame: Frame(x: 180, y: 280, width: 40, height: 40))
        for root in [fixture.frame.value, Frame(x: 0, y: 0, width: 1024, height: 1366)] {
            fixture.roots.value = [UINode(id: "app", role: "application", frame: root, children: [wanted, decoy])]
            for (space, point) in [(CoordinateSpace.windowPoints, CGPoint(x: 200, y: 300)),
                                   (.windowPixels, CGPoint(x: 200 * scale, y: 300 * scale)),
                                   (.normalized, CGPoint(x: 0.5, y: 0.5)),
                                   (.screenPoints, CGPoint(x: 620, y: 380))] {
                let node = try await Loupe.elementAt(target, x: point.x, y: point.y, space: space, options: options)
                #expect(node?.id == "wanted", "hit-testing must compare screen points to raw XCUI frames")
            }
        }
        let node = try #require(try await Loupe.elementAt(target, x: 200, y: 300, options: options))
        _ = try await Loupe.perform(.press(node: node.id), on: driver)
        #expect(fixture.actions.value.last?["x"] as? Double == 620)
        #expect(fixture.actions.value.last?["y"] as? Double == 380)
    }

    @Test func facadeElementAtRefreshesGeometryAndRefusesAmbiguousWindows() async throws {
        let fixture = GeometryFixture()
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge)
        var options = Loupe.Options()
        options.driverFactory = { _, _ in driver }
        let target = Target(surface: .sim, locator: "fixture")
        for frame in [fixture.frame.value, Frame(x: 20, y: 120, width: 600, height: 400)] {
            fixture.frame.value = frame
            fixture.nodeFrame.value = Frame(x: frame.centerX - 20, y: frame.centerY - 20, width: 40, height: 40)
            let node = try await Loupe.elementAt(target, x: 0.5, y: 0.5, space: .normalized, options: options)
            #expect(node?.id == "control")
        }
        fixture.status.value = "ambiguous"
        await #expect(throws: LoupeError.self) {
            _ = try await Loupe.elementAt(target, x: 200, y: 300, options: options)
        }
        let point = fixture.nodeFrame.value
        let explicit = try await Loupe.elementAt(
            target, x: point.centerX, y: point.centerY, space: .screenPoints, options: options)
        #expect(explicit?.id == "control")
    }
}

extension SimGeometryTests {
    @Test(arguments: [1, 2])
    func hitTestingRetriesWholeObservationOnce(_ transitions: Int) async throws {
        let fixture = GeometryFixture()
        fixture.transitionsAfterDescribe.value = transitions
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = fixture.driver(connection: bridge)
        var options = Loupe.Options()
        options.driverFactory = { _, _ in driver }
        do {
            let node = try await Loupe.elementAt(Target(surface: .sim, locator: "fixture"),
                                                x: 620, y: 380, space: .screenPoints, options: options)
            #expect(transitions == 1)
            #expect(node?.id == "control")
        } catch {
            #expect(transitions == 2)
            #expect(String(describing: error).contains("capture and describe again"))
        }
        #expect(fixture.paths.value.filter { $0 == "/describe" }.count == 2)
        #expect(fixture.geometryReads.value == 4)
        #expect(fixture.actualTouches.value == 0)
    }
}
