import Foundation
import LoupeCore

/// Settable device orientations. These do not assert the app's interface orientation.
public enum SimulatorOrientation: String, Codable, Sendable, CaseIterable {
    case portrait
    case portraitUpsideDown = "portrait-upside-down"
    case landscapeLeft = "landscape-left"
    case landscapeRight = "landscape-right"

    public init(_ value: String) throws {
        guard let orientation = Self(rawValue: value.lowercased()) else {
            throw LoupeError.failed(
                "invalid orientation '\(value)' — use portrait, portrait-upside-down, "
                    + "landscape-left or landscape-right")
        }
        self = orientation
    }
}

/// Extensible observations: unknown, face-up/down and future device values remain readable.
public struct SimulatorState: Codable, Sendable, Equatable {
    public let deviceOrientation: String
    public let app: App?

    public struct App: Codable, Sendable, Equatable {
        public let bundleID: String
        public let state: Int
        /// XCUITest's runningForeground state. Missing frames in this state are transient,
        /// rather than a reason to skip geometry settling.
        public var isForeground: Bool { state == 4 }
        /// Always unknown unless the audited app supplies this information.
        public let interfaceOrientation: String
        public let geometry: Geometry
    }

    public struct Geometry: Codable, Sendable, Equatable {
        public let available: Bool
        public let reason: String?
        /// App and window frames in XCUITest points, without coordinate transformations.
        public let appFrame: Rectangle?
        public let windows: [Rectangle]
    }

    public struct Rectangle: Codable, Sendable, Equatable {
        public let x: Double
        public let y: Double
        public let width: Double
        public let height: Double
    }
}

public struct SimulatorOrientationResult: Codable, Sendable {
    public let requested: SimulatorOrientation?
    public let prior: SimulatorState?
    public let observed: SimulatorState
}

/// Includes the last actual readback even if a later request fails or times out.
public struct SimulatorOrientationError: Error, LocalizedError, Codable, Sendable {
    public let message: String
    public let requested: SimulatorOrientation?
    public let prior: SimulatorState?
    public let lastObserved: SimulatorState?

    public var errorDescription: String? {
        let state = lastObserved.flatMap { try? JSONEncoder().encode($0) }
            .flatMap { String(data: $0, encoding: .utf8) } ?? "unavailable"
        return "\(message); last observed state: \(state)"
    }
}
