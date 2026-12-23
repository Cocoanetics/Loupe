import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeXCUI

@Suite struct XCUILaunchOptionsTests {
    private let target = Target(surface: .sim, locator: "booted")

    private func run(_ driver: any UIDriver, _ body: String) async -> ScriptRunner.Outcome {
        var runner = ScriptRunner(defaultTarget: target)
        runner.driverFactory = { _, _ in driver }
        return await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication(bundleIdentifier: "com.example.Fixture")
            \(body)
            """, fileName: "launch-options.swift")
    }

    @Test func launchForwardsArgumentsAndEnvironment() async {
        let driver = LaunchingDriver()
        let outcome = await run(driver, """
            app.launchArguments = ["-backend", "http://127.0.0.1:8080"]
            app.launchEnvironment = ["FIXTURE_BACKEND": "local"]
            app.setLaunchEnvironment("FIXTURE_USER", "alice")
            app.launch()
            """)
        guard case .passed = outcome.result else {
            Issue.record("expected launch() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == [
            "launch:com.example.Fixture args=-backend http://127.0.0.1:8080 "
                + "env=FIXTURE_BACKEND=local,FIXTURE_USER=alice"
        ])
    }

    @Test func launchWithoutOptionsStaysAPlainLaunch() async {
        let driver = LaunchingDriver()
        let outcome = await run(driver, "app.launch()")
        guard case .passed = outcome.result else {
            Issue.record("expected launch() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["launch:com.example.Fixture"])
    }

    @Test func activateAfterLaunchDoesNotRestartTheApp() async {
        let driver = LaunchingDriver()
        let outcome = await run(driver, """
            app.launchEnvironment = ["FIXTURE_BACKEND": "local"]
            app.launch()
            app.activate()
            """)
        guard case .passed = outcome.result else {
            Issue.record("expected launch() then activate() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == [
            "launch:com.example.Fixture args= env=FIXTURE_BACKEND=local",
            "activate:com.example.Fixture args= env=FIXTURE_BACKEND=local"
        ])
    }

    @Test func activateWithoutOptionsNeverRelaunches() async {
        let driver = LaunchingDriver()
        let outcome = await run(driver, "app.activate()")
        guard case .passed = outcome.result else {
            Issue.record("expected activate() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["activate:com.example.Fixture args= env="])
    }

    @Test func activateHandsTheOptionsToTheDriver() async {
        let driver = LaunchingDriver()
        let outcome = await run(driver, """
            app.launchArguments = ["-fixture"]
            app.activate()
            """)
        guard case .passed = outcome.result else {
            Issue.record("expected activate() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["activate:com.example.Fixture args=-fixture env="])
    }

    @Test func pagesAndSessionsRefuseOptions() async {
        for target in ["web:https://example.com", "@phone"] {
            let driver = LaunchingDriver()
            let outcome = await run(driver, """
                let other = XCUIApplication(target: "\(target)")
                other.launchEnvironment = ["FIXTURE_BACKEND": "local"]
                other.launch()
                """)
            guard case .failed(let message) = outcome.result else {
                Issue.record("expected launch() on \(target) to fail, got \(outcome.result)")
                continue
            }
            #expect(message.contains("launchEnvironment/launchArguments"))
            #expect(await driver.events.isEmpty)
        }
    }

    @Test func driverThatCannotDeliverOptionsRefuses() async {
        let driver = PlainDriver()
        let outcome = await run(driver, """
            app.launchEnvironment = ["FIXTURE_BACKEND": "local"]
            app.launch()
            """)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected launch() to fail, got \(outcome.result)")
            return
        }
        #expect(message.contains("launchEnvironment/launchArguments"))
        #expect(await driver.events.isEmpty)
    }
}

/// Records which launch route each call took, and with what.
private actor LaunchingDriver: AppLaunchingDriver {
    nonisolated let targetDescription = "sim:booted"
    private(set) var events: [String] = []

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) throws -> [UINode] { [] }

    func perform(_ action: UIAction) throws -> ActionResult {
        events.append(action.step)
        return ActionResult(message: "launched")
    }

    func launch(_ app: String, arguments: [String], environment: [String: String]) throws
        -> ActionResult {
        events.append(Self.event("launch", app, arguments, environment))
        return ActionResult(message: "launched \(app)")
    }

    func activate(_ app: String, arguments: [String], environment: [String: String]) throws
        -> ActionResult {
        events.append(Self.event("activate", app, arguments, environment))
        return ActionResult(message: "activated \(app)")
    }

    private static func event(
        _ verb: String, _ app: String, _ arguments: [String], _ environment: [String: String]
    ) -> String {
        let env = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return "\(verb):\(app) args=\(arguments.joined(separator: " ")) env=\(env.joined(separator: ","))"
    }
}

/// A driver with no way to pass options, whose plain launch still says "launched".
private actor PlainDriver: UIDriver {
    nonisolated let targetDescription = "sim:booted"
    private(set) var events: [String] = []

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) throws -> [UINode] { [] }

    func perform(_ action: UIAction) throws -> ActionResult {
        events.append(action.step)
        return ActionResult(message: "launched")
    }
}
