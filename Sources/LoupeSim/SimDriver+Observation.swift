import Foundation
import LoupeCore

/// Tree and conversion geometry from one verified display generation.
public struct SimulatorDescription: Sendable {
    public let roots: [UINode]
    public let geometry: SimulatorGeometry
}

extension SimDriver {
    private struct ObservationChanged: Error {}

    /// Read-only mismatches restart the complete observation once. Transport,
    /// cancellation and unsupported membership failures propagate immediately.
    public func contextualDescribe(_ options: DescribeOptions = .default) async throws -> SimulatorDescription {
        try await observe { bridge in
            let before = try await bridge.geometry()
            try self.requireExpected(before)
            let described = try await bridge.contextualDescription()
            let after = try await bridge.geometry()
            try Self.requireSame(before, after, described: described.context)
            return SimulatorDescription(roots: try Self.filtered(described.roots, options: options), geometry: after)
        }
    }

    public func contextualCapture(_ options: CaptureOptions = .default,
                                  describe: DescribeOptions = .default) async throws
        -> (capture: Capture, description: SimulatorDescription) {
        try await observe { bridge in
            let before = try await bridge.geometry()
            try self.requireExpected(before)
            let shot = try await self.capture(options)
            let described = try await bridge.contextualDescription()
            let after = try await bridge.geometry()
            try Self.requireSame(before, after, described: described.context)
            guard let context = shot.simulatorContext,
                  Self.matches(context, geometry: after, requireGeneration: false) else {
                throw ObservationChanged()
            }
            let paired = SimulatorCaptureContext(
                displayID: context.displayID ?? after.displayContext.hostSelection?.displayId,
                displayUUID: context.displayUUID ?? after.displayContext.hostSelection?.uniqueId,
                active: context.active ?? after.displayContext.hostSelection?.active,
                nativePixels: context.nativePixels ?? after.displayContext.hostSelection.map {
                    Frame(x: 0, y: 0, width: $0.nativeSize[0], height: $0.nativeSize[1])
                }, framebufferPixels: context.framebufferPixels,
                displayPoints: context.displayPoints, scale: context.scale, scaleVerified: context.scaleVerified,
                scaleSource: context.scaleSource,
                generation: .init(epoch: after.displayContext.epoch, revision: after.displayContext.generation))
            let capture = Capture(png: shot.png, pointSize: shot.pointSize, scale: shot.scale, target: shot.target,
                                  timestamp: shot.timestamp, notes: shot.notes, crop: shot.crop,
                                  simulatorContext: paired)
            let description = SimulatorDescription(
                roots: try Self.filtered(described.roots, options: describe), geometry: after)
            return (capture, description)
        }
    }

    public func contextualPoint(x: Double, y: Double, space: CoordinateSpace,
                                description: SimulatorDescription) throws -> CGPoint {
        try requireExpected(description.geometry)
        return try devicePoint(x: x, y: y, space: space, geometry: description.geometry)
    }

    private func observe<T: Sendable>(_ body: @escaping @Sendable (Bridge) async throws -> T) async throws -> T {
        try await withOperation {
            let deadline = Date().addingTimeInterval(90)
            return try await Bridge.$observationDeadline.withValue(deadline) {
                for attempt in 0..<2 {
                    try Task.checkCancellation()
                    guard Date() < deadline else { break }
                    let bridge = try await self.bridge(displayScoped: true)
                    do { return try await body(bridge) } catch is ObservationChanged {
                        if attempt == 1 { break }
                    }
                }
                throw LoupeError.failed("simulator display changed during observation; capture and describe again")
            }
        }
    }

    private static func requireSame(_ before: SimulatorGeometry, _ after: SimulatorGeometry,
                                    described: SimulatorGeometry.DisplayContext) throws {
        try before.displayContext.requireSupportedInput()
        try after.displayContext.requireSupportedInput()
        guard before.signature == after.signature, before.displayContext == after.displayContext,
              described == after.displayContext else { throw ObservationChanged() }
    }

    func requireExpected(_ geometry: SimulatorGeometry) throws {
        try geometry.displayContext.requireSupportedInput()
        guard let expectedContext else { return }
        guard Self.matches(expectedContext, geometry: geometry, requireGeneration: true) else {
            throw LoupeError.failed("stale or unverified capture context; capture and describe again before input")
        }
    }

    private static func matches(_ context: SimulatorCaptureContext, geometry: SimulatorGeometry,
                                requireGeneration: Bool) -> Bool {
        let host = geometry.displayContext.hostSelection
        if let id = context.displayID, host?.displayId != id { return false }
        if let uuid = context.displayUUID, host?.uniqueId != uuid { return false }
        if requireGeneration {
            guard let generation = context.generation,
                  generation.epoch == geometry.displayContext.epoch,
                  generation.revision == geometry.displayContext.generation else { return false }
        }
        return context.active != false && context.scaleVerified && geometry.scaleVerification.verified
            && context.scale == geometry.backingScale && context.framebufferPixels == geometry.capturePixels
            && context.displayPoints == geometry.displayFrame
    }

    private static func filtered(_ roots: [UINode], options: DescribeOptions) throws -> [UINode] {
        if let root = options.root, !root.isEmpty {
            guard let branch = roots.compactMap({ $0.subtree(withID: root) }).first else {
                throw LoupeError.nodeNotFound(root)
            }
            return prune([branch], options: options, depth: 0)
        }
        return prune(roots, options: options, depth: 0)
    }
}
