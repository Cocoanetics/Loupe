import ApplicationServices
import Foundation
import LoupeCore

extension MacDriver {
    // MARK: - Focus

    /// Longest to wait for keyboard focus to arrive. SwiftUI moves its first
    /// responder a run-loop turn after the write, so one read is not enough.
    private static let focusSettleTimeout: TimeInterval = 1

    /// Give exactly this element keyboard focus by setting `AXFocused`, the
    /// attribute Tab and VoiceOver move.
    ///
    /// The route into a field that offers no `AXPress`: a SwiftUI `SecureField`
    /// advertises only `AXShowMenu` and `AXConfirm`. Measured on a background
    /// SwiftUI form, the write makes the field the app's focused element
    /// without activating the app or touching the pointer, and keys posted
    /// afterwards reach its binding. Nothing is climbed, unlike `press`: focus
    /// landing on an ancestor would send the typing somewhere else.
    func focus(_ needle: String) async throws -> ActionResult {
        let (id, element) = try await resolveElement(needle)
        let name = label(of: element, fallback: id)
        guard AXAPI.bool(element, kAXEnabledAttribute) != false else {
            throw LoupeError.failed("\(name) is disabled, so it cannot take keyboard focus.")
        }
        let alreadyFocused = try await Self.moveFocus(
            to: name, makeWindowMain: makeFirstResponder, hasFocus: { hasKeyboardFocus(element) },
            write: { try setFocused(element, named: name) })
        // AppKit selects a field's text when it takes focus, as it does for
        // Tab, so the next keystroke replaces it. Worth saying, since typing
        // into a field that already had focus inserts at its caret instead.
        let selected = AXAPI.selectedTextRange(element).map { $0.length > 0 } ?? false
        return ActionResult(
            message: (alreadyFocused
                ? "\(name) already has keyboard focus" : "focused \(name) with AXFocused; it has keyboard focus")
                + (selected ? ", with its existing text selected, so typing replaces it" : "")
                + ". Focus commits nothing — type into it, then check what depends on it.",
            payload: id)
    }

    /// Whether keyboard focus is on `element`: it is the app's focused element,
    /// or it says it is focused, which is what `describe` reports.
    func hasKeyboardFocus(_ element: AXUIElement) -> Bool {
        if let applicationElement,
            let focused = AXAPI.element(applicationElement, kAXFocusedUIElementAttribute),
            CFEqual(focused, element) {
            return true
        }
        return AXAPI.bool(element, kAXFocusedAttribute) == true
    }

    private func setFocused(_ element: AXUIElement, named name: String) throws {
        guard AXAPI.isSettable(element, kAXFocusedAttribute) else {
            let actions = AXAPI.actions(element)
            let offered = actions.isEmpty ? "no actions" : actions.joined(separator: ", ")
            throw LoupeError.unsupported(
                "\(name) cannot take keyboard focus through accessibility: its AXFocused is not "
                    + "settable. It offers: \(offered). Focus a parent or child element, or use "
                    + "cursorClick — a real click, which activates the app and moves the pointer.")
        }
        let status = AXAPI.set(element, kAXFocusedAttribute, kCFBooleanTrue)
        guard status == .success else {
            throw LoupeError.failed("setting AXFocused on \(name) failed: \(AXAPI.describe(status))")
        }
    }

    /// Bring keyboard focus to a field and wait for it to arrive; returns whether
    /// it was there already. Apart from the accessibility calls, so tests reach it.
    ///
    /// The window comes first, because keys go to whatever the app's main window
    /// is editing. While another window is main — the one a Settings form was
    /// opened from — `AXFocused` is accepted on the form's field and changes only
    /// what the form's own window would edit (measured).
    static func moveFocus(
        to name: String, makeWindowMain: () throws -> Void, hasFocus: () -> Bool, write: () throws -> Void
    ) async throws -> Bool {
        try makeWindowMain()
        // Written only when focus is elsewhere. A field that already has it
        // keeps its insertion point; writing again would select its text.
        if hasFocus() { return true }
        try write()
        // Read back: an accepted write that moved nothing is the silent no-op
        // this driver exists to catch.
        let deadline = Date().addingTimeInterval(focusSettleTimeout)
        while !hasFocus() {
            guard Date() < deadline else {
                // A panel does not become main, so the focus stays where it was
                // (measured). Raising it would move the focus, but reorders the
                // user's windows: that is the caller's to ask for.
                throw LoupeError.failed(
                    "\(name) accepted AXFocused, but keyboard focus did not move to it. If it is in a "
                        + "panel, another window of the app still has the focus: raise the panel first "
                        + "(`loupe window raise`, which does not activate the app). Otherwise focus a "
                        + "parent or child element, or press Tab to it from a field that has focus.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    // MARK: - Confirm

    /// `AXConfirm` on exactly this element: the accessibility form of Return.
    ///
    /// Measured on a background SwiftUI form, it runs the field's `onSubmit`
    /// without activating the app. It commits nothing: a value `setValue` wrote
    /// into an unfocused SwiftUI field stayed out of the model through confirm,
    /// focus and blur alike, so the result must not read as a commit.
    func confirm(_ needle: String) async throws -> ActionResult {
        let (id, element) = try await resolveElement(needle)
        let name = label(of: element, fallback: id)
        // TRAP, as for AXPress: an action performed on a disabled element
        // returns kAXErrorSuccess and does nothing.
        guard AXAPI.bool(element, kAXEnabledAttribute) != false else {
            throw LoupeError.failed("\(name) is disabled — AXConfirm would report success and do nothing.")
        }
        let actions = AXAPI.actions(element)
        guard actions.contains(kAXConfirmAction) else {
            throw LoupeError.unsupported(
                "\(name) does not advertise AXConfirm. It offers: "
                    + "\(actions.isEmpty ? "no actions at all" : actions.joined(separator: ", ")). "
                    + "To send Return to a field, focus it and use key:return.")
        }
        let error = AXAPI.perform(element, kAXConfirmAction)
        guard error == .success else {
            throw LoupeError.failed("AXConfirm on \(name) failed: \(AXAPI.describe(error))")
        }
        return ActionResult(
            message: "confirmed \(name) with AXConfirm, its Return. That submits what the field holds; "
                + "it does not make the app accept a value setValue wrote — check what the app does next.",
            payload: id)
    }
}
