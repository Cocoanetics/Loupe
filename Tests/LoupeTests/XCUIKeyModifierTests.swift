import Foundation
import LoupeKit
import SwiftScriptInterpreter
import Testing

@testable import LoupeMac
@testable import LoupeXCUI

@Suite struct XCUIKeyModifierTests {
    private let preamble = """
        import XCUIAutomation
        let app = XCUIApplication(target: "mac:com.cocoanetics.MissionControl")
        """

    private func runner(for driver: ShortcutDriver) -> ScriptRunner {
        var runner = ScriptRunner()
        runner.driverFactory = { target, _ in
            await driver.acquire(target)
            return driver
        }
        return runner
    }

    private func expectPassed(_ outcome: ScriptRunner.Outcome) {
        if case .passed = outcome.result {
            #expect(outcome.issues.isEmpty)
            #expect(outcome.attachments.isEmpty)
        } else {
            Issue.record("expected a pass, got \(outcome.result)")
        }
    }

    private func expectOnlyKey(
        _ combination: String, on driver: ShortcutDriver,
        target: String = "mac:com.cocoanetics.MissionControl"
    ) async {
        let events = await driver.events
        #expect(events == [
            "acquire \(target)", "prepare", "key \(combination)", "shutdown"
        ])
    }

    @Test func reportedCommandShiftShortcut() async {
        let driver = ShortcutDriver()
        let outcome = await runner(for: driver).run(source: """
            import XCUIAutomation
            let app = XCUIApplication(target: "mac:com.cocoanetics.MissionControl")
            app.typeKey("g", modifierFlags: [.command, .shift])
            """, fileName: "shortcut.swift")
        expectPassed(outcome)
        await expectOnlyKey("cmd+shift+g", on: driver)
    }

    @Test func plainAndEmptyModifiers() async {
        for call in [
            "app.typeKey(\"g\")", "app.typeKey(\"g\", modifierFlags: [])",
            "app.typeKey(\"g\", modifierFlags: \"\")"
        ] {
            let driver = ShortcutDriver()
            let outcome = await runner(for: driver).run(source: preamble + "\n" + call)
            expectPassed(outcome)
            await expectOnlyKey("g", on: driver)
        }
    }

}

extension XCUIKeyModifierTests {
    private func expectUnsupported(
        _ expression: String, target: String, message: String
    ) async {
        let driver = ShortcutDriver()
        let outcome = await runner(for: driver).run(source: """
            import XCUIAutomation
            let app = XCUIApplication(target: "\(target)")
            app.typeKey("g", modifierFlags: \(expression))
            """, fileName: "unsupported.swift")
        guard case .failed(let failure) = outcome.result else {
            Issue.record("expected failure for \(target) \(expression), got \(outcome.result)")
            return
        }
        #expect(failure.contains(message), "\(expression): \(failure)")
        #expect(failure.contains("unsupported.swift:3:"))
        #expect(failure.contains("app.typeKey"))
        #expect(failure.contains("`- error:"))
        let events = await driver.events
        #expect(events.isEmpty, "\(target) \(expression): \(events)")
    }

    @Test func simulatorRejectsModifiersBeforeDriverAcquisition() async {
        for expression in [
            ".command", ".shift", ".option", ".alternate", ".control", ".function",
            "[.command, .shift]", "XCUIElement.KeyModifierFlags.command", "XCUIKeyModifierFlags.shift",
            #""cmd+shift""#, #""⌘""#, #""fn""#, #""meta""#, #""meta+shift""#
        ] {
            await expectUnsupported(expression, target: "sim:booted", message: "modifier flags are unsupported on sim:")
        }
    }

    @Test func webRejectsFunctionBeforeDriverAcquisition() async {
        for expression in [
            ".function", "[.command, .function]", "XCUIElement.KeyModifierFlags.function",
            "XCUIKeyModifierFlags.function", #""fn""#, #""function""#, #""cmd+function""#, #""meta+function""#
        ] {
            await expectUnsupported(
                expression, target: "web:https://example.com", message: "function is unsupported on web:")
        }
    }

