import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

// Keep the shared bridge fixture under the geometry suite's serialization.
extension SimGeometryTests {
    /// Which bridge endpoint each launch verb reaches. `/launch` is XCUI's
    /// relaunching `launch()`; `/activate` must leave a running copy, and the
    /// options it was started with, alone.
    @Suite struct SimLaunchRouteTests {
        @Test func launchWithOptionsThenActivateSendsLaunchThenActivate() async throws {
            let fixture = GeometryFixture()
            let bridge = fixture.bridge()
            defer { bridge.session.invalidateAndCancel() }
            let driver = fixture.driver(connection: bridge)
            _ = try await driver.launch(
                "com.example.Fixture", arguments: ["-backend", "http://127.0.0.1:8080"],
                environment: ["FIXTURE_BACKEND": "local"])
            _ = try await driver.activate("com.example.Fixture", environment: ["FIXTURE_BACKEND": "local"])

            let routes = fixture.paths.value.filter { $0 == "/launch" || $0 == "/activate" }
            #expect(routes == ["/launch", "/activate"])
            let launched = try #require(fixture.actions.value.first)
            #expect(launched["environment"] as? [String: String] == ["FIXTURE_BACKEND": "local"])
            #expect(launched["arguments"] as? [String] == ["-backend", "http://127.0.0.1:8080"])
            // Still carried, so a copy that has quit since is started with them;
            // a running one is only activated by the runner.
            #expect(fixture.actions.value.last?["environment"] as? [String: String] == ["FIXTURE_BACKEND": "local"])
        }
    }
}
