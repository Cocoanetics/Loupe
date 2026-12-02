import Foundation
import LoupeCore
import Testing

@testable import LoupeXCUI

@Suite struct XCUITypeTextTests {
    private let target = Target(surface: .mac, locator: "fixture", windowTitle: "Credentials")

    private func run(
        _ driver: TextEntryDriver, secureQuery: Bool = false
    ) async -> ScriptRunner.Outcome {
        var runner = ScriptRunner(defaultTarget: target)
        runner.driverFactory = { resolved, _ in
            #expect(resolved == target)
            return driver
        }
        let query = secureQuery ? "secureTextFields" : "textFields"
        return await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication()
            app.\(query)["second-field-id"].typeText("synthetic-canary")
            """, fileName: "text-entry.swift")
    }

    private func expectFocusFailure(_ outcome: ScriptRunner.Outcome) {
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected a focus failure, got \(outcome.result)")
            return
        }
        #expect(message.contains("keyboard focus"))
        #expect(message.contains("second-field-id"))
        #expect(message.contains("Tab"))
    }

    private func expectUnchanged(_ driver: TextEntryDriver) async {
        let fields = await driver.fields
        #expect(fields.map(\.value) == ["metadata", "seed"])
        let events = await driver.events
        #expect(!events.contains("type"))
        #expect(!events.contains("setValue"))
    }

    @Test(arguments: [false, true])
    func elementTypeTextRefusesWrongFocusedField(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .pressFails)
        expectFocusFailure(await run(driver))
        await expectUnchanged(driver)
        #expect(await driver.events.contains("press w0/f1"))
    }

    @Test(arguments: [false, true])
    func successfulPressMustActuallyMoveFocus(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .pressDoesNothing)
        expectFocusFailure(await run(driver, secureQuery: secure))
        await expectUnchanged(driver)
        #expect(await driver.events == ["describe", "press w0/f1", "describe"])
    }

    @Test(arguments: [false, true])
    func acquiredFocusAllowsTyping(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .acquiresFocus)
        let outcome = await run(driver, secureQuery: secure)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "press w0/f1", "describe", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seedsynthetic-canary"])
    }

    @Test(arguments: [false, true])
    func alreadyFocusedTargetIsCheckedAgain(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .alreadyFocused)
        let outcome = await run(driver, secureQuery: secure)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "describe", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seedsynthetic-canary"])
    }

    @Test(arguments: [false, true])
    func focusMustStillBeVerifiable(_ secure: Bool) async {
        for behavior in [TextEntryDriver.Behavior.focusLost, .describeFails, .replacesTarget] {
            let driver = TextEntryDriver(secure: secure, behavior: behavior)
            expectFocusFailure(await run(driver, secureQuery: secure))
            await expectUnchanged(driver)
        }
    }

    @Test(arguments: [false, true])
    func typingFailureDoesNotFallBackToValueWrite(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .typingFails)
        let outcome = await run(driver, secureQuery: secure)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected typing to fail, got \(outcome.result)")
            return
        }
        #expect(message.contains("fixture typing failed"))
        #expect(await driver.events == ["describe", "describe", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seed"])
    }
}

/// Typing succeeds on whichever field has focus, reproducing the dangerous
/// success path rather than making the driver reject a wrong-field delivery.
private actor TextEntryDriver: UIDriver {
    enum Behavior: Sendable {
        case pressFails, pressDoesNothing, acquiresFocus, alreadyFocused
        case focusLost, describeFails, replacesTarget, typingFails
    }

    nonisolated let targetDescription = "mac:fixture#Credentials"
    private(set) var fields: [UINode]
    private(set) var events: [String] = []
    private let behavior: Behavior
    private var describes = 0

    init(secure: Bool, behavior: Behavior) {
        self.behavior = behavior
        let focused = [Behavior.alreadyFocused, .focusLost, .typingFails].contains(behavior)
        fields = [
            UINode(id: "w0/f0", role: "textfield", rawRole: "AXTextField",
                   value: "metadata", identifier: "first-field-id", focused: !focused),
            UINode(id: "w0/f1", role: "textfield",
                   rawRole: secure ? "AXTextField/AXSecureTextField" : "AXTextField",
                   value: "seed", identifier: "second-field-id", focused: focused,
                   actions: ["AXShowMenu", "AXConfirm"])
        ]
    }

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) throws -> [UINode] {
        events.append("describe")
        describes += 1
        if describes > 1 {
            switch behavior {
                case .describeFails:
                    throw LoupeError.failed("fixture focus read failed")
                case .focusLost:
                    fields[0].focused = true
                    fields[1].focused = false
                case .replacesTarget:
                    // The same query now matches a focused field in a different
                    // window. Rebinding the query must not authorize typing.
                    fields[1].id = "w1/f1"
                    fields[1].focused = true
                default: break
            }
        }
        return fields
    }

    func perform(_ action: UIAction) throws -> ActionResult {
        switch action {
            case .press(let id):
                events.append("press \(id)")
                if behavior == .pressFails {
                    throw LoupeError.unsupported("field does not advertise AXPress")
                }
                if behavior == .acquiresFocus {
                    fields[0].focused = false
                    fields[1].focused = true
                }
            case .type(let text):
                events.append("type")
                if behavior == .typingFails { throw LoupeError.failed("fixture typing failed") }
                if let index = fields.firstIndex(where: \.focused) {
                    fields[index].value = (fields[index].value ?? "") + text
                }
            case .setValue(let id, let value):
                events.append("setValue")
                if let index = fields.firstIndex(where: { $0.id == id }) { fields[index].value = value }
            default:
                throw LoupeError.unsupported("unexpected action")
        }
        return ActionResult(message: "fixture action succeeded")
    }
}
