import Foundation
import LoupeCore

/// A fresh, passive observation. All frames are in display screen points.
/// Device orientation does not imply the target scene's interface orientation.
public struct SimulatorGeometry: Codable, Sendable, Equatable {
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
    /// Stable across identical observations, including across live sessions.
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

    /// The window input resolves against. An open keyboard adds hittable windows the
    /// same size as the app's own, which the runner reports as ambiguous; equal frames
    /// map every point identically, so the first (the app's own, lowest index) is taken.
    /// The choice depends only on the observation, so it stays the same across reads.
    var inputWindow: Window? {
        if status == "ready" { return selectedWindow }
        guard status == "ambiguous" else { return nil }
        let visible = windows.filter { $0.isHittable && $0.visibleBounds != nil }
        guard let first = visible.first,
              visible.allSatisfy({ $0.frame == first.frame && $0.visibleBounds == first.visibleBounds }) else {
            return nil
        }
        return first
    }

    func requireWindow() throws -> Window {
        guard let window = inputWindow,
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
        let geometry = try await inputGeometry(via: bridge())
        return try devicePoint(x: x, y: y, space: space, geometry: geometry)
    }

    /// Reads a specific app without changing the bridge's selection or activating it.
    /// No geometry is cached: external rotation/resizing is observed on every call.
    public func geometry(bundleID: String? = nil) async throws -> SimulatorGeometry {
        try await bridge().geometry(bundleID: bundleID)
    }

    func inputGeometry(via bridge: Bridge) async throws -> SimulatorGeometry {
        let first = try await bridge.geometry()
        try await Task.sleep(for: .milliseconds(100))
        let latest = try await bridge.geometry()
        guard first.signature == latest.signature else {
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
    func geometry(bundleID: String? = nil) async throws -> SimulatorGeometry {
        let reply = try await send("/geometry", body: bundleID.map { ["bundleID": $0] } ?? [:])
        return try JSONDecoder().decode(
            SimulatorGeometry.self, from: JSONSerialization.data(withJSONObject: reply))
    }
}
