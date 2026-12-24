import ApplicationServices
import Foundation
import LoupeCore

extension MacDriver {
    // MARK: - Set value

    /// Longest to wait for a field to reflect a write. Short, because this is
    /// only ever a UI framework committing state, not real work.
    private static let valueSettleTimeout: TimeInterval = 1.5

    /// The field's value once it has stopped being the old one.
    ///
    /// Returns as soon as it sees the value that was asked for, so the common
    /// case costs one extra read; otherwise as soon as it sees *any* change, so a
    /// reformatting field is not mistaken for a rejecting one; and gives up at
    /// the timeout, which is what a genuinely rejected write looks like.
    private func settledValue(
        of element: AXUIElement, changedFrom before: String, wanted: String
    ) async throws -> String {
        let deadline = Date().addingTimeInterval(Self.valueSettleTimeout)
        var latest = AXAPI.scalarDescription(element, kAXValueAttribute) ?? ""
        while latest != wanted, latest == before, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            latest = AXAPI.scalarDescription(element, kAXValueAttribute) ?? ""
        }
        return latest
    }

    func setValue(_ needle: String, to value: String) async throws -> ActionResult {
        let (id, element) = try await resolveElement(needle)
        let name = label(of: element, fallback: id)

        guard AXAPI.isSettable(element, kAXValueAttribute) else {
            throw LoupeError.unsupported(
                "\(name) does not allow its AXValue to be set. Try press for a control, or focus:"
                    + "<element> and type for a field that only accepts keystrokes.")
        }
        // What it read before, so the check can look for a *change* rather than
        // for an exact match.
        let before = AXAPI.scalarDescription(element, kAXValueAttribute) ?? ""
        // Measured: SwiftUI binds a text field's AXValue write only while the field is being
        // edited. One edited in a window that is not the app's main one does not read as
        // focused, so this states the rule rather than what became of the write.
        let caveat = AXAPI.string(element, kAXRoleAttribute) == kAXTextFieldRole && !hasKeyboardFocus(element)
            ? " It did not have keyboard focus, and SwiftUI keeps a write to a field that is not being "
                + "edited out of its model: focus:<element> first, or type into it."
            : ""

        let error = AXAPI.set(element, kAXValueAttribute, value as CFTypeRef)
        guard error == .success else {
            throw LoupeError.failed("setting AXValue on \(name) failed: \(AXAPI.describe(error))")
        }

        // Read back: SetValue is the one action that can be verified for free, and
        // a silently rejected write is exactly the lie this package exists to
        // catch. Two things make the naive form of that check lie in the other
        // direction, and both were caught driving a real Electron app.
        //
        // It has to be polled. A React or SwiftUI field commits its state a beat
        // after the write, so an immediate read still returns the old text —
        // reporting failure for a write that had plainly landed.
        //
        // And it has to test for movement, not equality. Plenty of fields
        // legitimately store something other than what was written: trimmed
        // whitespace, a reformatted number, a masked secret, an abbreviated path.
        // What indicates a rejected write is the value not moving at all.
        //
        // A secure field shows one mask character per UTF-16 unit, with or
        // without focus and whether or not the app took the value (measured),
        // so the masks are what there is to wait for.
        let secure = AXAPI.string(element, kAXSubroleAttribute) == kAXSecureTextFieldSubrole
        let wanted = secure ? String(repeating: Self.secureMask, count: value.utf16.count) : value
        let readBack = try await settledValue(of: element, changedFrom: before, wanted: wanted)
        let report = try Self.valueReport(value, on: name, before: before, readBack: readBack, secure: secure)
        return ActionResult(message: report + caveat, payload: id)
    }

    /// What macOS reads back for each UTF-16 unit of a secure field. It is a
    /// private-use character that prints as nothing, so a masked value looks
    /// empty in a terminal.
    nonisolated static let secureMask = "\u{F79A}"

    /// What a read-back lets `setValue` say, or the error when it shows that the
    /// write did not land. Apart from the accessibility calls, so tests reach it.
    nonisolated static func valueReport(
        _ value: String, on name: String, before: String, readBack: String, secure: Bool
    ) throws -> String {
        if secure {
            // Compared with what was written, not with `before`: a value of the
            // same length leaves the masks as they were.
            guard readBack.utf16.count == value.utf16.count else {
                throw LoupeError.failed(
                    "AXValue on \(name) was accepted, but the secure text field does not show as many "
                        + "mask characters as were written, so the app did not take it as written. Type "
                        + "into it instead: focus:<element> gives it keyboard focus from the background.")
            }
            return "set value of \(name); a secure text field shows only mask characters, as many now as "
                + "were written. That is the length, not the text, and not proof the app committed it — "
                + "confirm from what the app does next."
        }
        guard readBack != before || value == before else {
            throw LoupeError.failed(
                "AXValue on \(name) was accepted but the element still reads "
                    + "'\(truncate(before))' — the app rejected the value. Capture the window "
                    + "to see what it shows.")
        }
        // Deliberately not "verified": a read-back proves the field *displays* the
        // value, which is a weaker claim than it sounds. An app can update the
        // control, run its formatter over what was written, and still never
        // commit it to its model — Billings Pro does exactly that, and reported
        // every signal a cheap check could look at as success while discarding
        // the write. Saying "verified" there cost a wrong payment. What the
        // caller has to do instead is confirm from whatever the app produces
        // next, and only the caller knows what that is.
        return readBack == value
            ? "set value of \(name); the field now reads '\(truncate(value))'. "
                + "That is the field, not proof the app committed it — confirm from what the "
                + "app does next if it matters."
            : "set value of \(name); the field now reads '\(truncate(readBack))' — the "
                + "app reformatted what was written. Reformatting means its formatter ran, "
                + "not that the value was committed."
    }
}
