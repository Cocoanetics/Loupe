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
        XCTAssertEqual(health.body["protocolVersion"] as? Int, 2)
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

/// Whichever app the host asked for, kept between requests.
@MainActor
private final class AppSession {

    // Bump with changes to the compiled runner contract; never supplied by the host's environment.
    static let revision = "loupe-orientation-state-20261130-1"
    private let token: String
    private let readOrientation: () -> UIDeviceOrientation
    private let writeOrientation: (UIDeviceOrientation) -> Void

    init(
        token: String,
        readOrientation: @escaping () -> UIDeviceOrientation = { XCUIDevice.shared.orientation },
        writeOrientation: @escaping (UIDeviceOrientation) -> Void = { XCUIDevice.shared.orientation = $0 }
    ) {
        self.token = token
        self.readOrientation = readOrientation
        self.writeOrientation = writeOrientation
    }

    private var app: XCUIApplication?
    private var bundleID: String?

    func handle(_ request: Request) -> (status: Int, body: [String: Any]) {
        guard !token.isEmpty, request.header("x-loupe-token") == token else {
            return (403, ["error": "bad or missing token"])
        }
        do {
            switch request.path {
                case "/health":
                    return (200, ["ok": true, "bundleID": bundleID ?? "", "protocolVersion": 2,
                                  "capabilities": ["orientation", "state", "passive-selection"],
                                  "runnerRevision": Self.revision])
                case "/quit":
                    return (200, ["ok": true])
                case "/select":
                    let identifier = try request.string("bundleID")
                    app = XCUIApplication(bundleIdentifier: identifier)
                    bundleID = identifier
                    return (200, ["ok": true])
                case "/state":
                    return (200, ["requested": NSNull(), "prior": NSNull(), "observed": observation()])
                case "/orientation":
                    let name = try request.string("orientation").lowercased()
                    let orientation = try Self.orientation(name)
                    let prior = observation()
                    writeOrientation(orientation)
                    return (200, ["requested": name, "prior": prior, "observed": observation()])
                case "/launch":
                    return (200, try launch(request))
                case "/activate":
                    return (200, try activate(request))
                case "/terminate":
                    try current().terminate()
                    // Terminating the app under test leaves the runner frontmost
                    // and blank; the home screen is a better thing to leave behind.
                    XCUIDevice.shared.press(.home)
                    return (200, ["ok": true])
                case "/background":
                    XCUIDevice.shared.press(.home)
                    return (200, ["ok": true])
                case "/describe":
                    return (200, ["roots": [try Tree.node(of: try current())]])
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

    private func current() throws -> XCUIApplication {
        guard let app else {
            throw BridgeError("no app selected — POST /launch or /activate with a bundleID first")
        }
        return app
    }

    private func launch(_ request: Request) throws -> [String: Any] {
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
    /// case when a script is inspecting a state the user set up.
    private func activate(_ request: Request) throws -> [String: Any] {
        let identifier = try request.string("bundleID")
        let app = XCUIApplication(bundleIdentifier: identifier)
        if app.state == .notRunning { app.launch() } else { app.activate() }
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
        let app = try current()
        let kind = try request.string("kind")
        switch kind {
            case "tap", "press":
                try coordinate(app, request).tap()
                return ["ok": true, "message": "tapped"]
            case "doubleTap":
                try coordinate(app, request).doubleTap()
                return ["ok": true, "message": "double tapped"]
            case "longPress":
                let duration = request.body["duration"] as? Double ?? 1.0
                try coordinate(app, request).press(forDuration: duration)
                return ["ok": true, "message": "pressed for \(duration)s"]
            case "type":
                let text = try request.string("text")
                app.typeText(text)
                return ["ok": true, "message": "typed \(text.count) character(s)"]
            case "tapAndType":
                try coordinate(app, request).tap()
                let text = try request.string("text")
                app.typeText(text)
                return ["ok": true, "message": "typed \(text.count) character(s)"]
            case "swipe":
                return ["ok": true, "message": try swipe(app, request)]
            case "key":
                app.typeText(try Self.keySequence(for: try request.string("key")))
                return ["ok": true, "message": "sent key"]
            case "button":
                try press(hardware: try request.string("button"))
                return ["ok": true, "message": "pressed device button"]
            default:
                throw BridgeError("unknown action '\(kind)'")
        }
    }

    private func coordinate(_ app: XCUIApplication, _ request: Request) throws -> XCUICoordinate {
        let x = try request.double("x")
        let y = try request.double("y")
        return app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
            .withOffset(CGVector(dx: x, dy: y))
    }

    private func swipe(_ app: XCUIApplication, _ request: Request) throws -> String {
        let start = try coordinate(app, request)
        let dx = request.body["dx"] as? Double ?? 0
        let dy = request.body["dy"] as? Double ?? 0
        let end = start.withOffset(CGVector(dx: dx, dy: dy))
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
