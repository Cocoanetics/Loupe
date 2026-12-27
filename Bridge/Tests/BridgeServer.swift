import CryptoKit
import Darwin
import Foundation
import XCTest
import UIKit

/// A never-ending UI test that serves the simulator's UI over loopback HTTP.
///
/// Everything else Loupe drives — a Mac app, a web page — can be reached from
/// the host process. A simulator cannot: `simctl` has no notion of an element,
/// and the accessibility that Simulator.app bridges to macOS is flattened, lossy
/// and missing whole containers (a tab bar arrives as a childless group). The
/// only complete view of a running iOS app is XCUITest's, and XCUITest only
/// exists inside a UI-test process.
///
/// So the host builds this bundle once, installs it on the device, and talks to
/// it. Because a UI-test bundle needs no test host, one runner drives every
/// installed app on every booted device.
///
/// Note the test never ends: `executionTimeAllowance` is raised and the loop
/// runs until the host says `/quit` or the deadline passes. Nothing collects a
/// result — there is no xcresult and no failure reporting — which is fine for
/// something that answers over a socket.
final class BridgeServer: XCTestCase {

    /// Raised because the whole point is to outlive a normal test.
    private static let sessionLimit: TimeInterval = 6 * 60 * 60

    override func setUpWithError() throws {
        continueAfterFailure = true
    }

    @MainActor
    func testServe() throws {
        // Read from argv first, environment second.
        //
        // `SIMCTL_CHILD_*` reaches the test process on an iPhone simulator but
        // not on an iPad one, where the test then skipped and the bridge simply
        // never answered — a silent failure that looked like a hang. Launch
        // arguments arrive on both (`-XCTest` itself proves it), so they are the
        // reliable channel; the environment stays as a fallback for hosts that
        // set it.
        let environment = ProcessInfo.processInfo.environment
        let arguments = ProcessInfo.processInfo.arguments
        func argument(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
                return nil
            }
            return arguments[index + 1]
        }
        let port = (argument("-loupePort") ?? environment["LOUPE_BRIDGE_PORT"])
            .flatMap { UInt16($0) } ?? 18110
        // No token means refuse to serve, not serve everything: loopback on a
        // shared machine is not a privacy boundary, and failing open here would
        // hand any local process a way to drive the device.
        let token = argument("-loupeToken") ?? environment["LOUPE_BRIDGE_TOKEN"] ?? ""
        try XCTSkipIf(token.isEmpty, "no token supplied via -loupeToken or LOUPE_BRIDGE_TOKEN")
        executionTimeAllowance = Self.sessionLimit

        let listener = try Listener(port: port)
        NSLog("LOUPE_BRIDGE listening on %d", Int(port))


        let session = AppSession(token: token)
        let deadline = Date().addingTimeInterval(Self.sessionLimit)
        while Date() < deadline {
            guard let connection = listener.accept() else { continue }
            defer { connection.close() }
            guard let request = connection.readRequest() else { continue }

            // Loopback is not a privacy boundary on a shared machine, so the
            // host stamps every request with the token it generated.
            let response = session.handle(request)
            connection.send(status: response.status, json: response.body)
            if request.path == "/quit", response.status == 200 { return }
        }
    }

    @MainActor
    func testOrientationHandlers() throws {
        var deviceOrientation: UIDeviceOrientation = .portrait
        var writes = 0
        let session = AppSession(token: "test", readOrientation: { deviceOrientation }, writeOrientation: {
            deviceOrientation = $0
            writes += 1
        })
        let cases: [(String, UIDeviceOrientation)] = [
            ("portrait", .portrait), ("portrait-upside-down", .portraitUpsideDown),
            ("landscape-left", .landscapeLeft), ("landscape-right", .landscapeRight)
        ]
        for (name, expected) in cases {
            let prior = AppSession.orientationName(deviceOrientation)
            let reply = session.handle(Self.request("/orientation", json: ["orientation": name.uppercased()]))
            XCTAssertEqual(reply.status, 200)
            XCTAssertEqual(deviceOrientation, expected)
            XCTAssertEqual(reply.body["requested"] as? String, name)
            XCTAssertEqual((reply.body["prior"] as? [String: Any])?["deviceOrientation"] as? String, prior)
            XCTAssertEqual((reply.body["observed"] as? [String: Any])?["deviceOrientation"] as? String, name)
        }
        for raw in ["{}", "[]", "null", "{", #"{"orientation":90}"#,
                    #"{"orientation":"landscape"}"#, #"{"orientation":"face-up"}"#,
                    #"{"orientation":"face-down"}"#, #"{"orientation":"unknown"}"#,
                    #"{"orientation":"90"}"#, #"{"orientation":"bogus"}"#] {
            let reply = session.handle(Request(
                headerText: "POST /orientation HTTP/1.1\r\nx-loupe-token: test", body: Data(raw.utf8)))
            XCTAssertEqual(reply.status, 400, raw)
            XCTAssertEqual(deviceOrientation, .landscapeRight)
        }
        XCTAssertEqual(writes, 4)
        for path in ["/orientation", "/state", "/health", "/select"] {
            let reply = session.handle(Self.request(path, json: ["orientation": "portrait"], token: "wrong"))
            XCTAssertEqual(reply.status, 403)
        }
        XCTAssertEqual(writes, 4)
        let readback = session.handle(Self.request("/state"))
        XCTAssertEqual(readback.status, 200)
        XCTAssertTrue((readback.body["observed"] as? [String: Any])?["app"] is NSNull)
        let health = session.handle(Self.request("/health"))
        XCTAssertEqual(health.body["runnerRevision"] as? String, AppSession.revision)
        XCTAssertEqual(health.body["protocolVersion"] as? Int, 3)
    }

    @MainActor
    func testPassiveSelectionAndReadback() throws {
        let app = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        let before = app.state
        let session = AppSession(token: "test")
        XCTAssertEqual(session.handle(Self.request("/select", json: ["bundleID": "com.apple.Preferences"])).status, 200)
        XCTAssertEqual(session.handle(Self.request("/health")).status, 200)
        let reply = session.handle(Self.request("/state"))
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(app.state, before, "selection and observation must not launch or activate")
        let geometry = session.handle(Self.request("/geometry"))
        XCTAssertEqual(geometry.status, 200)
        XCTAssertEqual(geometry.body["interfaceOrientation"] as? String, "unknown")
        XCTAssertEqual(app.state, before, "geometry must not launch or activate")
        let target = XCUIApplication(bundleIdentifier: "com.cocoanetics.loupe.examples.taskdemo")
        let targetBefore = target.state
        XCTAssertEqual(session.handle(Self.request("/geometry", json: [
            "bundleID": "com.cocoanetics.loupe.examples.taskdemo"
        ])).status, 200)
        XCTAssertEqual(target.state, targetBefore, "bundle-specific geometry is passive")
        XCTAssertEqual(session.handle(Self.request("/health")).body["bundleID"] as? String, "com.apple.Preferences")
        let observed = try XCTUnwrap(reply.body["observed"] as? [String: Any])
        let selected = try XCTUnwrap(observed["app"] as? [String: Any])
        XCTAssertEqual(selected["interfaceOrientation"] as? String, "unknown")
        if before != .runningForeground {
            XCTAssertEqual((selected["geometry"] as? [String: Any])?["available"] as? Bool, false)
        }
    }

    /// Finite real-device readbacks, independent of app selection. Run on iPhone and iPad.
    @MainActor
    func testDeviceOrientationReadback() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        let session = AppSession(token: "test")
        for name in ["portrait", "portrait-upside-down", "landscape-left", "landscape-right", "landscape-right"] {
            let reply = session.handle(Self.request("/orientation", json: ["orientation": name]))
            XCTAssertEqual(reply.status, 200)
            let observed = try XCTUnwrap(reply.body["observed"] as? [String: Any])
            XCTAssertEqual(observed["deviceOrientation"] as? String, name)
            XCTAssertTrue(observed["app"] is NSNull)
        }
    }

    private static func request(
        _ path: String, json: [String: Any] = [:], token: String = "test"
    ) -> Request {
        Request(headerText: "POST \(path) HTTP/1.1\r\nx-loupe-token: \(token)",
                body: try! JSONSerialization.data(withJSONObject: json))
    }
}

/// Finite tests selected independently of the long-lived testServe session.
final class BridgeCoordinateDeliveryTests: XCTestCase {
    private let targetID = "com.cocoanetics.loupe.examples.taskdemo"

