import Foundation
import Testing

/// Compiles the runner's actual policy through the DescribedElement.swift link.
struct ProductionBridgeDisplayContextTests {
    @Test func multipleActiveScreensCannotBecomeVerifiedByReturningToOne() throws {
        var context = RunnerDisplayContext()
        let first = context.value
        #expect(throws: RunnerDisplayContext.Rejection.self) {
            try context.observe(activeScreens: 2, selection: nil)
        }
        #expect(throws: RunnerDisplayContext.Rejection.self) {
            try context.observe(activeScreens: 1, selection: nil)
        }
        #expect(!RunnerDisplayContext.matches(first, context.value))
    }

    @Test func differentIdentityWithIdenticalMetricsInvalidatesGeneration() throws {
        var context = RunnerDisplayContext()
        var selection: [String: Any] = ["displayId": 1, "uniqueId": "outer", "active": true,
            "nativeSize": [1000, 1000], "pointScale": 2]
        try context.observe(activeScreens: 1, selection: selection)
        let original = context.value
        selection["displayId"] = 3
        selection["uniqueId"] = "inner"
        try context.observe(activeScreens: 1, selection: selection)
        #expect(!RunnerDisplayContext.matches(original, context.value))
        selection["displayId"] = 1
        selection["uniqueId"] = "outer"
        try context.observe(activeScreens: 1, selection: selection)
        #expect(!RunnerDisplayContext.matches(original, context.value))
    }

    @Test func explicitInvalidationAndRestartNeverReuseAnEpochGeneration() throws {
        var context = RunnerDisplayContext()
        let first = context.value
        context.invalidate()
        context.invalidate()
        #expect(!RunnerDisplayContext.matches(first, context.value))
        #expect(context.epoch != RunnerDisplayContext().epoch)
        #expect(throws: RunnerDisplayContext.Rejection.self) {
            try context.observe(activeScreens: 1, selection: ["active": false])
        }
    }
    @Test func switchingStableAppAndKeyboardWindowsPreservesDescribedContext() throws {
        var context = RunnerDisplayContext()
        let original = context.value
        // The native handler sees a different selected candidate list for each
        // element. These include unequal app windows and equivalent keyboard windows.
        for (index, width) in [(0, 400.0), (1, 200.0), (2, 400.0), (0, 400.0)] {
            for _ in 0..<2 { // inputGeometry reads twice using the same described context
                var geometry = Self.displayGeometry()
                geometry["selectedWindowID"] = "window-\(index)"
                geometry["windows"] = [["id": "window-\(index)", "frame": ["width": width]]]
                geometry["status"] = index == 1 ? "ambiguous" : "ready"
                geometry["bundleID"] = index == 1 ? "other.app" : "target.app"
                let changed = try context.observeGeometry(geometry)
                #expect(!changed)
                #expect(RunnerDisplayContext.matches(original, context.value))
            }
        }
    }

    @Test func actualDisplayTransitionsStillInvalidateDescribedContext() throws {
        var context = RunnerDisplayContext()
        let geometry = Self.displayGeometry()
        _ = try context.observeGeometry(geometry)
        let original = context.value
        var rotated = geometry
        rotated["deviceOrientation"] = "landscape-left"
        let changed = try context.observeGeometry(rotated)
        #expect(changed)
        #expect(!RunnerDisplayContext.matches(original, context.value))
        let returned = try context.observeGeometry(geometry)
        #expect(returned)
        #expect(!RunnerDisplayContext.matches(original, context.value))
        for field in ["displayFrame", "capturePixels", "backingScale", "scaleVerification"] {
            var changedMetric = geometry
            changedMetric.removeValue(forKey: field)
            let changed = try context.observeGeometry(changedMetric)
            #expect(changed)
            _ = try context.observeGeometry(geometry)
        }
    }

    private static func displayGeometry() -> [String: Any] {
        ["displayFrame": ["width": 1024, "height": 1366],
         "capturePixels": ["width": 2048, "height": 2732], "backingScale": 2.0,
         "scaleVerification": ["verified": true], "deviceOrientation": "portrait"]
    }

}
