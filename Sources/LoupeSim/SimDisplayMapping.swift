import Foundation

/// Contract for #103. Host metrics validate identity; they never establish it.
/// No live provider of supported cross-process membership is available on iOS 27.2.
struct SimulatorDisplayMapping: Sendable {
    struct Generation: Equatable, Sendable {
        // A new epoch is required after runner restart or observation continuity loss.
        let epoch: UUID
        let revision: UInt64
    }

    struct Ownership: Equatable, Sendable {
        let simulatorID: String
        let displayID: Int
        let displayUUID: String
        let screenIdentity: String
        let bundleID: String
        let sceneIdentity: String
        let windowIdentity: String
        let generation: Generation
    }

    /// Only a trusted adapter may supply supportedIdentity. A host request, probe,
    /// runner scene, array position, dimensions, scale or foreground state cannot.
    enum Evidence: Sendable {
        case unsupported(String)
        case observationOnly(String)
        case supportedIdentity(Ownership, api: String)
    }

    enum Outcome: Equatable, Sendable {
        case verified(Ownership)
        case unverified(String)
        case inactive
        case unsupported(String)
    }

    let simulatorID: String
    let selected: SimulatorDisplay
    let bundleID: String
    let generation: Generation
    // Must mean uninterrupted identity/ownership observation, not two equal samples.
    let continuousObservation: Bool

    func resolve(_ evidence: Evidence) -> Outcome {
        guard selected.active else { return .inactive }
        switch evidence {
            case .unsupported(let reason): return .unsupported(reason)
            case .observationOnly(let reason): return .unverified(reason)
            case .supportedIdentity(let owner, let api):
                guard continuousObservation, owner.generation == generation else {
                    return .unverified("mapping generation is stale or observation continuity is missing")
                }
                guard owner.simulatorID == simulatorID, owner.displayID == selected.displayId,
                      UUID(uuidString: owner.displayUUID) == UUID(uuidString: selected.uniqueId),
                      UUID(uuidString: owner.displayUUID) != nil,
                      owner.bundleID == bundleID,
                      !owner.screenIdentity.isEmpty, !owner.sceneIdentity.isEmpty,
                      !owner.windowIdentity.isEmpty, !api.isEmpty else {
                    return .unverified("selected display and target window membership are not proven")
                }
                return .verified(owner)
        }
    }

    /// Current public-API adapter. Never promotes target instrumentation to proof.
    func resolvePublicAPIs() -> Outcome {
        resolve(.unsupported("iOS 27.2 UIScreen/XCUIScreen expose no host display ID/UUID "
            + "or arbitrary-target scene/window membership association"))
    }
}

/// The owner serializes events with observations and delivery. Increment for every
/// display/geometry/scene/window change, even if a later sample equals an old one.
/// Stream gaps, reconnects and restarts discard the epoch rather than reuse tokens.
struct SimulatorMappingGeneration: Sendable {
    private(set) var current = SimulatorDisplayMapping.Generation(epoch: UUID(), revision: 0)

    mutating func invalidate() {
        if current.revision == .max {
            resetContinuity()
        } else {
            current = .init(epoch: current.epoch, revision: current.revision + 1)
        }
    }

    mutating func resetContinuity() {
        current = .init(epoch: UUID(), revision: 0)
    }
}