    @MainActor
    func testMultiDisplayRejectionNeverInvokesInputIncludingAwayAndBack() throws {
        var screens = 2
        let session = AppSession(token: "test", readScreenCount: { screens })
        func request(_ path: String, _ body: [String: Any] = [:]) -> Request {
            Request(headerText: "POST \(path) HTTP/1.1\r\nx-loupe-token: test",
                    body: try! JSONSerialization.data(withJSONObject: body))
        }
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        for count in [2, 1, 2, 1] {
            screens = count
            for path in ["/geometry", "/describe"] {
                XCTAssertEqual(session.handle(request(path)).status, 400)
            }
            for kind in ["tap", "press", "doubleTap", "longPress", "swipe", "tapAndType", "type", "key"] {
                let reply = session.handle(request("/act", ["kind": kind, "x": 1.0, "y": 1.0,
                    "dx": 1.0, "dy": 1.0, "text": "test", "key": "return",
                    "coordinateSpace": "screenPoints", "geometryToken": "old"]))
                XCTAssertEqual(reply.status, 400, kind)
                XCTAssertTrue((reply.body["error"] as? String)?.contains("unverified display") == true)
                XCTAssertEqual(session.inputInvocations, 0)
            }
        }
    }

    @MainActor
    func testInputIncludesClosedWindowAndDisplayEdges() {
        for bounds in [CGRect(x: 420, y: 80, width: 400, height: 600),
                       CGRect(x: 0, y: 0, width: 1024, height: 1366)] {
            for point in [CGPoint(x: bounds.minX, y: bounds.minY),
                          CGPoint(x: bounds.maxX, y: bounds.midY),
                          CGPoint(x: bounds.midX, y: bounds.maxY),
                          CGPoint(x: bounds.maxX, y: bounds.maxY)] {
                XCTAssertTrue(AppSession.containsInputPoint(point, in: bounds))
            }
            XCTAssertFalse(AppSession.containsInputPoint(CGPoint(x: bounds.maxX + 0.01, y: bounds.midY), in: bounds))
            XCTAssertFalse(AppSession.containsInputPoint(CGPoint(x: bounds.midX, y: bounds.maxY + 0.01), in: bounds))
        }
        XCTAssertFalse(AppSession.containsInputPoint(.zero, in: .zero))
    }

    @MainActor
    func testEqualSizeKeyboardWindowsKeepOneSignature() throws {
        let full = ["x": 0.0, "y": 0.0, "width": 402.0, "height": 874.0]
        var half = full
        half["width"] = 201
        func window(_ index: Int, _ hittable: Bool, _ frame: [String: Double]) -> [String: Any] {
            ["id": "window-\(index)", "identifier": "", "frame": frame,
             "visibleBounds": hittable ? frame as Any : NSNull(), "isHittable": hittable]
        }
        XCTAssertTrue(AppSession.sameBounds([window(0, true, full), window(2, true, full)]))
        XCTAssertFalse(AppSession.sameBounds([window(0, true, full), window(1, true, half)]))
        // The keyboard window turns hittable while it settles; window-0 stays selected.
        let settling: [String: Any] = [
            "status": "ready", "selectedWindowID": "window-0",
            "windows": [window(0, true, full), window(1, false, full), window(2, false, full)]
        ]
        var settled = settling
        settled["windows"] = [window(0, true, full), window(1, false, full), window(2, true, full)]
        XCTAssertEqual(try AppSession.signature(settling), try AppSession.signature(settled))
    }

    @MainActor
    func testGeometryRejectsStaleSelection() throws {
        let session = AppSession(token: "test")
        _ = session.handle(request("/select", ["bundleID": "com.apple.springboard"]))
        let geometry = session.handle(request("/geometry"))
        let token = try XCTUnwrap(geometry.body["token"] as? String)
        _ = session.handle(request("/select", ["bundleID": "com.apple.Preferences"]))
        let reply = session.handle(request("/act", ["kind": "tap", "x": 620, "y": 380,
                                                    "coordinateSpace": "screenPoints", "geometryToken": token]))
        XCTAssertEqual(reply.status, 400)
        XCTAssertTrue((reply.body["error"] as? String)?.contains("stale geometry") == true)
    }

    @MainActor
    func testLiveAnchorIsSubtractedExactlyOnce() throws {
        let original = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let root = app.coordinate(withNormalizedOffset: .zero)
        // A deliberately offset real XCUI anchor catches zero and double subtraction
        // even on a full-screen device, without sending any touches.
        for origin in [CGPoint(x: 420, y: 80), CGPoint(x: 20, y: 120)] {
            let anchor = root.withOffset(CGVector(dx: origin.x, dy: origin.y))
            let delivered = AppSession.screenCoordinate(CGPoint(x: 620, y: 380), anchor: anchor, origin: origin)
            XCTAssertEqual(delivered.screenPoint.x, 620, accuracy: 0.01)
            XCTAssertEqual(delivered.screenPoint.y, 380, accuracy: 0.01)
        }
    }

