import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeXCUI

@Suite struct XCUITypeTextTests {
    private let target = Target(surface: .mac, locator: "fixture", windowTitle: "Credentials")

    private func run(
        _ driver: TextEntryDriver, secureQuery: Bool = false, on suppliedTarget: Target? = nil
    ) async -> ScriptRunner.Outcome {
        let target = suppliedTarget ?? self.target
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
        #expect(await driver.events.contains("focus w0/f1"))
        #expect(await driver.events.contains("press w0/f1"))
    }

    @Test(arguments: [false, true])
    func successfulPressMustActuallyMoveFocus(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .pressDoesNothing)
        expectFocusFailure(await run(driver, secureQuery: secure))
        await expectUnchanged(driver)
        #expect(await driver.events == ["describe", "focus w0/f1", "press w0/f1", "describe"])
    }

    @Test(arguments: [false, true])
    func acquiredFocusAllowsTyping(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .acquiresFocus)
        let outcome = await run(driver, secureQuery: secure)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == [
            "describe", "focus w0/f1", "press w0/f1", "describe", "verify w0/f1", "type"
        ])
        #expect(await driver.fields.map(\.value) == ["metadata", "seedsynthetic-canary"])
    }

    /// A SwiftUI SecureField offers AXShowMenu and AXConfirm, no AXPress, so
    /// AXFocused is the only way in. Nothing is pressed once it works.
    @Test(arguments: [false, true], [false, true])
    func axFocusedReachesAFieldWithoutPress(_ secure: Bool, _ live: Bool) async throws {
        let driver = TextEntryDriver(secure: secure, behavior: .focusAcquiresFocus, wireTransport: live)
        let name = "typing-\(UUID().uuidString)"
        var target = self.target
        if live {
            try LiveSession.save(
                .init(name: name, target: target.description, port: 1,
                      token: "unused", pid: ProcessInfo.processInfo.processIdentifier))
            target = Target(surface: .live, locator: name)
        }
        defer { if live { LiveSession.remove(name) } }
        let outcome = await run(driver, secureQuery: secure, on: target)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "focus w0/f1", "describe", "verify w0/f1", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seedsynthetic-canary"])
    }

    @Test(arguments: [false, true])
    func acceptedFocusMustActuallyMoveFocus(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .focusDoesNothing)
        expectFocusFailure(await run(driver, secureQuery: secure))
        await expectUnchanged(driver)
        #expect(await driver.events == ["describe", "focus w0/f1", "describe"])
    }

    @Test(arguments: [false, true])
    func alreadyFocusedTargetIsCheckedAgain(_ secure: Bool) async {
        let driver = TextEntryDriver(secure: secure, behavior: .alreadyFocused)
        let outcome = await run(driver, secureQuery: secure)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "describe", "verify w0/f1", "type"])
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
        #expect(await driver.events == ["describe", "describe", "verify w0/f1", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seed"])
    }

    @Test(arguments: [false, true], [false, true])
    func focusChangeBeforeDeliveryRefusesAllText(_ secure: Bool, _ live: Bool) async throws {
        let driver = TextEntryDriver(secure: secure, behavior: .focusChangesBeforeTyping, wireTransport: live)
        let name = "typing-\(UUID().uuidString)"
        var target = self.target
        if live {
            try LiveSession.save(.init(name: name, target: target.description, port: 1,
                                       token: "unused", pid: ProcessInfo.processInfo.processIdentifier))
            target = Target(surface: .live, locator: name)
        }
        defer { if live { LiveSession.remove(name) } }
        expectFocusFailure(await run(driver, secureQuery: secure, on: target))
        await expectUnchanged(driver)
        #expect(await driver.events == ["describe", "describe", "verify w0/f1"])
    }

    @Test(arguments: [false, true], [false, true])
    func samePathNativeReplacementRefusesBeforeTyping(_ secure: Bool, _ live: Bool) async throws {
        let driver = TextEntryDriver(secure: secure, behavior: .replacesNativeIdentity, wireTransport: live)
        let name = "typing-\(UUID().uuidString)"
        var target = self.target
        if live {
            try LiveSession.save(
                .init(name: name, target: target.description, port: 1,
                      token: "unused", pid: ProcessInfo.processInfo.processIdentifier))
            target = Target(surface: .live, locator: name)
        }
        defer { if live { LiveSession.remove(name) } }
        expectFocusFailure(await run(driver, secureQuery: secure, on: target))
        await expectUnchanged(driver)
        // Path, identifier, role, raw role, and focus all still match, so the
        // action reaches delivery. Trusting the rebuilt path would type.
        #expect(await driver.events == ["describe", "describe", "verify w0/f1"])
    }

    @Test(arguments: [false, true])
    func encodedDeliveryTypesOnlyTheRetainedField(_ secure: Bool) async throws {
        let driver = TextEntryDriver(secure: secure, behavior: .alreadyFocused, wireTransport: true)
        let name = "typing-\(UUID().uuidString)"
        var target = self.target
        try LiveSession.save(
            .init(name: name, target: target.description, port: 1,
                  token: "unused", pid: ProcessInfo.processInfo.processIdentifier))
        target = Target(surface: .live, locator: name)
        defer { LiveSession.remove(name) }
        let outcome = await run(driver, secureQuery: secure, on: target)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "describe", "verify w0/f1", "type"])
        #expect(await driver.fields.map(\.value) == ["metadata", "seedsynthetic-canary"])
    }
}

