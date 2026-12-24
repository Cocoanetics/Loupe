import Foundation
import LoupeKit

// Putting text into an element: typing through keyboard focus, or assigning
// the value outright.
extension ElementBox {

    /// XCUI types into the element, which implies focusing it first.
    func typeText(_ text: String) async throws -> ActionResult {
        let node = try await resolve()
        if try LiveSession.underlyingTarget(of: app.target).surface == .mac {
            try await verifyKeyboardFocus(on: node)
            // An AXValue write to an unfocused SwiftUI field changes what it
            // shows and never reaches its binding. A typing failure must stay a
            // failure, even when setting the displayed value would work.
            // The token is from the first resolution. The check above re-describes,
            // which rebuilds the path cache, so delivery must not look the field
            // up by path alone.
            return try await run(
                .typeInto(node: node.id, text: text, nativeIdentity: node.nativeIdentity))
        }
        if !node.focused {
            // Focus by pressing. Plenty of text fields do not advertise AXPress,
            // so a failure here is expected rather than exceptional.
            _ = try? await run(.press(node: node.id))
        }
        do {
            return try await run(.type(text))
        } catch {
            // Nothing had focus and the field would not take a press. Setting
            // the value directly is the only route left, and it is the right one
            // often enough to be worth trying before giving up — except on
            // secure fields, where macOS refuses it outright.
            let existing = node.value ?? ""
            guard !(node.rawRole ?? "").localizedCaseInsensitiveContains("Secure") else {
                throw LoupeError.failed(
                    "could not type into \(description): it took neither focus nor a value. "
                        + "Secure fields must be focused first — click the field, or press Tab to it.")
            }
            return try await run(.setValue(node: node.id, value: existing + text))
        }
    }

    private func verifyKeyboardFocus(on node: UINode) async throws {
        do {
            if !node.focused {
                try await takeKeyboardFocus(node)
            }
            // A successful focus or press may land elsewhere or do nothing.
            // Re-read even an already-focused field. This describe rebuilds the
            // path cache, and another focused field can share the path,
            // identifier, and role. Delivery keeps the first resolution's
            // native object and compares that with keyboard focus.
            let current = try await resolve()
            guard current.id == node.id, current.identifier == node.identifier,
                current.role == node.role, current.rawRole == node.rawRole,
                current.focused else {
                throw LoupeError.failed("the resolved field changed or does not have keyboard focus")
            }
        } catch {
            throw LoupeError.failed(
                "could not verify keyboard focus on \(description) (\(node.id)) in \(app.target). "
                    + "No text was sent. Give it focus first — press Tab to it from a field that has "
                    + "focus, or cursorClick() it, a real click that activates the app — then retry "
                    + "typeText. \(error.localizedDescription)")
        }
    }

    /// AXFocused first: it moves keyboard focus to exactly this element, as Tab
    /// does, with the app left in the background — the one route into a field
    /// that offers no AXPress, such as a SwiftUI SecureField. Pressing is the
    /// fallback, for an element that cannot be focused that way; a press can
    /// act through an ancestor, which the check after this one catches.
    private func takeKeyboardFocus(_ node: UINode) async throws {
        do {
            _ = try await run(.focus(node: node.id))
        } catch let focusFailure {
            do {
                _ = try await run(.press(node: node.id))
            } catch {
                throw LoupeError.failed(
                    "\(focusFailure.localizedDescription) Pressing it instead: \(error.localizedDescription)")
            }
        }
    }

    /// Replace the value outright.
    ///
    /// Not XCUI — there the idiom is select-all then type. Direct assignment is
    /// faster on an accessibility tree, so it is exposed rather than emulated.
    /// It sets what the field shows: SwiftUI keeps it out of the model unless
    /// the field has keyboard focus, and a secure field shows only masks.
    func setText(_ text: String) async throws -> ActionResult {
        let node = try await resolve()
        return try await run(.setValue(node: node.id, value: text))
    }
}