    /// Install Examples/TaskDemo on the dedicated simulator before running this case.
    @MainActor
    func testTargetControlChangesThroughActionHandler() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        app.launch()
        defer { app.terminate() }
        let session = AppSession(token: "test")
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        let geometry = session.handle(request("/geometry"))
        XCTAssertEqual(geometry.body["status"] as? String, "ready", "\(geometry.body)")
        XCTAssertEqual((geometry.body["scaleVerification"] as? [String: Any])?["verified"] as? Bool, true)
        let metadata = XCTAttachment(data: try JSONSerialization.data(withJSONObject: geometry.body),
                                     uniformTypeIdentifier: "public.json")
        metadata.name = "target-geometry"
        metadata.lifetime = .keepAlways
        add(metadata)
        try addTask(app, session: session)
    }

    @MainActor
    func testDeliveryObservedRotationCannotReviveToken() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        app.launch()
        defer { app.terminate() }
        var orientation: UIDeviceOrientation = .portrait
        let session = AppSession(token: "test", readOrientation: { orientation })
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        let result = session.handle(request("/geometry"))
        XCTAssertEqual(result.body["status"] as? String, "ready")
        let token = try XCTUnwrap(result.body["token"] as? String)
        let body: [String: Any] = ["kind": "tap", "x": 100.0, "y": 100.0,
            "coordinateSpace": "screenPoints", "geometryToken": token]
        orientation = .landscapeLeft
        XCTAssertEqual(session.handle(request("/act", body)).status, 400)
        orientation = .portrait
        XCTAssertEqual(session.handle(request("/act", body)).status, 400)
        XCTAssertEqual(session.inputInvocations, 0)
    }

    @MainActor
    func testTapAndTypeAfterKeyboardScrollsField() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        app.launchArguments = ["-loupe-keyboard-scroll"]
        app.launch()
        defer { app.terminate() }
        let session = AppSession(token: "test")
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        try deliver(app.buttons["add-task"], kind: "tap", session: session)
        let field = app.textFields["new-title"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        let before = field.frame
        try deliver(field, kind: "tapAndType", session: session, text: "After keyboard scroll")
        XCTAssertEqual(field.value as? String, "After keyboard scroll")
        XCTAssertFalse(field.frame.contains(CGPoint(x: before.midX, y: before.midY)),
                       "fixture must exercise movement away from the original touch point")
    }

    /// A window with a running clock in it never stays the same between describing and touching.
    /// What counts is whether the element is still there.
    @MainActor
    func testTouchGetsThroughWhileTheWindowChanges() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        app.launch()
        defer { app.terminate() }
        let session = AppSession(token: "test")
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        let button = try describe(app.buttons["add-task"], session: session)
        let filter = app.buttons["Done"]
        filter.tap()
        XCTAssertTrue(filter.isSelected, "the window has to show something else now")
        try touch(button, kind: "tap", session: session)
        XCTAssertTrue(app.textFields["new-title"].waitForExistence(timeout: 5))
    }

    /// The keyboard has a window of its own, over the whole display. In its middle is the app.
    @MainActor
    func testKeyOfTheKeyboardIsTapped() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        app.launch()
        defer { app.terminate() }
        let session = AppSession(token: "test")
        XCTAssertEqual(session.handle(request("/select", ["bundleID": targetID])).status, 200)
        try deliver(app.buttons["add-task"], kind: "tap", session: session)
        try deliver(app.textFields["new-title"], kind: "tap", session: session)
        let key = app.keys.matching(NSPredicate(format: "label ==[c] 'k'")).firstMatch
        try XCTSkipUnless(key.waitForExistence(timeout: 5), "needs the keyboard on the screen")
        try deliver(key, kind: "tap", session: session)
        XCTAssertEqual((app.textFields["new-title"].value as? String)?.lowercased(), "k")
    }

    /// Legacy passive consumer of an externally arranged TaskDemo beside Settings.
    /// This never launches or activates either app. HeadlessIPadAuditTests now
    /// establishes and tests its own arrangement in one finite session; do not
    /// expect its restored full-screen teardown to hand a narrow layout to this case.
    @MainActor
    func testPartialWindowProtectsNeighbor() throws {
        let app = XCUIApplication(bundleIdentifier: targetID)
        let neighbor = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        try XCTSkipUnless(app.state == .runningForeground && neighbor.state == .runningForeground,
                          "requires TaskDemo and Settings visible together on a dedicated iPad")
        let session = AppSession(token: "test")
        _ = session.handle(request("/select", ["bundleID": targetID]))
        let geometry = session.handle(request("/geometry"))
        let windows = try XCTUnwrap(geometry.body["windows"] as? [[String: Any]])
        let selected = try XCTUnwrap(windows.first { $0["id"] as? String == geometry.body["selectedWindowID"] as? String })
        let frame = try XCTUnwrap(selected["frame"] as? [String: Double])
        try XCTSkipUnless((frame["x"] ?? 0) > 0 || (frame["y"] ?? 0) > 0,
                          "requires a partial-screen window with a nonzero origin")
        let sentinel = neighbor.switches.firstMatch
        try XCTSkipUnless(sentinel.exists && sentinel.isHittable, "Settings must expose a visible neighboring switch")
        let prior = try XCTUnwrap(sentinel.value as? String)
        let before = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        before.name = "partial-window-before"
        before.lifetime = .keepAlways
        add(before)
        try addTask(app, session: session)
        XCTAssertEqual(sentinel.value as? String, prior, "neighboring app must not receive the target touch")
        let after = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        after.name = "partial-window-after"
        after.lifetime = .keepAlways
        add(after)
        let metadata = XCTAttachment(data: try JSONSerialization.data(withJSONObject: geometry.body),
                                     uniformTypeIdentifier: "public.json")
        metadata.name = "partial-window-geometry"
        metadata.lifetime = .keepAlways
        add(metadata)
    }

    @MainActor
    private func addTask(_ app: XCUIApplication, session: AppSession) throws {
        let title = "Coordinate delivery \(UUID().uuidString.prefix(8))"
        try deliver(app.buttons["add-task"], kind: "tap", session: session)
        XCTAssertTrue(app.textFields["new-title"].waitForExistence(timeout: 5), "target Add Task control must change")
        try deliver(app.textFields["new-title"], kind: "tapAndType", session: session, text: title)
        XCTAssertEqual(app.textFields["new-title"].value as? String, title)
        try deliver(app.buttons["save-task"], kind: "tap", session: session)
        XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 5), "the intended app must contain the new task")
    }

    @MainActor
    private func deliver(_ element: XCUIElement, kind: String, session: AppSession, text: String = "") throws {
        try touch(try describe(element, session: session), kind: kind, session: session, text: text)
    }

    /// The element as the host refers to it once it has described the app.
    @MainActor
    private func describe(_ element: XCUIElement, session: AppSession) throws -> [String: Any] {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        let roots = try XCTUnwrap(session.handle(request("/describe")).body["roots"] as? [[String: Any]])
        let nodes = roots.flatMap { DescribedTree.flattened($0) }
        var described = try XCTUnwrap(nodes.first {
            $0["identifier"] as? String ?? "" == element.identifier && $0["label"] as? String ?? "" == element.label
        })
        described["children"] = nil
        described["rowLabels"] = DescribedTree.rowLabels(containing: described["id"] as? String, in: nodes)
        described["x"] = Double(element.frame.midX)
        described["y"] = Double(element.frame.midY)
        return described
    }

    @MainActor
    private func touch(
        _ described: [String: Any], kind: String, session: AppSession, text: String = ""
    ) throws {
        let x = try XCTUnwrap(described["x"] as? Double)
        let y = try XCTUnwrap(described["y"] as? Double)
        let elsewhere = described.merging(["y": y + 5000]) { $1 }
        XCTAssertEqual(session.handle(request("/geometry", ["element": elsewhere])).status, 400,
                       "the element is not at that point")
        let geometry = session.handle(request("/geometry", ["element": described]))
        XCTAssertEqual(geometry.status, 200, "\(geometry.body)")
        let token = try XCTUnwrap(geometry.body["token"] as? String)
        // Missing/old coordinate contracts must fail before a touch is delivered.
        XCTAssertEqual(session.handle(request("/act", ["kind": kind, "x": x, "y": y])).status, 400)
        let reply = session.handle(request("/act", ["kind": kind, "x": x, "y": y,
                                                    "coordinateSpace": "screenPoints", "geometryToken": token,
                                                    "text": text]))
        XCTAssertEqual(reply.status, 200, "\(reply.body)")
    }

    private func request(_ path: String, _ body: [String: Any] = [:]) -> Request {
        Request(headerText: "POST \(path) HTTP/1.1\r\nx-loupe-token: test",
                body: try! JSONSerialization.data(withJSONObject: body))
    }
}

/// Scoped identity audit. Run separately from testServe, once per prepared posture.
/// Does not infer host identity from screenshot extent or query ordering.
final class DisplayMappingAuditTests: XCTestCase {
    @MainActor
    func testRecordTargetAndScreens() throws {
        let app = XCUIApplication(bundleIdentifier: "com.cocoanetics.loupe.examples.taskdemo")
        app.launchArguments = ["-loupe-audit"]
        app.launch()
        defer { app.terminate() }
        let probe = app.otherElements["audit-scene"]
        XCTAssertTrue(probe.waitForExistence(timeout: 10))
        let value = try XCTUnwrap(probe.value as? String)
        let target = try JSONSerialization.jsonObject(with: Data(value.utf8))
        // XCUIScreen has no public ID/UUID or target-window membership property.
        let screens: [[String: Any]] = XCUIScreen.screens.map { screen in
            let image = screen.screenshot().image
            return ["processLocalObject": String(describing: ObjectIdentifier(screen)),
                    "isMain": screen === XCUIScreen.main,
                    "imageWidth": image.size.width, "imageHeight": image.size.height,
                    "imageScale": image.scale, "hostDisplayIdentity": NSNull()]
        }
        let receipt: [String: Any] = [
            "runtime": ProcessInfo.processInfo.operatingSystemVersionString,
            "targetProbe": target, "xcuiActiveScreens": screens,
            "targetWindowFrames": app.windows.allElementsBoundByIndex.map { NSCoder.string(for: $0.frame) },
            "mappingStatus": "unsupported", "hostAssociationProven": false
        ]
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: receipt, options: .sortedKeys),
                                       uniformTypeIdentifier: "public.json")
        attachment.name = "display-mapping-observation"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Finite native audits; never select together with testServe. See Docs/simulator-audits.md.
final class HeadlessIPadAuditTests: XCTestCase {
    /// Explicit fixture preparation after a fresh boot reports .unknown. This
    /// establishes a known portrait baseline; it does not claim to restore an
    /// unknown prior orientation or audit a narrow window. Select separately.
    @MainActor
    func testEstablishPortraitBaseline() throws {
        let prior = XCUIDevice.shared.orientation
        if prior == .unknown { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue([UIDeviceOrientation.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight]
            .contains(XCUIDevice.shared.orientation), "baseline must be a known settable orientation")
        let metadata = XCTAttachment(string: "prior=\(prior.rawValue); baseline=\(XCUIDevice.shared.orientation.rawValue); "
                                     + "fixture preparation only; no narrow audit or restoration claim")
        metadata.name = "dedicated-orientation-baseline"
        metadata.lifetime = .keepAlways
        add(metadata)
    }

    @MainActor
    func testResponsiveAudit() throws {
        executionTimeAllowance = 600
        try responsiveAudit()
    }

    /// Establish a known Windowed Apps baseline within this session. LIFO teardown
    /// verifies its restoration first, then restores the simulator's original mode.
    @MainActor
    func testResponsiveAuditFromWindowedMode() throws {
        executionTimeAllowance = 900
        let baseline = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try baseline.restore("baseline-restored") }
        try baseline.prepareWindowedBaseline()
        try responsiveAudit()
    }

