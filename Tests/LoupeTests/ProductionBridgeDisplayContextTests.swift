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
}
