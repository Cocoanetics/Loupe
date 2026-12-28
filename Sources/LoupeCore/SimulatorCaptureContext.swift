import Foundation

/// Full photographed simulator display metrics. Cropping never changes this value.
/// A raw screenshot has no interactive generation; metadata alone never authorizes input.
public struct SimulatorCaptureContext: Codable, Sendable, Equatable {
    public let displayID: Int?
    public let displayUUID: String?
    public let active: Bool?
    public let nativePixels: Frame?
    public let framebufferPixels: Frame
    public let displayPoints: Frame
    public let scale: Double
    public let scaleVerified: Bool
    public let scaleSource: String
    public let generation: Generation?

    public struct Generation: Codable, Sendable, Equatable {
        public let epoch: String
        public let revision: UInt64

        public init(epoch: String, revision: UInt64) {
            self.epoch = epoch
            self.revision = revision
        }
    }

    public init(displayID: Int? = nil, displayUUID: String? = nil, active: Bool? = nil,
                nativePixels: Frame? = nil, framebufferPixels: Frame, displayPoints: Frame,
                scale: Double, scaleVerified: Bool, scaleSource: String, generation: Generation? = nil) {
        self.displayID = displayID
        self.displayUUID = displayUUID
        self.active = active
        self.nativePixels = nativePixels
        self.framebufferPixels = framebufferPixels
        self.displayPoints = displayPoints
        self.scale = scale
        self.scaleVerified = scaleVerified
        self.scaleSource = scaleSource
        self.generation = generation
    }
}
