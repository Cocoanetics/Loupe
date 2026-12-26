import Foundation
@testable import LoupeSim
import Testing

struct SimDisplayMappingTests {
    private let outer = "AA025454-BDC2-4CC0-B918-6DDEFC486E6C"
    private let inner = "F4EA0D02-14C8-438F-A7C2-5E76DFE0F5A8"

    // All supportedIdentity receipts here are synthetic trusted-adapter fixtures.
    // They are not observations of a working public UIKit/XCUI mapping API.
    private func request(_ generation: SimulatorDisplayMapping.Generation,
                         active: Bool = true, continuous: Bool = true) -> SimulatorDisplayMapping {
        .init(simulatorID: "owned", selected: .init(displayId: 1, uniqueId: outer, active: active,
              nativeSize: [1000, 1000], pointScale: 3, currentOrientation: "rot0"),
              bundleID: "target", generation: generation, continuousObservation: continuous)
    }

    private func owner(_ generation: SimulatorDisplayMapping.Generation, displayID: Int = 1,
                       uuid: String? = nil, window: String = "window", bundle: String = "target")
        -> SimulatorDisplayMapping.Ownership {
        .init(simulatorID: "owned", displayID: displayID, displayUUID: uuid ?? outer,
              screenIdentity: "screen", bundleID: bundle, sceneIdentity: "scene",
              windowIdentity: window, generation: generation)
    }

    @Test func equalMetricsDoNotAuthorizeDifferentIdentity() {
        let generation = SimulatorMappingGeneration().current
        let mapping = request(generation)
        let matching = owner(generation)
        #expect(mapping.resolve(.supportedIdentity(matching, api: "synthetic")) == .verified(matching))
        for mismatch in [owner(generation, displayID: 3), owner(generation, uuid: inner),
                         owner(generation, window: ""), owner(generation, bundle: "runner")] {
            guard case .unverified = mapping.resolve(.supportedIdentity(mismatch, api: "synthetic")) else {
                Issue.record("must reject differing host identity or missing target ownership")
                continue
            }
        }
    }

    @Test func observationsAndInactiveTargetsNeverAuthorize() {
        let generation = SimulatorMappingGeneration().current
        let mapping = request(generation)
        for observation in ["equal metrics/scale", "index 0", "foreground", "target probe", "runner scene"] {
            #expect(mapping.resolve(.observationOnly(observation)) == .unverified(observation))
        }
        guard case .unsupported = mapping.resolvePublicAPIs() else {
            Issue.record("public adapter must fail closed")
            return
        }
        #expect(request(generation, active: false).resolvePublicAPIs() == .inactive)
        let result = request(generation, continuous: false)
            .resolve(.supportedIdentity(owner(generation), api: "synthetic"))
        guard case .unverified = result else { Issue.record("sampled equality is insufficient"); return }
    }

    @Test func foldAwayAndBackAndSceneReplacementInvalidateOldReceipt() {
        var clock = SimulatorMappingGeneration()
        let old = owner(clock.current)
        clock.invalidate() // fold away
        clock.invalidate() // fold back: identical ID, UUID, metrics and scene
        let returned = request(clock.current).resolve(.supportedIdentity(old, api: "synthetic"))
        guard case .unverified = returned else { Issue.record("old token revived after fold"); return }
        let priorScene = owner(clock.current)
        clock.invalidate() // scene/window replacement, even with identical metrics
        let replaced = request(clock.current).resolve(.supportedIdentity(priorScene, api: "synthetic"))
        guard case .unverified = replaced else { Issue.record("scene replacement reused generation"); return }
        let beforeGap = clock.current
        clock.resetContinuity()
        #expect(clock.current.epoch != beforeGap.epoch)
    }
}
