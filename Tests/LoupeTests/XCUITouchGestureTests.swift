import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeXCUI

@Suite struct XCUITouchGestureTests {
    private static let mac = Target(surface: .mac, locator: "fixture", windowTitle: "Photos")
    private static let sim = Target(surface: .sim, locator: "booted")
    private static let web = Target(surface: .web, locator: "https://example.com")

    private func run(_ driver: GestureDriver, _ body: String, on target: Target)
        async -> ScriptRunner.Outcome {
        var runner = ScriptRunner(defaultTarget: target)
        runner.driverFactory = { _, _ in driver }
        return await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication()
            \(body)
            """, fileName: "touch-gestures.swift")
    }

    @Test func simulatorDoubleTapAndLongPressReachTheDriver() async {
        let script = """
            app.cells["photo"].doubleTap()
            app.cells["photo"].doubleClick()
            app.cells["photo"].press(forDuration: 2)
            """
        let driver = GestureDriver()
        let outcome = await run(driver, script, on: Self.sim)
        guard case .passed = outcome.result else {
            Issue.record("expected the gestures to pass, got \(outcome.result)")
            return
        }
        let actions = await driver.events.filter { $0 != "describe" }
        #expect(actions == ["doubletap:w0/c0", "doubletap:w0/c0", "longpress:w0/c0@2.0"])
    }

    @Test func simulatorRefusesAHoldPastTheRequestDeadline() async {
        let driver = GestureDriver()
        let outcome = await run(driver, #"app.cells["photo"].press(forDuration: 150)"#, on: Self.sim)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected press(forDuration: 150) to fail, got \(outcome.result)")
            return
        }
        #expect(message.contains("at most 60 seconds"))
        #expect(await driver.events == ["describe"])
    }

    @Test func macDoubleTapNamesCursorDoubleClick() async {
        for call in ["doubleTap()", "doubleClick()"] {
            let driver = GestureDriver()
            let outcome = await run(driver, #"app.cells["photo"].\#(call)"#, on: Self.mac)
            guard case .failed(let message) = outcome.result else {
                Issue.record("expected \(call) to fail on macOS, got \(outcome.result)")
                continue
            }
            #expect(message.contains("cursorDoubleClick()"))
            #expect(await driver.events == ["describe"])
        }
    }

    @Test func macRefusesATimedPress() async {
        let driver = GestureDriver()
        let outcome = await run(driver, #"app.cells["photo"].press(forDuration: 2)"#, on: Self.mac)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected press(forDuration:) to fail on macOS, got \(outcome.result)")
            return
        }
        #expect(message.contains("press(forDuration:)"))
        #expect(await driver.events == ["describe"])
    }

    @Test func cursorDoubleClickClicksTheFrameCentreOnMac() async {
        let driver = GestureDriver()
        let outcome = await run(driver, #"app.cells["photo"].cursorDoubleClick()"#, on: Self.mac)
        guard case .passed = outcome.result else {
            Issue.record("expected cursorDoubleClick() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "cursordoubleclick:screen:60.0,40.0"])
    }

    @Test func cursorDoubleClickOnASimulatorNamesDoubleTap() async {
        let driver = GestureDriver()
        let outcome = await run(driver, #"app.cells["photo"].cursorDoubleClick()"#, on: Self.sim)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected cursorDoubleClick() to fail on a simulator, got \(outcome.result)")
            return
        }
        #expect(message.contains("doubleTap()"))
        #expect(await driver.events == ["describe"])
    }

    @Test func webRefusesAll() async {
        for call in ["doubleTap()", "press(forDuration: 1)", "cursorDoubleClick()"] {
            let driver = GestureDriver()
            let outcome = await run(driver, #"app.cells["photo"].\#(call)"#, on: Self.web)
            guard case .failed = outcome.result else {
                Issue.record("expected \(call) to fail on the web, got \(outcome.result)")
                continue
            }
            #expect(await driver.events == ["describe"])
        }
    }

    @Test func dragAndMultiTouchStillRaise() async {
        let driver = GestureDriver()
        let outcome = await run(driver, #"app.cells["photo"].twoFingerTap()"#, on: Self.sim)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected twoFingerTap() to fail, got \(outcome.result)")
            return
        }
        #expect(message.contains("not available"))
    }
}

/// One cell, recording what the script sends.
private actor GestureDriver: UIDriver {
    nonisolated let targetDescription = "fixture"
    private(set) var events: [String] = []

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) throws -> [UINode] {
        events.append("describe")
        return [
            UINode(
                id: "w0", role: "window", rawRole: "AXWindow", label: "Photos",
                children: [
                    UINode(id: "w0/c0", role: "cell", rawRole: "AXCell", identifier: "photo",
                           frame: Frame(x: 10, y: 20, width: 100, height: 40))
                ])
        ]
    }

    func perform(_ action: UIAction) throws -> ActionResult {
        events.append(action.step)
        return ActionResult(message: "fixture action succeeded")
    }
}