    @MainActor
    private func responsiveAudit() throws {
        let audit = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try audit.restore() }
        let session = AppSession(token: "audit")
        _ = session.handle(Request(headerText: "POST /select HTTP/1.1\r\nx-loupe-token: audit",
                                     body: try JSONSerialization.data(withJSONObject: ["bundleID": audit.targetID])))
        // Exercise the compiled production geometry-token and screen-point input path
        // in this same session, while both apps are still arranged and visible.
        try audit.run { element in
            let frame = element.frame
            let geometry = session.handle(Request(headerText: "POST /geometry HTTP/1.1\r\nx-loupe-token: audit",
                                                  body: Data()))
            let token = try XCTUnwrap(geometry.body["token"] as? String)
            let body: [String: Any] = ["kind": "tap", "x": frame.midX, "y": frame.midY,
                                       "coordinateSpace": "screenPoints", "geometryToken": token]
            let reply = session.handle(Request(headerText: "POST /act HTTP/1.1\r\nx-loupe-token: audit",
                                                body: try JSONSerialization.data(withJSONObject: body)))
            try audit.require(reply.status == 200, "bridge input rejected: \(reply.body)")
        }
    }

    @MainActor
    func testRefusedNarrowSizing() throws {
        executionTimeAllowance = 300
        let audit = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try audit.restore() }
        try audit.runRefusal()
    }

    /// Deterministic guard: a dispatched gesture, unchanged frame, or cropped image
    /// cannot satisfy the live narrow-window criterion.
    func testNarrowCriterion() {
        let full = CGRect(x: 0, y: 0, width: 1180, height: 820)
        let narrow = CGRect(x: 24, y: 70, width: 375, height: 606)
        XCTAssertTrue(NativeIPadAudit.isNarrow(narrow, comparedTo: full))
        XCTAssertFalse(NativeIPadAudit.isNarrow(full, comparedTo: full))
        XCTAssertFalse(NativeIPadAudit.isNarrow(narrow, comparedTo: narrow))
        XCTAssertFalse(NativeIPadAudit.isNarrow(CGRect(x: 24, y: 70, width: 700, height: 606), comparedTo: full))
        XCTAssertFalse(NativeIPadAudit.isNarrow(.zero, comparedTo: full))
    }

    func testRefusalRequiresObservedMinimum() {
        let full = CGRect(x: 0, y: 0, width: 1180, height: 820)
        func accepted(_ width: CGFloat, minimum: CGFloat = 700, baseline: CGRect? = nil) -> Bool {
            NativeIPadAudit.isMinimumWidthRefusal(CGRect(x: 240, y: 50, width: width, height: 606),
                                                  comparedTo: baseline ?? full, minimumWidth: minimum)
        }
        XCTAssertTrue(accepted(700))
        XCTAssertTrue(accepted(700.5)) // Allow sub-point measurement rounding.
        XCTAssertFalse(accepted(1180)) // A missed handle must not prove refusal.
        XCTAssertFalse(accepted(900)) // A partial resize has not reached the limit.
        XCTAssertFalse(accepted(699))
        XCTAssertFalse(accepted(375))
        XCTAssertFalse(accepted(700, baseline: CGRect(x: 0, y: 0, width: 700, height: 820)))
        XCTAssertFalse(accepted(700, minimum: .nan))
    }

    @MainActor
    func testScreenshotExtentIncludesImageOrientation() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 200), format: format).image { _ in }
        let pixels = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(AppSession.screenshotPixelSize(UIImage(cgImage: pixels, scale: 2, orientation: .up)),
                       CGSize(width: 100, height: 200))
        for orientation: UIImage.Orientation in [.left, .right, .leftMirrored, .rightMirrored] {
            XCTAssertEqual(AppSession.screenshotPixelSize(UIImage(cgImage: pixels, scale: 2, orientation: orientation)),
                           CGSize(width: 200, height: 100))
        }
    }
}

/// Complete native recipe, also reproduced in Docs/simulator-audits.md.
/// Only the optional input closure above depends on Loupe's compiled bridge.
@MainActor
private final class NativeIPadAudit {
    let targetID = "com.cocoanetics.loupe.examples.taskdemo"
    private let test: XCTestCase
    private let app = XCUIApplication(bundleIdentifier: "com.cocoanetics.loupe.examples.taskdemo")
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let modePrefix = "com.apple.settings.multitaskingAndGestures."
    private var originalOrientation: UIDeviceOrientation?
    private var originalMode: String?
    private var originalFrame: CGRect?
    private var originalInterfaceOrientation: String?
    private var changedMode = false
    private var requested = "unchanged"

    init(test: XCTestCase) { self.test = test }

    struct Unverified: Error, CustomStringConvertible {
        let description: String
    }

