import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

final class GeometryFixture: Sendable {
    private let udid = UUID().uuidString
    let roots = Locked<[UINode]?>(nil)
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
    let requestedSelection = Locked<String?>(nil)
    let rejectSelection = Locked(false)
    let requestedWindow = Locked<String?>(nil)
    let requestedBundle = Locked<String?>(nil)
    let actions = Locked<[[String: Any]]>([])
    let paths = Locked<[String]>([])

    func bridge() -> Bridge {
        GeometryProtocol.fixture.value = self
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GeometryProtocol.self]
        return Bridge(udid: udid, port: 1234, token: "test", session: URLSession(configuration: config))
    }

    func driver(connection: Bridge) -> SimDriver {
        let driver = SimDriver(deviceLocator: udid)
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
        if path == "/geometry", rejectSelection.value, body["windowSelection"] != nil {
            return (400, try JSONSerialization.data(withJSONObject: ["error": "stale window selection"]))
        }
        let result: [String: Any]
        let token = tokenGeneration.value == 0 ? "fresh-token" : "fresh-token-\(tokenGeneration.value)"
        let staleToken = expireTokensOnDescribe.value && path == "/act" && body["geometryToken"] as? String != token
        if path == "/geometry" {
            geometryReads.value += 1
            requestedBundle.value = body["bundleID"] as? String
            requestedWindow.value = body["windowID"] as? String
            requestedSelection.value = body["windowSelection"] as? String
            let selected = requestedWindow.value.flatMap { id in
                windows(frame.value).first { $0["id"] as? String == id }
            }
            let explicit = selected != nil
            let ready = ["ready", "unverified", "zero-window", "keyboard"].contains(status.value)
            let selectedID = selectionID(ready: ready)
            let windowFrame = status.value == "zero-window" ? Frame(x: 420, y: 80, width: 0, height: 0) : frame.value
            result = [
                "bundleID": "fixture.app", "appState": status.value == "background" ? 2 : 4,
                "interfaceOrientation": "unknown", "deviceOrientation": "portrait",
                "status": explicit || ready ? "ready" : status.value,
                "windows": windows(windowFrame),
                "selectedWindowID": selectedID,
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
            if let roots = roots.value {
                result = ["roots": try JSONSerialization.jsonObject(with: JSONEncoder().encode(roots))]
            } else {
                result = ["roots": [["id": "control", "role": "button", "frame": Self.raw(nodeFrame.value)]]]
            }
        } else if path == "/health" {
            result = ["bundleID": "fixture.app", "protocolVersion": Bridge.protocolVersion,
                      "capabilities": Array(Bridge.requiredCapabilities), "runnerRevision": Bridge.runnerRevision]
        } else {
            actions.value += [body]
            result = rejectDelivery.value || staleToken ? ["error": "stale geometry"] : ["message": "delivered"]
        }
        return (path == "/act" && (rejectDelivery.value || staleToken) ? 400 : 200,
                try JSONSerialization.data(withJSONObject: result))
    }

    private func selectionID(ready: Bool) -> Any {
        if let requested = requestedWindow.value { return requested }
        return ready ? "window-0" : NSNull()
    }

    private func windows(_ frame: Frame) -> [[String: Any]] {
        func window(_ index: Int, _ frame: Frame) -> [String: Any] {
            ["id": "window-\(index)", "identifier": index == 0 ? "content" : "", "frame": Self.raw(frame),
             "visibleBounds": Self.raw(visibleFrame.value ?? frame), "isHittable": true]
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
