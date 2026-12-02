import ApplicationServices
import Foundation
import LoupeCore

extension MacDriver {
    func type(_ text: String, into node: String? = nil) async throws -> ActionResult {
        guard let application = runningApplication, let applicationElement else {
            throw LoupeError.targetNotFound(appLocator)
        }
        guard !text.isEmpty else { return ActionResult(message: "nothing to type") }

        // Retain the native object from the last describe. Re-walking a path or
        // resolving a label here could silently bind to a replacement field.
        let expected = try node.map { id in
            guard let element = nodeIndex[id] else {
                throw LoupeError.failed("cannot verify keyboard focus for stale element \(id) — describe it again")
            }
            return element
        }
        try makeFirstResponder()
        let focused = AXAPI.element(applicationElement, kAXFocusedUIElementAttribute)
        if let expected, let node {
            try Self.requireKeyboardFocus(on: expected, current: focused, named: "\(node) in \(resolvedDescription)")
        }
        guard let focused else {
            throw LoupeError.failed(
                "no element in \(resolvedDescription) has keyboard focus, so typed characters would "
                    + "go nowhere. Press or focus a text element first — or better, use setValue, "
                    + "which is atomic and needs no focus.")
        }
        let name = label(of: focused, fallback: "the focused element")
        try await MacKeyboard.type(text, to: application.processIdentifier, verifyFocus: {
            if let expected, let node {
                try Self.requireKeyboardFocus(
                    on: expected, current: AXAPI.element(applicationElement, kAXFocusedUIElementAttribute),
                    named: "\(node) in \(self.resolvedDescription)")
            }
        })
        return ActionResult(
            message: "typed \(text.count) character(s) into \(name); key events were delivered to "
                + "pid \(application.processIdentifier), which does not by itself prove the app "
                + "accepted them — capture to confirm")
    }

    static func requireKeyboardFocus(on expected: AXUIElement, current: AXUIElement?, named name: String) throws {
        guard let current, CFEqual(expected, current) else {
            throw LoupeError.failed(
                "keyboard focus is no longer on \(name). Typing stopped to avoid another field. "
                    + "Focus the intended field first — click it or press Tab to it — then retry typeText.")
        }
    }
}
