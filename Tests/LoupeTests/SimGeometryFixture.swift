import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

final class GeometryFixture: Sendable {
    private let udid = UUID().uuidString
    let contextStatus = Locked("single-display")
    let contextGeneration = Locked(0)
    let hostSelection = Locked<[String: Any]?>(nil)
    let swapDisplayBetweenReads = Locked(false)
    var displayContext: [String: Any] {
        ["status": contextStatus.value, "source": "fixture", "epoch": "fixture-epoch",
         "generation": contextGeneration.value, "hostSelection": hostSelection.value as Any? ?? NSNull()]
    }
    let inventoryOrientation = Locked("rot0")
    let rotateAfterDescribe = Locked(false)
    let observeHostSelection = Locked(false)
    let inventoryReads = Locked(0)
    let actualTouches = Locked(0)
    let changeAfterDescribe = Locked(false)
    let transitionsAfterDescribe = Locked(0)
    let screenshotCount = Locked(0)
    let changeBetweenReads = Locked(false)
    let changeBeforeDelivery = Locked(false)
    private let issuedContexts = Locked<[String: Int]>([:])
    let roots = Locked<[UINode]?>(nil)
    /// What the app shows, as the runner describes it. It goes on to the next screen once it has been described.
    let screens = Locked<[[String: Any]]>([])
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
    /// The elements that geometry was asked for, and the window the runner finds them in.
    let requestedElements = Locked<[[String: Any]]>([])
    let elementWindow = Locked("window-0")
    let elementIsStale = Locked(false)
    let requestedBundle = Locked<String?>(nil)
    let actions = Locked<[[String: Any]]>([])
    let paths = Locked<[String]>([])

