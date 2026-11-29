import Foundation
import LoupeKit
import Testing

@testable import LoupeXCUI

@Suite struct XCUIKeyModifierTests {
    @Test func reportedCommandShiftShortcut() async {
        let driver = ShortcutDriver()
        var runner = ScriptRunner()
        runner.driverFactory = { target, _ in
            await driver.acquire(target)
            return driver
        }
        let outcome = await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication(target: "mac:com.cocoanetics.MissionControl")
            app.typeKey("g", modifierFlags: [.command, .shift])
            """, fileName: "shortcut.swift")
        guard case .passed = outcome.result else {
            Issue.record("expected a pass, got \(outcome.result)")
            return
        }
        let events = await driver.events
        #expect(events == [
            "acquire mac:com.cocoanetics.MissionControl", "prepare", "key cmd+shift+g", "shutdown"
        ])
    }
}

private actor ShortcutDriver: UIDriver {
    nonisolated let targetDescription = "recording shortcut driver"
    private(set) var events: [String] = []

    func acquire(_ target: Target) { events.append("acquire \(target)") }
    func prepare() { events.append("prepare") }
    func shutdown() { events.append("shutdown") }

    func capture(_ options: CaptureOptions) throws -> Capture {
        events.append("capture")
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) -> [UINode] {
        events.append("describe")
        return []
    }

    func perform(_ action: UIAction) -> ActionResult {
        if case .key(let combination) = action {
            events.append("key \(combination)")
        } else {
            events.append("unexpected action \(action)")
        }
        return ActionResult(message: "recorded")
    }
}