    func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            attach("unsupported", string: "requested=\(requested); actual=\(name(XCUIDevice.shared.orientation)); \(message)")
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "unsupported-full-display"
            screenshot.lifetime = .keepAlways
            test.add(screenshot)
            throw Unverified(description: "UNVERIFIED/UNSUPPORTED: " + message)
        }
    }

    nonisolated static func isNarrow(_ frame: CGRect, comparedTo full: CGRect) -> Bool {
        !frame.isEmpty && !frame.isInfinite && !frame.isNull
            && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) && frame.width <= 600
            && frame.width < full.width - 1 && (frame.minX > 0 || frame.minY > 0)
    }

    func run(input: ((XCUIElement) throws -> Void)? = nil) throws {
        try prepare()
        for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight] {
            try rotate(orientation)
            let info = try scene()
            // Device and interface landscape names are opposite (physical vs content rotation).
            let expected = orientation == .landscapeLeft ? "landscape-right" :
                orientation == .landscapeRight ? "landscape-left" : "portrait"
            try require(info["interfaceOrientation"] as? String == expected, "target refused \(expected) rotation")
            try capture("full-\(requested)")
        }
        // The verified corner recipe uses physical landscape-left. Both landscape
        // directions above are independently captured; they are not inferred.
        try rotate(.landscapeLeft)
        let full = try stable(app)
        try require(app.staticTexts.matching(identifier: "empty-detail").firstMatch.isHittable,
                    "fixture must start with two-column detail")
        try resize(app)
        try require(Self.isNarrow(try stable(app), comparedTo: full), "target refused actual width <=600pt")
        try require((try scene()["sceneWidth"] as? Double ?? .infinity) <= 600,
                    "narrow XCUI bounds must represent the real target scene, not an app-switcher thumbnail")

        // Settings stays visible as a neighbor; no second runner or window handoff.
        settings.activate()
        try resize(settings)
        try require(try stable(settings).width <= 600, "Settings refused narrow neighbor sizing")
        for side in ["left", "right"] {
            let display = try displayFrame()
            let settingsFrame = try stable(settings)
            try move(settings, x: side == "left" ? display.width - settingsFrame.width - 70 : 70, y: 100)
            app.activate()
            let targetFrame = try stable(app)
            try require(targetFrame.width <= 600, "target activation lost narrow size")
            try move(app, x: side == "left" ? 70 : display.width - targetFrame.width - 70, y: 100)
            let frame = try stable(app)
            let neighbor = try stable(settings)
            try require(Self.isNarrow(frame, comparedTo: full), "narrow arrangement lost: \(frame)")
            try require(frame.minX > 0 && frame.minY > 0, "requires nonzero x and y origins")
            try require(side == "left" ? frame.midX < display.midX : frame.midX > display.midX,
                        "window did not move to requested side")
            try require(!frame.intersects(neighbor), "neighbor must be visible without overlap")
            let sentinels = settings.switches.allElementsBoundByIndex.filter { $0.isHittable }
            try require(!sentinels.isEmpty, "no visible neighboring Settings switches")
            let prior = sentinels.map { $0.value as? String ?? "unknown" }
            try require(prior.allSatisfy { ["0", "1"].contains($0) }, "neighbor switch values unavailable")
            try require(try scene()["horizontalSizeClass"] as? String == "compact", "fixture did not adapt")
            try require(!app.staticTexts.matching(identifier: "empty-detail").firstMatch.isHittable, "detail did not collapse")
            try capture("narrow-\(side)-before")
            let tap = input ?? { element in
                let rect = element.frame
                self.coordinate(self.app, CGPoint(x: rect.midX, y: rect.midY)).tap()
            }
            try require(app.buttons["Done"].isHittable, "responsive filter must be actionable")
            try tap(app.buttons["Done"])
            try require(!app.buttons["task-1"].exists && app.buttons["task-4"].exists,
                        "target filter did not change")
            try tap(app.buttons["All"])
            try require(app.buttons["task-1"].waitForExistence(timeout: 5), "target filter did not restore")
            try require(sentinels.map { $0.value as? String ?? "unknown" } == prior, "neighbor switches changed")
            try require(sentinels.allSatisfy(\.isHittable), "neighbor switches lost visibility")
            try require(try stable(settings) == neighbor, "neighbor bounds changed during target inputs")
            try capture("narrow-\(side)-after", extra: ["neighborFrame": rect(neighbor),
                                                       "neighborSwitchesBefore": prior,
                                                       "neighborSwitchesAfter": sentinels.map { $0.value as? String ?? "unknown" }])
        }
    }

    // A no-op or a merely partial resize is unverified, not proof that the app
    // enforced its restriction. Require a reduction to the reported minimum.
    nonisolated static func isMinimumWidthRefusal(_ frame: CGRect, comparedTo full: CGRect,
                                                 minimumWidth: CGFloat) -> Bool {
        [frame, full].allSatisfy { rect in
            !rect.isEmpty && !rect.isInfinite && !rect.isNull
                && [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite)
        } && minimumWidth.isFinite && minimumWidth >= 700
            && frame.width < full.width - 1
            && frame.width >= minimumWidth && frame.width <= minimumWidth + 1
    }

    func runRefusal() throws {
        try prepare()
        try rotate(.landscapeLeft)
        app.terminate()
        app.launchArguments = ["-loupe-audit", "-loupe-audit-minimum"]
        app.launch()
        let full = try stable(app)
        let info = try scene()
        let minimum = CGFloat(info["minimumWidth"] as? Double ?? 0)
        try require(info["resizingSupported"] as? Bool == true && minimum.isFinite && minimum >= 700,
                    "runtime does not expose app-owned minimum sizing")
        try resize(app)
        let actual = try stable(app)
        try require(Self.isMinimumWidthRefusal(actual, comparedTo: full, minimumWidth: minimum),
                    "resize did not reach reported minimum \(minimum)pt from \(full) to \(actual); refusal is unverified")
        try capture("refused-narrow", extra: ["outcome": "unsupported-narrow-sizing", "before": rect(full),
                                             "observedMinimumWidth": minimum])
    }

    private func prepare() throws {
        try require(UIDevice.current.userInterfaceIdiom == .pad, "requires dedicated iPad simulator")
        let orientation = XCUIDevice.shared.orientation
        try require([.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight].contains(orientation),
                    "initial device orientation must be known")
        originalOrientation = orientation
        app.launchArguments = ["-loupe-audit"]
        app.launch()
        let initial = try stable(app)
        try require(initial == displayFrame(), "requires full-screen initial target; actual \(initial), display \(displayFrame())")
        originalFrame = initial
        originalInterfaceOrientation = try scene()["interfaceOrientation"] as? String
        try openModes()
        let modes = ["fullScreenApps", "windowedApps", "stageManager"].filter { settings.buttons[modePrefix + $0].isSelected }
        try require(modes.count == 1 && modes[0] != "stageManager", "unknown mode or Stage Manager is outside this recipe")
        originalMode = modes[0]
        try require(try stable(settings) == displayFrame(), "Settings must also start full screen")
        // Mark before the tap so cleanup also runs if verification fails after a mutation.
        changedMode = true
        try setMode("windowedApps")
        app.activate()
        try capture("initial", extra: ["originalMode": modes[0]])
    }

    func prepareWindowedBaseline() throws {
        try prepare()
        try fullScreen(app, id: targetID)
        try fullScreen(settings, id: "com.apple.Preferences")
        app.activate()
        try capture("windowed-baseline", extra: ["baselineMode": "windowedApps"])
    }

    func restore(_ label: String = "restored") throws {
        guard changedMode, let originalMode, let originalOrientation else { return }
        do {
            // Mode changes preserve remembered sizes. Explicitly zoom both known
            // audit windows before restoring the saved mode, then verify again.
            try fullScreen(app, id: targetID)
            try fullScreen(settings, id: "com.apple.Preferences")
            try openModes()
            try setMode("fullScreenApps")
            XCUIDevice.shared.orientation = originalOrientation
            requested = name(originalOrientation)
            _ = try stable(settings)
            try setMode(originalMode)
            try require(try stable(settings) == displayFrame(), "Settings full-screen restoration failed")
            app.terminate()
            app.launchArguments = ["-loupe-audit"]
            app.launch()
            try require(XCUIDevice.shared.orientation == originalOrientation, "device orientation restoration failed")
            try require(try stable(app) == originalFrame, "target full-screen restoration failed")
            try require(try scene()["interfaceOrientation"] as? String == originalInterfaceOrientation,
                        "target interface orientation restoration failed")
            try capture(label, extra: ["restoredMode": originalMode, "cleanup": "passed"])
        } catch {
            attach("cleanup-failure", string: "\(error)\n\(settings.debugDescription)\n\(app.debugDescription)")
            XCTFail("CLEANUP FAILURE (separate from audit outcome): \(error)")
            throw error
        }
    }

    private func openModes() throws {
        settings.activate()
        let choice = settings.buttons[modePrefix + "windowedApps"]
        if !choice.exists {
            let row = settings.buttons["com.apple.settings.multitaskingAndGestures"]
            try require(row.waitForExistence(timeout: 10) && row.isHittable, "Multitasking & Gestures is inaccessible")
            row.tap()
        }
        try require(choice.waitForExistence(timeout: 5), "Windowed Apps control unavailable")
    }

    private func fullScreen(_ target: XCUIApplication, id: String) throws {
        target.activate()
        if try stable(target) == displayFrame() { return }
        let zoom = springboard.otherElements["window-controls:" + id].buttons["Zoom-button"]
        if !zoom.exists {
            let controls = springboard.buttons["window-controls:" + id]
            try require(controls.waitForExistence(timeout: 5) && controls.isHittable, "window controls unavailable for \(id)")
            controls.tap()
        }
        try require(zoom.waitForExistence(timeout: 5) && zoom.isHittable, "public Zoom control unavailable for \(id)")
        zoom.tap()
        try require(try stable(target) == displayFrame(), "public Zoom did not restore full screen for \(id)")
    }

    private func setMode(_ mode: String) throws {
        let control = settings.buttons[modePrefix + mode]
        try require(control.exists && control.isHittable, "multitasking control inaccessible: \(mode)")
        if !control.isSelected { control.tap() }
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: control)
        try require(XCTWaiter.wait(for: [selected], timeout: 8) == .completed,
                    "multitasking mode did not change to \(mode)")
        _ = try stable(settings)
    }

    private func rotate(_ orientation: UIDeviceOrientation) throws {
        requested = name(orientation)
        XCUIDevice.shared.orientation = orientation
        try require(XCUIDevice.shared.orientation == orientation, "device orientation request refused")
        _ = try stable(app)
    }

    private func resize(_ target: XCUIApplication) throws {
        let before = try stable(target)
        // Public lower-right corner gesture measured in screen points. This is an
        // attempted user operation; only subsequent live bounds can establish success.
        coordinate(target, CGPoint(x: before.maxX - 4, y: before.maxY - 4))
            .press(forDuration: 0.1, thenDragTo: coordinate(target, CGPoint(x: before.minX + 480, y: before.minY + 650)))
        let after = try stable(target)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "corner-resize"
        screenshot.lifetime = .keepAlways
        test.add(screenshot)
        attach("corner-resize-bounds", string: "before=\(before); after=\(after)")
        attach("window-controls", string: springboard.debugDescription)
    }

    private func move(_ target: XCUIApplication, x: CGFloat, y: CGFloat) throws {
        let frame = try stable(target)
        let start = CGPoint(x: frame.midX, y: frame.minY + 32)
        coordinate(target, start).press(forDuration: 0.1,
            thenDragTo: coordinate(target, CGPoint(x: x + frame.width / 2, y: y + 32)))
        let after = try stable(target)
        attach("move-bounds", string: "before=\(frame); after=\(after)")
    }

    private func coordinate(_ target: XCUIApplication, _ point: CGPoint) -> XCUICoordinate {
        let anchor = target.coordinate(withNormalizedOffset: .zero)
        // Element.frame and offset vectors use oriented screen points. In landscape
        // anchor.screenPoint can instead be in fixed portrait display coordinates.
        let origin = target.frame.origin
        return anchor.withOffset(CGVector(dx: point.x - origin.x, dy: point.y - origin.y))
    }

    private func stable(_ target: XCUIApplication) throws -> CGRect {
        let deadline = Date().addingTimeInterval(10)
        var prior = CGRect.null
        var count = 0
        while Date() < deadline {
            let frame = target.windows.firstMatch.frame
            if !frame.isEmpty && !frame.isInfinite && !frame.isNull && frame == prior { count += 1 } else { count = 0 }
            if count >= 3 { return frame }
            prior = frame
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Unverified(description: "app window did not stabilize: \(target.debugDescription)")
    }

    private func scene() throws -> [String: Any] {
        let probe = app.otherElements["audit-scene"]
        try require(probe.waitForExistence(timeout: 5), "target scene diagnostics unavailable")
        let value = try XCTUnwrap(probe.value as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    private func targetScale(_ info: [String: Any]) throws -> Double {
        let scale = try XCTUnwrap(info["screenScale"] as? Double, "target screen scale unavailable")
        try require(scale.isFinite && scale > 0, "target screen scale is invalid")
        return scale
    }

    private func displayFrame() throws -> CGRect {
        let scale = try targetScale(scene())
        let image = XCUIScreen.main.screenshot().image
        return CGRect(x: 0, y: 0, width: image.size.width * image.scale / scale,
                      height: image.size.height * image.scale / scale)
    }

    private func capture(_ label: String, extra: [String: Any] = [:]) throws {
        let before = try stable(app)
        let beforeApp = app.frame
        let info = try scene()
        try require(abs((info["sceneWidth"] as? Double ?? 0) - before.width) < 0.5
                    && abs((info["sceneHeight"] as? Double ?? 0) - before.height) < 0.5,
                    "target scene and XCUI window bounds disagree")
        let screenshot = XCUIScreen.main.screenshot()
        let pixels = try XCTUnwrap(screenshot.image.cgImage)
        try require(try stable(app) == before && app.frame == beforeApp, "bounds changed during \(label) capture")
        try require(try scene()["interfaceOrientation"] as? String == info["interfaceOrientation"] as? String,
                    "target rotated during capture")
        let shot = XCTAttachment(screenshot: screenshot)
        shot.name = label
        shot.lifetime = .keepAlways
        test.add(shot)
        var metadata: [String: Any] = [
            "device": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
            "runtime": ProcessInfo.processInfo.operatingSystemVersionString,
            "testBuild": Bundle(for: HeadlessIPadAuditTests.self).infoDictionary ?? [:],
            "locale": Locale.current.identifier, "requestedDeviceOrientation": requested,
            "actualDeviceOrientation": name(XCUIDevice.shared.orientation),
            "appFrame": rect(beforeApp), "windowFrame": rect(before), "targetScene": info,
            "screenshotPixels": ["width": screenshot.image.size.width * screenshot.image.scale,
                                  "height": screenshot.image.size.height * screenshot.image.scale],
            "rawCGImagePixels": ["width": pixels.width, "height": pixels.height],
            "screenshotImageOrientation": screenshot.image.imageOrientation.rawValue,
            "scale": try targetScale(info), "boundsVerifiedBeforeAndAfter": true
        ]
        metadata.merge(extra) { _, new in new }
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]),
                                       uniformTypeIdentifier: "public.json")
        attachment.name = label + "-metadata"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }

    private func attach(_ label: String, string: String) {
        let attachment = XCTAttachment(string: string)
        attachment.name = label
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }

    private func rect(_ frame: CGRect) -> [String: CGFloat] {
        ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
    }

    private func name(_ value: UIDeviceOrientation) -> String {
        switch value {
            case .portrait: return "portrait"
            case .portraitUpsideDown: return "portrait-upside-down"
            case .landscapeLeft: return "landscape-left"
            case .landscapeRight: return "landscape-right"
            default: return "unknown"
        }
    }
}