    @Test func webSupportsOtherModifiers() async {
        let target = "web:https://example.com"
        for (expression, expected) in [
            (".command", "cmd+g"), (".shift", "shift+g"), (".option", "option+g"),
            (".alternate", "option+g"), (".control", "ctrl+g"),
            ("[.control, .option, .shift, .command]", "cmd+shift+option+ctrl+g"),
            ("[XCUIKeyModifierFlags.command, .shift]", "cmd+shift+g"),
            (#""ctrl+opt+shift+cmd""#, "cmd+shift+option+ctrl+g"),
            (#""meta""#, "cmd+g"), (#""meta+shift""#, "cmd+shift+g"),
            (#""shift+meta+cmd""#, "cmd+shift+g"), (#"" META ""#, "cmd+g")
        ] {
            let driver = ShortcutDriver()
            let outcome = await runner(for: driver).run(source: """
                import XCUIAutomation
                let app = XCUIApplication(target: "\(target)")
                app.typeKey("g", modifierFlags: \(expression))
                """)
            expectPassed(outcome)
            await expectOnlyKey(expected, on: driver, target: target)
        }
    }

    @Test func webAndSimulatorAllowPlainAndEmptyModifiers() async {
        for target in ["sim:booted", "web:https://example.com"] {
            for call in [
                "app.typeKey(\"g\")", "app.typeKey(\"g\", modifierFlags: [])",
                "app.typeKey(\"g\", modifierFlags: \"\")"
            ] {
                let driver = ShortcutDriver()
                let outcome = await runner(for: driver).run(source: """
                    import XCUIAutomation
                    let app = XCUIApplication(target: "\(target)")
                    \(call)
                    """)
                expectPassed(outcome)
                await expectOnlyKey("g", on: driver, target: target)
            }
        }
    }

    @Test func liveSessionsUseUnderlyingModifierLimits() async throws {
        for (underlying, expression, message, expected) in [
            ("sim:booted", ".command", "modifier flags are unsupported on sim:", ""),
            ("web:https://example.com", ".function", "function is unsupported on web:", ""),
            ("web:https://example.com", #""cmd+fn""#, "function is unsupported on web:", ""),
            ("web:https://example.com", "[.command, .shift]", "", "cmd+shift+g"),
            ("web:https://example.com", #""meta""#, "", "cmd+g"),
            ("web:https://example.com", #""meta+shift""#, "", "cmd+shift+g"),
            ("web:https://example.com", #""meta+cmd""#, "", "cmd+g"),
            ("mac:Example", ".function", "", "fn+g"), ("sim:booted", "[]", "", "g")
        ] {
            let descriptor = LiveSession.Descriptor(
                name: "shortcut-\(UUID().uuidString)", target: underlying,
                port: 1, token: "unused", pid: ProcessInfo.processInfo.processIdentifier)
            try LiveSession.save(descriptor)
            defer { LiveSession.remove(descriptor.name) }
            let target = "@\(descriptor.name)"
            if !message.isEmpty {
                await expectUnsupported(expression, target: target, message: message)
            } else {
                let driver = ShortcutDriver()
                let outcome = await runner(for: driver).run(source: """
                    import XCUIAutomation
                    let app = XCUIApplication(target: "\(target)")
                    app.typeKey("g", modifierFlags: \(expression))
                    """)
                expectPassed(outcome)
                await expectOnlyKey(expected, on: driver, target: target)
            }
        }
    }

}

extension XCUIKeyModifierTests {
    @Test func supportedFlagsAndQualifiedConstants() async {
        let flags = [
            ("command", "cmd"), ("shift", "shift"), ("option", "option"),
            ("alternate", "option"), ("control", "ctrl"), ("function", "fn")
        ]
        for (name, token) in flags {
            for prefix in ["", "XCUIElement.KeyModifierFlags", "XCUIKeyModifierFlags"] {
                for expression in ["\(prefix).\(name)", "[\(prefix).\(name)]"] {
                    let driver = ShortcutDriver()
                    let outcome = await runner(for: driver).run(
                        source: preamble + "\napp.typeKey(\"g\", modifierFlags: \(expression))")
                    expectPassed(outcome)
                    await expectOnlyKey("\(token)+g", on: driver)
                }
            }
        }
    }

    @Test func combinationsAndVariables() async {
        let cases = [
            ("", "[.shift, .command]", "cmd+shift+g"),
            ("", "[.shift, .command, .shift, .command]", "cmd+shift+g"),
            ("", "[XCUIElement.KeyModifierFlags.command, .shift]", "cmd+shift+g"),
            ("", "[.shift, XCUIKeyModifierFlags.command]", "cmd+shift+g"),
            ("", "[.function, .control, .alternate, .shift, .command, .option]", "cmd+shift+option+ctrl+fn+g"),
            ("let flags = XCUIElement.KeyModifierFlags.command", "flags", "cmd+g"),
            ("let flags = XCUIKeyModifierFlags.shift", "[flags, .command, flags]", "cmd+shift+g"),
            ("let flags = [XCUIKeyModifierFlags.shift, XCUIElement.KeyModifierFlags.command]",
             "flags", "cmd+shift+g"),
            ("let flags = []", "flags", "g")
        ]
        for (declaration, expression, expected) in cases {
            let driver = ShortcutDriver()
            let outcome = await runner(for: driver).run(
                source: preamble + "\n\(declaration)\napp.typeKey(\"g\", modifierFlags: \(expression))")
            expectPassed(outcome)
            await expectOnlyKey(expected, on: driver)
        }
    }

    @Test func legacyStringsValidateEveryToken() async {
        let cases = [
            ("cmd+shift", "cmd+shift"), ("shift+command+cmd", "cmd+shift"),
            ("⌘+⇧", "cmd+shift"), ("alt", "option"), ("opt", "option"),
            ("option", "option"), ("⌥", "option"), ("control", "ctrl"),
            ("ctrl", "ctrl"), ("⌃", "ctrl"), ("function", "fn"), ("fn", "fn"),
            (" FUNCTION + Ctrl + option + SHIFT + command ", "cmd+shift+option+ctrl+fn")
        ]
        for (text, expected) in cases {
            let driver = ShortcutDriver()
            let outcome = await runner(for: driver).run(
                source: preamble + "\napp.typeKey(\"g\", modifierFlags: \"\(text)\")")
            expectPassed(outcome)
            await expectOnlyKey(expected + "+g", on: driver)
        }
    }

    @Test func invalidModifiersFailBeforeDriverAcquisition() async {
        let cases = [
            (".unknown", "unknown flag 'unknown'"), ("[.command, .unknown]", "unknown flag 'unknown'"),
            (".capsLock", "Caps Lock"), ("[.command, .alphaShift]", "Caps Lock"),
            ("XCUIElement.KeyModifierFlags.capsLock", "Caps Lock"),
            ("XCUIKeyModifierFlags.alphaShift", "Caps Lock"),
            ("XCUIElement.KeyModifierFlags.alphaShift", "Caps Lock"),
            ("XCUIKeyModifierFlags.capsLock", "Caps Lock"),
            (".alphaShift", "Caps Lock"), (".command(1)", "unsupported implicit member access"),
            ("17", "expected a key modifier flag"), ("true", "expected a key modifier flag"),
            ("nil", "expected a key modifier flag"), ("app", "expected a key modifier flag"),
            ("3.5", "expected a key modifier flag"),
            (#"["command": true]"#, "expected a key modifier flag"),
            ("[.command, 3]", "expected a key modifier flag"),
            ("[[.command], .shift]", "expected a key modifier flag"),
            ("[[]]", "expected a key modifier flag"),
            (#"["cmd", .shift]"#, "expected a key modifier flag"),
            (#""cmd+bogus""#, "unknown modifier token 'bogus'"),
            (#""capsLock""#, "Caps Lock"), (#""alphaShift""#, "Caps Lock"),
            (#""cmd+""#, "unknown modifier token ''"), (#""+shift""#, "unknown modifier token ''"),
            (#""cmd++shift""#, "unknown modifier token ''"), (#"" ""#, "unknown modifier token ' '"),
            ("Foreign.command", "expected a key modifier flag"),
            ("Payload.command(1)", "expected a key modifier flag")
        ]
        for (expression, message) in cases {
            let driver = ShortcutDriver()
            let source = preamble + """

                enum Foreign { case command }
                enum Payload { case command(Int) }
                app.typeKey("g", modifierFlags: \(expression))
                """
            let outcome = await runner(for: driver).run(source: source, fileName: "invalid.swift")
            guard case .failed(let failure) = outcome.result else {
                Issue.record("expected failure for \(expression), got \(outcome.result)")
                continue
            }
            #expect(failure.contains(message), "\(expression): \(failure)")
            #expect(failure.contains("invalid.swift:5:"), "\(expression): \(failure)")
            #expect(failure.contains("app.typeKey"))
            #expect(failure.contains("`- error:"))
            let events = await driver.events
            #expect(events.isEmpty, "\(expression): \(events)")
        }
    }

    @Test func driverFailureReachesTheRunnerAndStillShutsDown() async {
        let driver = ShortcutDriver(failAction: true)
        let outcome = await runner(for: driver).run(
            source: preamble + "\napp.typeKey(\"g\", modifierFlags: [.command, .shift])",
            fileName: "driver-error.swift")
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected a driver failure, got \(outcome.result)")
            return
        }
        #expect(message.contains("recording driver refused shortcut"))
        #expect(message.contains("driver-error.swift:3:"))
        await expectOnlyKey("cmd+shift+g", on: driver)
    }

    @Test func sessionPreparesCachesAndShutsDownPerRun() async {
        let driver = ShortcutDriver()
        let runner = runner(for: driver)
        let source = preamble + """

            app.typeKey("g", modifierFlags: .command)
            let sameTarget = XCUIApplication(target: "mac:com.cocoanetics.MissionControl")
            sameTarget.typeKey("g", modifierFlags: .shift)
            """
        expectPassed(await runner.run(source: source))
        expectPassed(await runner.run(source: source))
        let events = await driver.events
        let runEvents = [
            "acquire mac:com.cocoanetics.MissionControl", "prepare", "key cmd+g", "key shift+g", "shutdown"
        ]
        #expect(events == runEvents + runEvents)
    }

    @Test func generatedCommandShiftCombinationsKeepBothEventFlags() async throws {
        for expression in [
            "[.command, .shift]", "[.shift, .command, .shift]",
            "[XCUIElement.KeyModifierFlags.command, XCUIKeyModifierFlags.shift]", #""shift+cmd""#
        ] {
            let driver = ShortcutDriver()
            let outcome = await runner(for: driver).run(
                source: preamble + "\napp.typeKey(\"return\", modifierFlags: \(expression))")
            expectPassed(outcome)
            let combinations = await driver.keys
            #expect(combinations == ["cmd+shift+return"])
            let parsed = try MacKeyboard.parse(#require(combinations.first))
            #expect(parsed.key == 36)
            #expect(parsed.flags.contains(.maskCommand))
            #expect(parsed.flags.contains(.maskShift))
        }
    }

    @Test func carrierAndDeferredMarkerValidation() throws {
        let target = Target(surface: .mac, locator: "test")
        let zero = Value.opaque(typeName: KeyModifierFlags.typeName, value: KeyModifierFlags())
        #expect(try KeyModifierFlags.key("g", modifiers: zero, target: target) == "g")
        for type in [""] + KeyModifierFlags.typeNames {
            let marker = Value.enumValue(typeName: type, caseName: "command", associatedValues: [])
            #expect(try KeyModifierFlags.key("g", modifiers: marker, target: target) == "cmd+g")
        }
        for type in KeyModifierFlags.typeNames {
            let carrier = Value.opaque(typeName: type, value: KeyModifierFlags([.shift, .command]))
            #expect(try KeyModifierFlags.key("g", modifiers: carrier, target: target) == "cmd+shift+g")
        }
        let invalid: [Value] = [
            .opaque(typeName: KeyModifierFlags.typeName, value: KeyModifierFlags(rawValue: 128)),
            .opaque(typeName: "Foreign", value: KeyModifierFlags.command),
            .opaque(typeName: KeyModifierFlags.typeName, value: "command"),
            .enumValue(typeName: "Foreign", caseName: "command", associatedValues: []),
            .enumValue(typeName: "", caseName: "command", associatedValues: [.int(1)]),
            .enumValue(typeName: KeyModifierFlags.typeName, caseName: "shift", associatedValues: [.int(1)])
        ]
        for value in invalid {
            #expect(throws: RuntimeError.self) { try KeyModifierFlags.parse(value) }
            #expect(throws: RuntimeError.self) { try KeyModifierFlags.parse(.array([value])) }
        }
    }
}

private actor ShortcutDriver: UIDriver {
    nonisolated let targetDescription = "recording shortcut driver"
    private(set) var events: [String] = []
    private(set) var keys: [String] = []
    let failAction: Bool

    init(failAction: Bool = false) { self.failAction = failAction }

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

    func perform(_ action: UIAction) throws -> ActionResult {
        if case .key(let combination) = action {
            events.append("key \(combination)")
            keys.append(combination)
        } else {
            events.append("unexpected action \(action)")
        }
        if failAction { throw LoupeError.failed("recording driver refused shortcut") }
        return ActionResult(message: "recorded")
    }
}
