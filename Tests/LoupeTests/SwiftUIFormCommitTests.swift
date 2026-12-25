import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeXCUI

/// Committing edits to a background SwiftUI form (#77).
///
/// Every assertion that matters is on the Save button the form's model
/// enables, never on what a field displays: an AXValue write to an unfocused
/// SwiftUI field changes the display and leaves the binding, and so the
/// button, where it was. A display read-back proves nothing here.
@Suite struct SwiftUIFormCommitTests {
    private let target = Target(surface: .mac, locator: "fixture", windowTitle: "Settings")

    private func run(_ driver: SwiftUIFormDriver, _ body: String) async -> ScriptRunner.Outcome {
        var runner = ScriptRunner(defaultTarget: target)
        runner.driverFactory = { _, _ in driver }
        return await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication()
            let save = app.buttons["fixture.save"]
            \(body)
            """, fileName: "settings-form.swift")
    }

    private func perform(_ steps: [String], on driver: SwiftUIFormDriver) async throws {
        for step in steps {
            _ = try await Loupe.perform(try UIAction.parse(step: step), on: driver)
        }
    }

    @Test func typeTextFocusesFieldsWithoutPressAndEnablesSave() async {
        let driver = SwiftUIFormDriver()
        let outcome = await run(driver, """
            XCTAssertFalse(save.isEnabled)
            app.textFields["fixture.account"].typeText("demo-account")
            app.secureTextFields["fixture.secret"].typeText("dummy-secret")
            XCTAssertTrue(save.isEnabled, "the model enables Save once both bindings hold text")
            save.tap()
            """)
        guard case .passed = outcome.result else {
            Issue.record("expected the form to commit, got \(outcome.result)")
            return
        }
        #expect(await driver.saved)
        let events = await driver.events
        #expect(events.contains("focus w0/f1"))
        #expect(!events.contains { $0.hasPrefix("press w0/f") || $0.hasPrefix("setValue") })
    }

    @Test func aDisplayedValueIsNotACommit() async {
        let driver = SwiftUIFormDriver()
        let outcome = await run(driver, """
            app.textFields["fixture.account"].setText("demo-account")
            app.secureTextFields["fixture.secret"].setText("dummy-secret")
            XCTAssertFalse(save.isEnabled, "the writes changed the display, not the bindings")
            app.textFields["fixture.account"].typeText("demo-account")
            app.secureTextFields["fixture.secret"].typeText("dummy-secret")
            XCTAssertTrue(save.isEnabled)
            """)
        guard case .passed = outcome.result else {
            Issue.record("expected typing to commit, got \(outcome.result)")
            return
        }
        // Focus selected the written text, so typing replaced it.
        #expect(await driver.field("fixture.account")?.bound == "demo-account")
        #expect(await driver.field("fixture.secret")?.bound == "dummy-secret")
    }

    @Test func aFieldThatCannotTakeFocusStaysATruthfulFailure() async {
        let driver = SwiftUIFormDriver(focusable: false)
        let outcome = await run(driver, #"app.secureTextFields["fixture.secret"].typeText("dummy-secret")"#)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected a focus failure, got \(outcome.result)")
            return
        }
        #expect(message.contains("keyboard focus"))
        #expect(message.contains("AXFocused"))
        // Neither the typing nor an AXValue write stood in for the commit.
        #expect(await driver.events == ["describe", "focus w0/f1", "press w0/f1"])
        #expect(await driver.field("fixture.secret")?.bound.isEmpty == true)
        #expect(await !driver.saveEnabled)
    }

    @Test func confirmSubmitsWithoutCommittingAWrittenValue() async throws {
        let driver = SwiftUIFormDriver()
        try await perform(["set:fixture.account=demo-account", "confirm:fixture.account"], on: driver)
        #expect(await driver.submits == 1)
        #expect(await !driver.saveEnabled)
        await #expect(throws: LoupeError.self) {
            try await perform(["press:fixture.save"], on: driver)
        }

        try await perform([
            "focus:fixture.account", "type:demo-account", "focus:fixture.secret",
            "type:dummy-secret", "confirm:fixture.secret", "press:fixture.save"
        ], on: driver)
        #expect(await driver.submits == 2)
        #expect(await driver.saved)
    }
}

/// A background SwiftUI form as measured on macOS 27.2: each field displays
/// one value and binds another, the Save button is enabled by the bindings,
/// and the fields advertise AXShowMenu and AXConfirm but no AXPress.
private actor SwiftUIFormDriver: UIDriver {
    struct Field {
        let id: String
        let identifier: String
        let secure: Bool
        /// What the control holds.
        var shown = ""
        /// What it displays: a secure field shows a mask per UTF-16 unit.
        var displayed: String { secure ? String(repeating: "\u{F79A}", count: shown.utf16.count) : shown }
        /// The `@State` the field is bound to.
        var bound = ""
        /// Focus selected the text, so the next keystroke replaces it.
        var selected = false
    }

    nonisolated let targetDescription = "mac:fixture#Settings"
    private(set) var fields = [
        Field(id: "w0/f0", identifier: "fixture.account", secure: false),
        Field(id: "w0/f1", identifier: "fixture.secret", secure: true)
    ]
    private(set) var focused: String?
    private(set) var events: [String] = []
    private(set) var submits = 0
    private(set) var saved = false
    /// Whether AXFocused can be set on the fields.
    private let focusable: Bool
    private let saveID = "w0/b2"

    init(focusable: Bool = true) {
        self.focusable = focusable
    }

    var saveEnabled: Bool { fields.allSatisfy { !$0.bound.isEmpty } }

    func field(_ needle: String) -> Field? {
        index(needle).map { fields[$0] }
    }

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) -> [UINode] {
        events.append("describe")
        let inputs = fields.map { field in
            UINode(
                id: field.id, role: "textfield",
                rawRole: field.secure ? "AXTextField/AXSecureTextField" : "AXTextField",
                value: field.shown.isEmpty ? nil : field.displayed,
                identifier: field.identifier, focused: focused == field.id,
                actions: ["AXShowMenu", "AXConfirm"], nativeIdentity: "native-\(field.id)")
        }
        let save = UINode(
            id: saveID, role: "button", label: "Save", identifier: "fixture.save",
            enabled: saveEnabled, actions: ["AXPress"], nativeIdentity: "native-\(saveID)")
        return [UINode(id: "w0", role: "window", label: "Settings", children: inputs + [save])]
    }

    func perform(_ action: UIAction) throws -> ActionResult {
        switch action {
            case .setValue(let needle, let value):
                try setValue(needle, value)
            case .focus(let needle):
                try focus(needle)
            case .typeInto(let needle, let text, let nativeIdentity):
                events.append("type \(needle)")
                guard focused == needle, nativeIdentity == nil || nativeIdentity == "native-\(needle)" else {
                    throw LoupeError.failed("keyboard focus is no longer on \(needle). Typing stopped.")
                }
                type(text)
            case .type(let text):
                events.append("type")
                guard focused != nil else { throw LoupeError.failed("no element has keyboard focus") }
                type(text)
            case .confirm(let needle):
                events.append("confirm \(index(needle).map { fields[$0].id } ?? needle)")
                // Measured: onSubmit runs, and the binding stays as it was.
                submits += 1
            case .press(let needle):
                try press(needle)
            default:
                throw LoupeError.unsupported("unexpected action \(action.step)")
        }
        return ActionResult(message: "fixture action succeeded")
    }

    private func index(_ needle: String) -> Int? {
        fields.firstIndex { $0.id == needle || $0.identifier == needle }
    }

    /// Measured: the display always moves, masked in a secure field; the
    /// binding only for the field that has focus.
    private func setValue(_ needle: String, _ value: String) throws {
        guard let index = index(needle) else { throw LoupeError.nodeNotFound(needle) }
        events.append("setValue \(fields[index].id)")
        fields[index].shown = value
        if focused == fields[index].id { fields[index].bound = value }
    }

    /// Measured: focus moves without activating the app and selects the text.
    private func focus(_ needle: String) throws {
        guard let index = index(needle) else { throw LoupeError.nodeNotFound(needle) }
        events.append("focus \(fields[index].id)")
        guard focusable else {
            throw LoupeError.unsupported("the field cannot take keyboard focus: its AXFocused is not settable")
        }
        focused = fields[index].id
        fields[index].selected = !fields[index].shown.isEmpty
    }

    /// Keys reach the field editor, and SwiftUI binds what it then holds.
    private func type(_ text: String) {
        guard let index = fields.firstIndex(where: { $0.id == focused }) else { return }
        fields[index].shown = fields[index].selected ? text : fields[index].shown + text
        fields[index].selected = false
        fields[index].bound = fields[index].shown
    }

    private func press(_ needle: String) throws {
        if needle == saveID || needle == "fixture.save" {
            events.append("press \(saveID)")
            guard saveEnabled else {
                throw LoupeError.failed("button 'Save' is disabled — AXPress would report success and do nothing")
            }
            saved = true
            return
        }
        events.append("press \(index(needle).map { fields[$0].id } ?? needle)")
        throw LoupeError.unsupported("the field does not advertise AXPress. It offers: AXShowMenu, AXConfirm")
    }
}