/// Whichever app the host asked for, kept between requests.
@MainActor
private final class AppSession {

    // Bump with changes to the compiled runner contract; never supplied by the host's environment.
    static let revision = "loupe-display-context-20261227-5"
    private let token: String
    private let readOrientation: () -> UIDeviceOrientation
    private let writeOrientation: (UIDeviceOrientation) -> Void
    private let readScreenCount: () -> Int
    private(set) var inputInvocations = 0

    init(
        token: String,
        readOrientation: @escaping () -> UIDeviceOrientation = { XCUIDevice.shared.orientation },
        writeOrientation: @escaping (UIDeviceOrientation) -> Void = { XCUIDevice.shared.orientation = $0 },
        readScreenCount: @escaping () -> Int = { XCUIScreen.screens.count }
    ) {
        self.token = token
        self.readOrientation = readOrientation
        self.writeOrientation = writeOrientation
        self.readScreenCount = readScreenCount
    }

    private var app: XCUIApplication?
    private var bundleID: String?
    private struct IssuedGeometry {
        let signature: String
        let issued = Date()
        let element: DescribedElement?
    }
    private var geometryTokens: [String: IssuedGeometry] = [:]
    private var mappingContext = RunnerDisplayContext()

    private func requireDisplayContext(_ request: Request) throws {
        let prior = mappingContext.value
        do {
            try mappingContext.observe(activeScreens: readScreenCount(),
                                       selection: request.body["selectedDisplay"] as? [String: Any])
        } catch let error as RunnerDisplayContext.Rejection {
            geometryTokens.removeAll()
            throw BridgeError(error.message)
        }
        if !RunnerDisplayContext.matches(prior, mappingContext.value) { geometryTokens.removeAll() }
    }

    private var displayContext: [String: Any] { mappingContext.value }

    private func invalidateContext() {
        geometryTokens.removeAll()
        mappingContext.invalidate()
    }

    func handle(_ request: Request) -> (status: Int, body: [String: Any]) {
        guard !token.isEmpty, request.header("x-loupe-token") == token else {
            return (403, ["error": "bad or missing token"])
        }
        do {
            switch request.path {
                case "/health":
                    return (200, ["ok": true, "bundleID": bundleID ?? "", "protocolVersion": 3,
                                  "capabilities": ["orientation", "state", "passive-selection",
                                                   "geometry", "screen-point-input", "display-context"],
                                  "runnerRevision": Self.revision])
                case "/quit":
                    return (200, ["ok": true])
                case "/select":
                    invalidateContext()
                    let identifier = try request.string("bundleID")
                    app = XCUIApplication(bundleIdentifier: identifier)
                    bundleID = identifier
                    return (200, ["ok": true])
                case "/state":
                    return (200, ["requested": NSNull(), "prior": NSNull(), "observed": observation()])
                case "/geometry":
                    try requireDisplayContext(request)
                    if let described = request.body["describedContext"] as? [String: Any],
                       !RunnerDisplayContext.matches(described, displayContext) {
                        throw BridgeError("stale described display context; capture and describe again")
                    }
                    let identifier = request.body["bundleID"] == nil ? bundleID : try request.string("bundleID")
                    let target = identifier.map { XCUIApplication(bundleIdentifier: $0) }
                    let element = DescribedElement(request.body["element"])
                    guard element != nil || request.body["element"] == nil else {
                        throw BridgeError("an element needs an id and a point")
                    }
                    var result = try geometry(app: target, bundleID: identifier, element: element)
                    result.removeValue(forKey: "displayContext")
                    result["displayContext"] = displayContext
                    let signature = try Self.signature(result)
                    let token = UUID().uuidString
                    geometryTokens = geometryTokens.filter { Date().timeIntervalSince($0.value.issued) < 10 }
                    geometryTokens[token] = IssuedGeometry(signature: signature, element: element)
                    result["signature"] = signature
                    result["token"] = token
                    return (200, result)
                case "/orientation":
                    let name = try request.string("orientation").lowercased()
                    let orientation = try Self.orientation(name)
                    let prior = observation()
                    invalidateContext()
                    writeOrientation(orientation)
                    return (200, ["requested": name, "prior": prior, "observed": observation()])
                case "/launch":
                    return (200, try launch(request))
                case "/activate":
                    return (200, try activate(request))
                case "/terminate":
                    invalidateContext()
                    try current().terminate()
                    // Terminating the app under test leaves the runner frontmost
                    // and blank; the home screen is a better thing to leave behind.
                    XCUIDevice.shared.press(.home)
                    return (200, ["ok": true])
                case "/background":
                    invalidateContext()
                    XCUIDevice.shared.press(.home)
                    return (200, ["ok": true])
                case "/describe":
                    try requireDisplayContext(request)
                    return (200, ["roots": [try Tree.node(of: try current())], "displayContext": displayContext])
                case "/act":
                    return (200, try act(request))
                default:
                    return (404, ["error": "unknown path \(request.path)"])
            }
        } catch let error as BridgeError {
            return (400, ["error": error.message])
        } catch {
            return (500, ["error": "\(error)"])
        }
    }

