import Foundation
import LoupeCore

/// A fresh, passive observation. All frames are in display screen points.
/// Device orientation does not imply the target scene's interface orientation.
public struct SimulatorGeometry: Codable, Sendable, Equatable {
    public let displayContext: DisplayContext

    /// Single-display compatibility is explicit; it does not claim a host ID association.
    public struct DisplayContext: Codable, Sendable, Equatable {
        public let status: String
        public let source: String
        public let epoch: String
        public let generation: UInt64
        /// Assertions from devicectl, signed for pinning, never ownership proof.
        public let hostSelection: HostSelection?

        func requireSupportedInput() throws {
            guard status == "single-display", !epoch.isEmpty else {
                throw LoupeError.unsupported("unverified display context; capture and describe again "
                    + "on a supported single-display simulator")
            }
        }
    }

    public struct HostSelection: Codable, Sendable, Equatable {
        public let displayId: Int
        public let uniqueId: String
        public let active: Bool
        public let nativeSize: [Double]
        public let pointScale: Double
        public let currentOrientation: String
    }

    public let bundleID: String?
    /// Unknown when the public XCUI observation does not expose a process identity.
    public let processIdentifier: Int?
    public let appState: Int?
    public let appFrame: Frame?
    public let interfaceOrientation: String
    public let deviceOrientation: String
    public let status: String
    public let windows: [Window]
    public let selectedWindowID: String?
    public let displayFrame: Frame
    public let capturePixels: Frame
    public let backingScale: Double
    public let scaleVerification: ScaleVerification
    /// Stable across identical observations in one runner observation epoch.
    public let signature: String
    /// Short-lived delivery token, checked against live geometry by the runner.
    public let token: String

    public struct Window: Codable, Sendable, Equatable {
        public let id: String
        public let identifier: String
        public let frame: Frame
        public let visibleBounds: Frame?
        public let isHittable: Bool
    }

    public struct ScaleVerification: Codable, Sendable, Equatable {
        public let verified: Bool
        public let source: String
        public let reason: String
    }

    public var selectedWindow: Window? { windows.first { $0.id == selectedWindowID } }

    func requireWindow() throws -> Window {
        guard status == "ready", let window = selectedWindow,
              Self.valid(window.frame), let visible = window.visibleBounds, Self.valid(visible) else {
            let candidates = windows.map { "\($0.id) '\($0.identifier)' \($0.frame)" }.joined(separator: "; ")
            throw LoupeError.failed("simulator window geometry is \(status); candidates: [\(candidates)]")
        }
        return window
    }

    static func valid(_ frame: Frame) -> Bool {
        !frame.isEmpty && [frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite)
    }
}

extension SimDriver {
    /// Resolve input exactly as a simulator click does, against fresh geometry.
    /// The result shares the screen-point space of raw XCUI element frames.
    public func screenPoint(x: Double, y: Double, space: CoordinateSpace) async throws -> CGPoint {
        try await withOperation {
            let geometry = try await inputGeometry(via: bridge(displayScoped: true))
            return try devicePoint(x: x, y: y, space: space, geometry: geometry)
        }
    }

    /// Reads a specific app without changing the bridge's selection or activating it.
    /// No geometry is cached: external rotation/resizing is observed on every call.
    public func geometry(bundleID: String? = nil) async throws -> SimulatorGeometry {
        try await withOperation { try await bridge(displayScoped: true).geometry(bundleID: bundleID) }
    }

    /// With an element, the window is the one that holds it, and the runner refuses input once
    /// the element has moved or gone.
    func inputGeometry(via bridge: Bridge, element: LocatedElement? = nil) async throws -> SimulatorGeometry {
        let first = try await bridge.geometry(element: element)
        try requireExpected(first)
        try await Task.sleep(for: .milliseconds(100))
        let latest = try await bridge.geometry(element: element)
        try requireExpected(latest)
        guard first.signature == latest.signature, first.displayContext == latest.displayContext else {
            throw LoupeError.failed("simulator geometry is transitioning; retry after the window settles")
        }
        guard latest.appState == 4, latest.status != "invalid-display",
              SimulatorGeometry.valid(latest.displayFrame), SimulatorGeometry.valid(latest.capturePixels),
              latest.backingScale.isFinite, latest.backingScale > 0 else {
            throw LoupeError.failed("invalid or unavailable foreground simulator geometry: \(latest.status)")
        }
        return latest
    }
}

extension Frame {
    /// Input fractions include 0 and 1, unlike CGRect's half-open containment.
    func containsInputPoint(_ point: CGPoint) -> Bool {
        SimulatorGeometry.valid(self) && point.x.isFinite && point.y.isFinite
            && point.x >= x && point.x <= x + width && point.y >= y && point.y <= y + height
    }
}

extension Bridge {
    func geometry(
        bundleID: String? = nil, element: SimDriver.LocatedElement? = nil
    ) async throws -> SimulatorGeometry {
        var body: [String: Any] = [:]
        if let bundleID { body["bundleID"] = bundleID }
        if let element {
            body["element"] = Self.reference(to: element)
            body["describedContext"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(element.context))
        }
        let reply = try await send("/geometry", body: body)
        _ = try Self.displayContext(from: reply)
        return try JSONDecoder().decode(
            SimulatorGeometry.self, from: JSONSerialization.data(withJSONObject: reply))
    }

    /// What the runner needs to find a described element again: its place in the tree, its
    /// type and name, the labels in its list row, and the point its touch goes to.
    private static func reference(to element: SimDriver.LocatedElement) -> [String: Any] {
        var reference: [String: Any] = ["id": element.node.id, "x": element.point.x, "y": element.point.y]
        if let window = element.owningWindow {
            var owner: [String: Any] = ["id": window.id]
            if let identifier = window.identifier { owner["identifier"] = identifier }
            if let frame = window.frame {
                owner["frame"] = ["x": frame.x, "y": frame.y, "width": frame.width, "height": frame.height]
            }
            reference["owningWindow"] = owner
        }
        if let type = element.node.rawRole { reference["rawRole"] = type }
        if let identifier = element.node.identifier { reference["identifier"] = identifier }
        if let label = element.node.label { reference["label"] = label }
        if let row = element.rowLabels { reference["rowLabels"] = row }
        return reference
    }
}