    func bridge() -> Bridge {
        GeometryProtocol.fixture.value = self
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeometryProtocol.self]
        return Bridge(udid: udid, port: 1234, token: "test", session: URLSession(configuration: config))
    }

    func driver(connection: Bridge, screenshot: Data? = nil, rotatedScreenshot: Data? = nil) -> SimDriver {
        var captureIO = SimulatorCaptureIO.live
        captureIO.inventory = { [self] _, _ in
            inventoryReads.withLock { $0 += 1 }
            return try SimulatorDisplayInventory(data: JSONSerialization.data(withJSONObject: [
                "info": ["outcome": "success", "jsonVersion": 5],
                "result": ["displays": [["displayId": 1, "uniqueId": "AA025454-BDC2-4CC0-B918-6DDEFC486E6C",
                    "active": true, "nativeSize": [2048, 2732], "pointScale": 2,
                    "currentOrientation": inventoryOrientation.value]]]
            ]))
        }
        if let screenshot {
            captureIO.run = { [self] args, _ in
                screenshotCount.withLock { $0 += 1 }
                let image = inventoryOrientation.value == "rot90"
                    ? (rotatedScreenshot ?? screenshot) : screenshot
                try image.write(to: URL(fileURLWithPath: #require(args.last)))
                return Simctl.Output(status: 0, out: "", err: "")
            }
        }
        let driver = SimDriver(deviceLocator: udid, captureIO: captureIO)
        driver.liveBridge.value = connection
        driver.ready.value = .init(
            device: SimulatorDevice(udid: udid, name: "fixture", state: "Booted",
                                    runtime: "fixture", runtimeIdentifier: "fixture"),
            scale: scale.value, scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: nil, notes: [])
        return driver
    }

    func reply(_ path: String, body: [String: Any]) throws -> (Int, Data) {
        paths.value += [path]
        observeSelection(body)
        let result: [String: Any]
        let token = tokenGeneration.value == 0 ? "fresh-token" : "fresh-token-\(tokenGeneration.value)"
        let staleToken = expireTokensOnDescribe.value && path == "/act" && body["geometryToken"] as? String != token
        if path == "/geometry" {
            if let rejection = try beginGeometry(body, token: token) { return rejection }
            requestedBundle.value = body["bundleID"] as? String
            let element = body["element"] as? [String: Any]
            if let element {
                requestedElements.value += [element]
                if let screen = screens.value.first { find(element, in: screen) }
            }
            if element != nil, elementIsStale.value {
                return (400, try JSONSerialization.data(withJSONObject: ["error": "stale element"]))
            }
            let ready = ["ready", "unverified", "zero-window", "keyboard"].contains(status.value)
                || (element != nil && status.value == "ambiguous")
            let windowFrame = status.value == "zero-window" ? Frame(x: 420, y: 80, width: 0, height: 0) : frame.value
            result = [
                "displayContext": displayContext,
                "bundleID": "fixture.app", "appState": status.value == "background" ? 2 : 4,
                "interfaceOrientation": "unknown", "deviceOrientation": "portrait",
                "status": ready ? "ready" : status.value,
                "windows": windows(windowFrame),
                "selectedWindowID": ready ? (element == nil ? "window-0" : elementWindow.value) : NSNull(),
                "displayFrame": Self.raw(displayBounds),
                "capturePixels": Self.raw(Frame(x: 0, y: 0,
                    width: displayBounds.width * scale.value, height: displayBounds.height * scale.value)),
                "backingScale": scale.value,
                "scaleVerification": ["verified": status.value != "unverified",
                                      "source": "fixture", "reason": "fixture"],
                "signature": transitioning.value ? "\(geometryReads.value)" : "\(windowFrame)-\(scale.value)",
                "token": token
            ]
        } else if path == "/describe" {
            if expireTokensOnDescribe.value { tokenGeneration.value += 1 }
            result = ["roots": try describedRoots(), "displayContext": displayContext]
            finishDescription()
        } else if path == "/health" {
            result = ["bundleID": "fixture.app", "protocolVersion": Bridge.protocolVersion,
                      "capabilities": Array(Bridge.requiredCapabilities), "runnerRevision": Bridge.runnerRevision]
        } else {
            return try delivery(path, body: body, staleToken: staleToken)
        }
        return (200, try JSONSerialization.data(withJSONObject: result))
    }

    private var displayBounds: Frame {
        let landscape = inventoryOrientation.value == "rot90"
        return Frame(x: 0, y: 0, width: landscape ? 1366 : 1024, height: landscape ? 1024 : 1366)
    }

    private func observeSelection(_ body: [String: Any]) {
        if observeHostSelection.value, let selected = body["selectedDisplay"] as? [String: Any] {
            if let previous = hostSelection.value,
               previous["currentOrientation"] as? String != selected["currentOrientation"] as? String {
                contextGeneration.value += 1
            }
            hostSelection.value = selected
        }
    }

    private func finishDescription() {
        if rotateAfterDescribe.value {
            rotateAfterDescribe.value = false
            inventoryOrientation.value = "rot90"
            frame.value = Frame(x: 80, y: 420, width: 600, height: 400)
            contextGeneration.value += 1
        }
        if changeAfterDescribe.value { contextGeneration.value += 2 }
        if transitionsAfterDescribe.value > 0 {
            transitionsAfterDescribe.value -= 1
            contextGeneration.value += 2
        }
    }

    private func delivery(_ path: String, body: [String: Any], staleToken: Bool) throws -> (Int, Data) {
        actions.value += [body]
        if changeBeforeDelivery.value { contextGeneration.value += 2 }
        let staleContext = issuedContexts.value[body["geometryToken"] as? String ?? ""] != contextGeneration.value
        if path == "/act", staleContext {
            return (400, try JSONSerialization.data(
                withJSONObject: ["error": "stale display context; capture again"]))
        }
        if !rejectDelivery.value && !staleToken { actualTouches.value += 1 }
        let result: [String: Any] = rejectDelivery.value || staleToken
            ? ["error": "stale geometry"] : ["message": "delivered"]
        return (path == "/act" && (rejectDelivery.value || staleToken) ? 400 : 200,
                try JSONSerialization.data(withJSONObject: result))
    }

    private func beginGeometry(_ body: [String: Any], token: String) throws -> (Int, Data)? {
        geometryReads.value += 1
        if swapDisplayBetweenReads.value && geometryReads.value == 2 {
            hostSelection.value?["displayId"] = 3
            hostSelection.value?["uniqueId"] = "F4EA0D02-14C8-438F-A7C2-5E76DFE0F5A8"
        }
        if changeBetweenReads.value && geometryReads.value == 2 { contextGeneration.value += 2 }
        if let described = body["describedContext"] as? [String: Any],
           described["generation"] as? Int != contextGeneration.value {
            return (400, try JSONSerialization.data(withJSONObject: ["error": "stale described display context"]))
        }
        issuedContexts.value[token] = contextGeneration.value
        return nil
    }

    private func describedRoots() throws -> Any {
        if let screen = screens.value.first {
            if screens.value.count > 1 { screens.value.removeFirst() }
            return [screen]
        }
        if let roots = roots.value { return try JSONSerialization.jsonObject(with: JSONEncoder().encode(roots)) }
        return [["id": "control", "role": "button", "frame": Self.raw(nodeFrame.value)]]
    }

    /// The runner's own code decides whether the element is still there, and in which window.
    private func find(_ element: [String: Any], in screen: [String: Any]) {
        let window = DescribedElement(element)?.currentPath(in: screen)
            .flatMap { DescribedTree.windowIndex(containing: $0, in: screen) }
        elementIsStale.value = window == nil
        elementWindow.value = "window-\(window ?? 0)"
    }

    private func windows(_ frame: Frame) -> [[String: Any]] {
        func window(_ index: Int, _ frame: Frame) -> [String: Any] {
            ["id": "window-\(index)", "identifier": index == 0 ? "content" : "", "frame": Self.raw(frame),
             "visibleBounds": Self.raw(visibleFrame.value ?? frame), "isHittable": true]
        }
        if let screen = screens.value.first {
            return DescribedTree.windows(in: screen).enumerated().map { index, described in
                let frame = DescribedTree.frame(of: described)
                return window(index, Frame(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height))
            }
        }
        switch status.value {
            case "missing": return []
            // Two app windows side by side really are ambiguous.
            case "ambiguous": return [window(0, frame), window(1, Frame(x: 0, y: 80, width: 400, height: 600))]
            // An open keyboard adds windows exactly the size of the app's own; the runner
            // reports them ready with window-0 selected.
            case "keyboard": return (0..<3).map { window($0, frame) }
            default: return [window(0, frame)]
        }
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