    static func orientation(_ name: String) throws -> UIDeviceOrientation {
        switch name {
            case "portrait": return .portrait
            case "portrait-upside-down": return .portraitUpsideDown
            case "landscape-left": return .landscapeLeft
            case "landscape-right": return .landscapeRight
            default: throw BridgeError("invalid settable orientation '\(name)'")
        }
    }

    static func orientationName(_ orientation: UIDeviceOrientation) -> String {
        switch orientation {
            case .portrait: return "portrait"
            case .portraitUpsideDown: return "portrait-upside-down"
            case .landscapeLeft: return "landscape-left"
            case .landscapeRight: return "landscape-right"
            case .faceUp: return "face-up"
            case .faceDown: return "face-down"
            case .unknown: return "unknown"
            @unknown default: return "other"
        }
    }

    private func observation() -> [String: Any] {
        var result: [String: Any] = ["deviceOrientation": Self.orientationName(readOrientation()),
                                     "app": NSNull()]
        if let app, let bundleID {
            let state = app.state
            var geometry: [String: Any] = ["available": false, "reason": "app is not foreground",
                                            "appFrame": NSNull(), "windows": []]
            if state == .runningForeground {
                let frame = app.frame
                let windows = app.windows.allElementsBoundByIndex.map(\.frame)
                if Self.valid(frame), !windows.isEmpty, windows.allSatisfy(Self.valid) {
                    geometry = ["available": true, "reason": NSNull(),
                                "appFrame": Self.rectangle(frame), "windows": windows.map(Self.rectangle)]
                } else {
                    geometry["reason"] = "app/window frames unavailable"
                }
            }
            result["app"] = ["bundleID": bundleID, "state": state.rawValue,
                             "interfaceOrientation": "unknown", "geometry": geometry]
        }
        return result
    }

