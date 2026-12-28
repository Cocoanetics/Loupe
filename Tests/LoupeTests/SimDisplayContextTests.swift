import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

extension SimGeometryTests {
    @Test(arguments: ["unsupported", "unverified", "inactive"])
    func rejectedDisplayContextsNeverDeliverInput(_ status: String) async throws {
        let fixture = GeometryFixture()
        fixture.contextStatus.value = status
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        let actions: [UIAction] = [
            .click(x: 620, y: 380, space: .screenPoints, viaCursor: false),
            .press(node: "control"), .doubleTap(node: "control"), .longPress(node: "control", duration: 1),
            .setValue(node: "control", value: "text"), .scroll(dx: 10, dy: 10),
            .scrollTo(node: "control"), .type("text"), .key("return")
        ]
        for action in actions {
            await #expect(throws: LoupeError.self) {
                _ = try await driver.performViaBridge(action, via: bridge)
            }
        }
        #expect(fixture.actions.value.isEmpty)
        #expect(fixture.actualTouches.value == 0)
    }

    @Test(arguments: ["describe", "geometry", "delivery"])
    func foldAwayAndBackDoesNotReviveAnInteractiveContext(_ stage: String) async throws {
        let fixture = GeometryFixture()
        fixture.changeAfterDescribe.value = stage == "describe"
        fixture.changeBetweenReads.value = stage == "geometry"
        fixture.changeBeforeDelivery.value = stage == "delivery"
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        await #expect(throws: LoupeError.self) {
            _ = try await SimDriver().performViaBridge(.press(node: "control"), via: bridge)
        }
        #expect(fixture.actualTouches.value == 0)
        #expect(fixture.actions.value.count == (stage == "delivery" ? 1 : 0))
    }

    @Test(arguments: [2.0, 3.0])
    func textAndKeysRequireFreshContext(_ scale: Double) async throws {
        let fixture = GeometryFixture()
        fixture.scale.value = scale
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        let driver = SimDriver()
        _ = try await driver.performViaBridge(.type("text"), via: bridge)
        _ = try await driver.performViaBridge(.key("return"), via: bridge)
        #expect(fixture.geometryReads.value == 4)
        #expect(fixture.actions.value.allSatisfy { $0["geometryToken"] as? String == "fresh-token" })
        #expect(fixture.actualTouches.value == 2)
    }

    @Test(arguments: ["closed", "open", "half-open"])
    func inventoryWithInactivePanelsCannotAuthorizeBridgeInput(_ posture: String) async throws {
        let fixture = try SimScreenshotFixture(recordings: [posture], images: [:])
        let driver = fixture.driver()
        let error = await #expect(throws: LoupeError.self) {
            _ = try await driver.bridgeDisplay(on: "fixture")
        }
        #expect(error?.errorDescription?.contains("unverified selected display") == true)
        #expect(driver.liveBridge.value == nil)
        #expect(fixture.state.value.commands.isEmpty)
    }

    @Test func missingContextHasFreshCaptureGuidance() {
        let error = #expect(throws: LoupeError.self) { try Bridge.displayContext(from: [:]) }
        #expect(error?.errorDescription?.contains("capture and describe again") == true)
    }

    @Test(arguments: [2.0, 3.0])
    func equalMetricsOnAnotherDisplayNeverAuthorizeDelivery(_ scale: Double) async throws {
        let fixture = GeometryFixture()
        fixture.scale.value = scale
        fixture.hostSelection.value = ["displayId": 1,
            "uniqueId": "AA025454-BDC2-4CC0-B918-6DDEFC486E6C", "active": true,
            "nativeSize": [1024 * scale, 1366 * scale], "pointScale": scale, "currentOrientation": "rot0"]
        fixture.swapDisplayBetweenReads.value = true
        let bridge = fixture.bridge()
        defer { bridge.session.invalidateAndCancel() }
        await #expect(throws: LoupeError.self) {
            _ = try await SimDriver().performViaBridge(
                .click(x: 620, y: 380, space: .screenPoints, viaCursor: false), via: bridge)
        }
        #expect(fixture.actions.value.isEmpty)
        #expect(fixture.actualTouches.value == 0)
    }

    @Test func productionReferenceRejectsReplacementOwningWindow() throws {
        let frame = ["x": 0.0, "y": 0.0, "width": 100.0, "height": 100.0]
        let button: [String: Any] = ["id": "e/0/0", "rawRole": "button", "label": "Save", "frame": frame]
        let original: [String: Any] = ["id": "e/0", "rawRole": "window", "identifier": "original", "frame": frame]
        let reference = try #require(DescribedElement(["id": "e/0/0", "rawRole": "button", "label": "Save",
            "x": 50.0, "y": 50.0, "owningWindow": original]))
        var live = original
        live["children"] = [button]
        let root: [String: Any] = ["id": "e", "children": [live]]
        #expect(reference.currentPath(in: root) == "e/0/0")
        live["identifier"] = "replacement"
        #expect(reference.currentPath(in: ["id": "e", "children": [live]]) == nil)
    }
}