/// Typing succeeds on whichever field has focus, reproducing the dangerous
/// success path rather than making the driver reject a wrong-field delivery.
private actor TextEntryDriver: UIDriver {
    enum Behavior: Sendable {
        case pressFails, pressDoesNothing, acquiresFocus, alreadyFocused
        case focusLost, describeFails, replacesTarget, typingFails
        case focusChangesBeforeTyping, replacesNativeIdentity
        /// AXFocused is settable: setting it moves focus, or is accepted and
        /// moves nothing. Every other behavior refuses it, leaving the press.
        case focusAcquiresFocus, focusDoesNothing
    }

    nonisolated let targetDescription = "mac:fixture#Credentials"
    private(set) var fields: [UINode]
    private(set) var events: [String] = []
    private let behavior: Behavior
    private let wireTransport: Bool
    private var describes = 0

    init(secure: Bool, behavior: Behavior, wireTransport: Bool = false) {
        self.behavior = behavior
        self.wireTransport = wireTransport
        let focused = [
            Behavior.alreadyFocused, .focusLost, .typingFails, .focusChangesBeforeTyping,
            .replacesNativeIdentity
        ].contains(behavior)
        fields = [
            UINode(id: "w0/f0", role: "textfield", rawRole: "AXTextField",
                   value: "metadata", identifier: "first-field-id", focused: !focused,
                   nativeIdentity: "native-w0-f0"),
            UINode(id: "w0/f1", role: "textfield",
                   rawRole: secure ? "AXTextField/AXSecureTextField" : "AXTextField",
                   value: "seed", identifier: "second-field-id", focused: focused,
                   actions: ["AXShowMenu", "AXConfirm"], nativeIdentity: "native-w0-f1")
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
                case .replacesNativeIdentity:
                    // Same path, identifier, role, and focus. Another record's
                    // field now occupies the row. The native token is the only
                    // thing that still names the field that was resolved first.
                    fields[1].nativeIdentity = "native-w0-f1-replaced"
                    fields[1].focused = true
                default: break
            }
        }
        return fields
    }

    func perform(_ received: UIAction) throws -> ActionResult {
        if behavior == .focusChangesBeforeTyping {
            fields[0].focused = true
            fields[1].focused = false
        }
        switch try deliveredAction(received) {
            case .press(let id):
                try press(id)
            case .focus(let id):
                try focus(id)
            case .typeInto(let id, let text, let nativeIdentity):
                try typeInto(id, text: text, nativeIdentity: nativeIdentity)
            case .type(let text):
                // Untargeted typing still succeeds on the wrong focused field.
                try type(text)
            case .setValue(let id, let value):
                events.append("setValue")
                if let index = fields.firstIndex(where: { $0.id == id }) { fields[index].value = value }
            default:
                throw LoupeError.unsupported("unexpected action")
        }
        return ActionResult(message: "fixture action succeeded")
    }

    private func press(_ id: String) throws {
        events.append("press \(id)")
        if behavior == .pressFails {
            throw LoupeError.unsupported("field does not advertise AXPress")
        }
        if behavior == .acquiresFocus {
            fields[0].focused = false
            fields[1].focused = true
        }
    }

    private func focus(_ id: String) throws {
        events.append("focus \(id)")
        switch behavior {
            case .focusAcquiresFocus:
                fields[0].focused = false
                fields[1].focused = true
            case .focusDoesNothing:
                break
            default:
                throw LoupeError.unsupported("field cannot take keyboard focus: its AXFocused is not settable")
        }
    }

    /// Refuse a focused replacement that only shares the path.
    ///
    /// Trusting the rebuilt path would type into the field now cached there.
    /// The token has to name that same field, or nothing is written.
    private func typeInto(_ id: String, text: String, nativeIdentity: String?) throws {
        events.append("verify \(id)")
        guard let atPath = fields.first(where: { $0.id == id }), atPath.focused else {
            throw LoupeError.failed(
                "keyboard focus moved before delivery — press Tab to the intended field")
        }
        guard let nativeIdentity, atPath.nativeIdentity == nativeIdentity else {
            throw LoupeError.failed(
                "keyboard focus is no longer on \(id). Typing stopped to avoid another field. "
                    + "Focus the intended field first — click it or press Tab to it — "
                    + "then retry typeText.")
        }
        try type(text)
    }

    private func deliveredAction(_ action: UIAction) throws -> UIAction {
        // Exercise the real live-session codec rather than silently accepting a
        // target that would disappear between the client's and server's actions.
        guard wireTransport else { return action }
        let data = try JSONEncoder().encode(LiveSession.ActionWire(action))
        return try #require(JSONDecoder().decode(LiveSession.ActionWire.self, from: data).action)
    }

    private func type(_ text: String) throws {
        events.append("type")
        if behavior == .typingFails { throw LoupeError.failed("fixture typing failed") }
        if let index = fields.firstIndex(where: \.focused) {
            fields[index].value = (fields[index].value ?? "") + text
        }
    }
}