    private static func valid(_ frame: CGRect) -> Bool {
        !frame.isEmpty && !frame.isInfinite && !frame.isNull
            && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite)
    }

    private static func rectangle(_ frame: CGRect) -> [String: Double] {
        ["x": frame.origin.x, "y": frame.origin.y, "width": frame.width, "height": frame.height]
    }

    /// A unique context-derived runner screen supplies metrics only, never target
    /// ownership or orientation. Missing/ambiguous context leaves geometry invalid.
    private static func contextScreen() -> UIScreen? {
        let screens = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }
        guard Set(screens.map { ObjectIdentifier($0) }).count == 1 else { return nil }
        return screens.first
    }

    /// Never consult the runner's scene orientation.
    /// For an element, the one window that counts is its own.
    private func geometry(
        app: XCUIApplication?, bundleID: String?, element: DescribedElement? = nil, afterFocus: Bool = false
    ) throws -> [String: Any] {
        let screen = Self.contextScreen()
        let pixels = Self.screenshotPixelSize(XCUIScreen.main.screenshot().image)
        let extent = CGRect(origin: .zero, size: pixels)
        let scale = screen?.scale ?? 0
        let native = screen?.nativeBounds.size ?? .zero
        let verified = scale.isFinite && scale > 0 && Self.valid(extent)
            && ((native.width == extent.width && native.height == extent.height)
                || (native.height == extent.width && native.width == extent.height))
        // The framebuffer determines display extent, independently of the runner's scene.
        let display = scale.isFinite && scale > 0
            ? CGRect(x: 0, y: 0, width: extent.width / scale, height: extent.height / scale) : .zero
        let orientation = Self.orientationName(readOrientation())
        let verification: [String: Any] = ["verified": verified, "source": "contextScreen.nativeBounds+framebuffer",
            "reason": verified ? "native display pixels match full framebuffer" :
                "display metrics do not match the current framebuffer"]
        // Observe before resolving the element: a layout change may make that
        // resolution throw, but even rejected delivery observations invalidate tokens.
        if try mappingContext.observeGeometry([
            "displayFrame": Self.rectangle(display), "capturePixels": Self.rectangle(extent),
            "backingScale": scale, "scaleVerification": verification, "deviceOrientation": orientation
        ]) { geometryTokens.removeAll() }
        let state = app?.state
        var candidates: [[String: Any]] = []
        if state == .runningForeground, let app {
            if let element, let window = try self.window(holding: element, in: app, display: display, afterFocus: afterFocus) {
                candidates = [window]
            } else {
                candidates = app.windows.allElementsBoundByIndex.enumerated().map { index, window in
                    Self.candidate(index, window.identifier, window.frame, display: display) { window.isHittable }
                }
            }
        }
        let visible = candidates.filter { $0["isHittable"] as? Bool == true }
        let status: String
        if app == nil || state == .notRunning || state == .unknown { status = "missing" }
        else if state != .runningForeground { status = "background" }
        else if !verified { status = "invalid-display" }
        else if visible.count > 1, !Self.sameBounds(visible) { status = "ambiguous" }
        else if visible.isEmpty { status = "no-visible-window" }
        else { status = "ready" }
        let frame = state == .runningForeground ? app?.frame : nil
        return [
            "displayContext": displayContext,
            "bundleID": bundleID as Any? ?? NSNull(), "processIdentifier": NSNull(),
            "appState": state.map { $0.rawValue } as Any? ?? NSNull(),
            "appFrame": frame.flatMap { Self.valid($0) ? Self.rectangle($0) : nil } as Any? ?? NSNull(),
            "interfaceOrientation": "unknown", "deviceOrientation": orientation,
            "status": status, "windows": candidates,
            "selectedWindowID": status == "ready" ? visible[0]["id"]! : NSNull(),
            "displayFrame": Self.rectangle(display), "capturePixels": Self.rectangle(extent),
            "backingScale": scale,
            "scaleVerification": verification
        ]
    }

    /// The window that holds the element right now, or nil when it is in none.
    ///
    /// All from one snapshot. Asking every window for its frame takes longer than a banner stays.
    private func window(
        holding element: DescribedElement, in app: XCUIApplication, display: CGRect, afterFocus: Bool = false
    ) throws -> [String: Any]? {
        let root = try Tree.node(of: app)
        guard let path = element.currentPath(in: root, afterFocus: afterFocus) else {
            throw BridgeError("stale element: it has moved or gone since it was described; describe again and retry")
        }
        guard let index = DescribedTree.windowIndex(containing: path, in: root) else { return nil }
        let window = DescribedTree.windows(in: root)[index]
        return Self.candidate(
            index, window["identifier"] as? String ?? "", DescribedTree.frame(of: window), display: display
        ) {
            // XCUI tries the middle of a window. In a banner's or a keyboard's that is the app below.
            app.windows.element(boundBy: index).isHittable || Tree.element(at: path, in: app).isHittable
        }
    }

    /// One window of an observation. Only one that input can reach has visible bounds.
    private static func candidate(
        _ index: Int, _ identifier: String, _ frame: CGRect, display: CGRect, isHittable: () -> Bool
    ) -> [String: Any] {
        let visible = frame.intersection(display)
        let hittable = valid(frame) && valid(visible) && isHittable()
        return ["id": "window-\(index)", "identifier": identifier,
                "frame": rectangle(valid(frame) ? frame : .zero),
                "visibleBounds": hittable ? rectangle(visible) as Any : NSNull(), "isHittable": hittable]
    }

    /// XCUI can supply portrait CGImage storage plus a landscape UIImage orientation.
    /// UIImage.size includes that orientation; cgImage dimensions alone transpose
    /// the observed display and incorrectly reject valid landscape screen points.
    static func screenshotPixelSize(_ image: UIImage) -> CGSize {
        CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    /// An open keyboard adds hittable windows exactly the size of the app's own. Equal
    /// bounds map every point identically, so they select the first, the app's own window.
    static func sameBounds(_ windows: [[String: Any]]) -> Bool {
        guard let first = windows.first else { return false }
        return windows.allSatisfy {
            $0["frame"] as? [String: Double] == first["frame"] as? [String: Double]
                && $0["visibleBounds"] as? [String: Double] == first["visibleBounds"] as? [String: Double]
        }
    }

    /// Input resolves against the selected window alone, so a ready observation signs only
    /// that one: a keyboard window turning hittable as it settles moves no input point.
    static func signature(_ geometry: [String: Any]) throws -> String {
        var signed = geometry
        if geometry["status"] as? String == "ready", let windows = geometry["windows"] as? [[String: Any]] {
            signed["windows"] = windows.filter { $0["id"] as? String == geometry["selectedWindowID"] as? String }
        }
        let data = try JSONSerialization.data(withJSONObject: signed, options: .sortedKeys)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func validateGeometry(_ request: Request, afterFocus: Bool = false) throws -> [String: Any] {
        try requireDisplayContext(request)
        guard try request.string("coordinateSpace") == "screenPoints",
              let issued = geometryTokens[try request.string("geometryToken")],
              Date().timeIntervalSince(issued.issued) < 10 else {
            throw BridgeError("missing or expired screen-point geometry; read fresh geometry and retry")
        }
        if afterFocus, issued.element == nil {
            throw BridgeError("tap-and-type needs an element reference; describe again")
        }
        let live = try geometry(app: app, bundleID: bundleID, element: issued.element, afterFocus: afterFocus)
        guard try Self.signature(live) == issued.signature, app?.state == .runningForeground,
              live["status"] as? String != "invalid-display" else {
            throw BridgeError("stale geometry during window transition; read fresh geometry and retry")
        }
        return live
    }

    private func validateTextInput(_ request: Request, afterFocus: Bool = false) throws {
        let live = try validateGeometry(request, afterFocus: afterFocus)
        guard live["status"] as? String == "ready", live["selectedWindowID"] is String else {
            throw BridgeError("text input requires a selected visible window; capture and describe again")
        }
    }

    private func current() throws -> XCUIApplication {
        guard let app else {
            throw BridgeError("no app selected — POST /launch or /activate with a bundleID first")
        }
        return app
    }

    private func launch(_ request: Request) throws -> [String: Any] {
        invalidateContext()
        let identifier = try request.string("bundleID")
        let app = XCUIApplication(bundleIdentifier: identifier)
        if let environment = request.body["environment"] as? [String: String] {
            app.launchEnvironment = environment
        }
        if let arguments = request.body["arguments"] as? [String] {
            app.launchArguments = arguments
        }
        app.launch()
        self.app = app
        self.bundleID = identifier
        let ready = app.wait(for: .runningForeground, timeout: 30)
        return ["ok": ready, "state": app.state.rawValue]
    }

    /// Attach to something already running, without restarting it — the common
    /// case when a script is inspecting a state the user set up. Options only
    /// reach a copy this starts, so they apply when nothing is running.
    private func activate(_ request: Request) throws -> [String: Any] {
        invalidateContext()
        let identifier = try request.string("bundleID")
        let app = XCUIApplication(bundleIdentifier: identifier)
        if app.state == .notRunning {
            if let environment = request.body["environment"] as? [String: String] {
                app.launchEnvironment = environment
            }
            if let arguments = request.body["arguments"] as? [String] {
                app.launchArguments = arguments
            }
            app.launch()
        } else {
            app.activate()
        }
        self.app = app
        self.bundleID = identifier
        return ["ok": app.wait(for: .runningForeground, timeout: 30), "state": app.state.rawValue]
    }

    // MARK: - Acting

    /// Every action is expressed against a point, because a snapshot cannot be
    /// turned back into the query that produced it. The host resolves an element
    /// to a frame from the tree it was just given, and sends the centre of it;
    /// `XCUICoordinate` then delivers a real touch, which is also what makes
    /// gestures and off-screen scrolling work.
    private func act(_ request: Request) throws -> [String: Any] {
        let kind = try request.string("kind")
        if kind == "button" {
            try press(hardware: try request.string("button"))
            return ["ok": true, "message": "pressed device button"]
        }
        let app = try current()
        try requireDisplayContext(request)
        switch kind {
            case "tap", "press":
                let point = try coordinate(app, request)
                inputInvocations += 1
                point.tap()
                return ["ok": true, "message": "tapped"]
            case "doubleTap":
                let point = try coordinate(app, request)
                inputInvocations += 1
                point.doubleTap()
                return ["ok": true, "message": "double tapped"]
            case "longPress":
                let duration = request.body["duration"] as? Double ?? 1.0
                let point = try coordinate(app, request)
                inputInvocations += 1
                point.press(forDuration: duration)
                return ["ok": true, "message": "pressed for \(duration)s"]
            case "type":
                try validateTextInput(request)
                let text = try request.string("text")
                inputInvocations += 1
                app.typeText(text)
                return ["ok": true, "message": "typed \(text.count) character(s)"]
            case "tapAndType":
                let point = try coordinate(app, request)
                inputInvocations += 1
                point.tap()
                let text = try request.string("text")
                try validateTextInput(request, afterFocus: true)
                inputInvocations += 1
                app.typeText(text)
                return ["ok": true, "message": "typed \(text.count) character(s)"]
            case "swipe":
                return ["ok": true, "message": try swipe(app, request)]
            case "key":
                try validateTextInput(request)
                inputInvocations += 1
                app.typeText(try Self.keySequence(for: try request.string("key")))
                return ["ok": true, "message": "sent key"]
            default:
                throw BridgeError("unknown action '\(kind)'")
        }
    }

    private func coordinate(_ app: XCUIApplication, _ request: Request) throws -> XCUICoordinate {
        let live = try validateGeometry(request)
        let x = try request.double("x")
        let y = try request.double("y")
        guard x.isFinite, y.isFinite else { throw BridgeError("non-finite input coordinate") }
        guard let display = live["displayFrame"] as? [String: Double],
              Self.containsInputPoint(CGPoint(x: x, y: y), in: CGRect(
                x: display["x"]!, y: display["y"]!, width: display["width"]!, height: display["height"]!)) else {
            throw BridgeError("input point is outside the live simulator display")
        }
        let anchor = app.coordinate(withNormalizedOffset: .zero)
        return Self.screenCoordinate(CGPoint(x: x, y: y), anchor: anchor, origin: app.frame.origin)
    }

    /// Coordinate input includes both endpoints, matching normalized input's 0…1 contract.
    static func containsInputPoint(_ point: CGPoint, in bounds: CGRect) -> Bool {
        valid(bounds) && point.x.isFinite && point.y.isFinite
            && point.x >= bounds.minX && point.x <= bounds.maxX
            && point.y >= bounds.minY && point.y <= bounds.maxY
    }

    /// The zero anchor's element frame supplies its origin in oriented screen points.
    /// anchor.screenPoint can be fixed portrait coordinates in landscape; mixing
    /// those spaces sends a valid window touch into another app or a system gesture.
    static func screenCoordinate(_ point: CGPoint, anchor: XCUICoordinate, origin: CGPoint) -> XCUICoordinate {
        return anchor.withOffset(CGVector(dx: point.x - origin.x, dy: point.y - origin.y))
    }

    private func swipe(_ app: XCUIApplication, _ request: Request) throws -> String {
        let start = try coordinate(app, request)
        let dx = request.body["dx"] as? Double ?? 0
        let dy = request.body["dy"] as? Double ?? 0
        let end = start.withOffset(CGVector(dx: dx, dy: dy))
        guard dx.isFinite, dy.isFinite else { throw BridgeError("non-finite swipe delta") }
        let live = try validateGeometry(request)
        guard live["status"] as? String == "ready",
              let windows = live["windows"] as? [[String: Any]],
              let window = windows.first(where: { $0["id"] as? String == live["selectedWindowID"] as? String }),
              let raw = window["visibleBounds"] as? [String: Double] else {
            throw BridgeError("swipe requires a unique visible content window")
        }
        let bounds = CGRect(x: raw["x"]!, y: raw["y"]!, width: raw["width"]!, height: raw["height"]!)
        let inset = min(24, min(bounds.width, bounds.height) / 4)
        let safe = bounds.insetBy(dx: inset, dy: inset)
        let first = CGPoint(x: try request.double("x"), y: try request.double("y"))
        let last = CGPoint(x: first.x + dx, y: first.y + dy)
        guard safe.contains(first), safe.contains(last) else {
            throw BridgeError("swipe must stay inside the selected window's safe visible bounds")
        }
        inputInvocations += 1
        start.press(forDuration: 0.05, thenDragTo: end)
        return "swiped by (\(dx), \(dy))"
    }

    private func press(hardware button: String) throws {
        switch button.lowercased() {
            case "home": XCUIDevice.shared.press(.home)
            default: throw BridgeError("unknown device button '\(button)' — only home is available")
        }
    }

    /// XCUI has no key API on iOS; the named keys map onto the characters
    /// `typeText` understands.
    private static func keySequence(for key: String) throws -> String {
        switch key.lowercased() {
            case "return", "enter": return "\n"
            case "tab": return "\t"
            case "delete", "backspace": return XCUIKeyboardKey.delete.rawValue
            case "escape": return XCUIKeyboardKey.escape.rawValue
            case "space": return " "
            default:
                guard key.count == 1 else {
                    throw BridgeError("unknown key '\(key)'")
                }
                return key
        }
    }
}

struct BridgeError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
