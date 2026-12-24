import ApplicationServices
import Foundation
import LoupeCore

extension MacDriver {
    /// Typing, and the field verbs that go with it: giving a field keyboard
    /// focus, and confirming it.
    func performTextEntry(_ action: UIAction) async throws -> ActionResult {
        switch action {
            case .type(let text):
                return try await type(text)
            case .typeInto(let node, let text, let nativeIdentity):
                return try await type(text, into: node, nativeIdentity: nativeIdentity)
            case .focus(let node):
                return try await focus(node)
            case .confirm(let node):
                return try await confirm(node)
            default:
                throw LoupeError.unsupported("\(action) is not a text-entry action")
        }
    }

    func type(
        _ text: String, into node: String? = nil, nativeIdentity: String? = nil
    ) async throws -> ActionResult {
        guard let application = runningApplication, let applicationElement else {
            throw LoupeError.targetNotFound(appLocator)
        }
        guard !text.isEmpty else { return ActionResult(message: "nothing to type") }

        // Resolve before touching focus or posting keys. A thrown target means
        // nothing was typed and nothing fell back to an AXValue write.
        let expected = try node.map { id in
            try typingTarget(
                path: id, nativeIdentity: nativeIdentity,
                named: "\(id) in \(resolvedDescription)")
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

    /// The element typing must target.
    ///
    /// A token names the accessibility object from the describe that issued it.
    /// The path cache is rebuilt by every later describe, so a focused field
    /// with the same path must not replace that object. Keyboard focus is
    /// compared with the retained object, immediately before each character.
    func typingTarget(path: String, nativeIdentity: String?, named name: String) throws -> AXUIElement {
        if let nativeIdentity {
            guard let retained = nativeElements[nativeIdentity] else {
                throw LoupeError.failed(
                    "cannot verify keyboard focus for stale element \(name) — describe it again")
            }
            return retained
        }
        // No token: the caller asked for whatever the latest describe put here.
        guard let described = nodeIndex[path] else {
            throw LoupeError.failed(
                "cannot verify keyboard focus for stale element \(name) — describe it again")
        }
        return described
    }

    /// Issue or reuse the opaque token for `element`. The same native object
    /// keeps its token across describes; a different object never inherits it.
    func retainNativeIdentity(_ element: AXUIElement) -> String {
        let key = AXKey(element)
        let token: String
        if let existing = nativeTokens[key] {
            token = existing
        } else {
            nativeIdentitySerial += 1
            token = "n\(nativeIdentitySerial)"
            nativeTokens[key] = token
        }
        nativeElements[token] = element
        nativeGeneration[token] = nativeIdentityGeneration
        return token
    }

    func beginNativeIdentityGeneration() {
        nativeIdentityGeneration += 1
    }

    /// Drop tokens older than the previous describe. The caller of the describe
    /// that just finished may still hold the generation before this one.
    func pruneNativeIdentities() {
        let oldestKept = nativeIdentityGeneration - 1
        let stale = nativeGeneration.filter { $0.value < oldestKept }.map(\.key)
        for token in stale {
            nativeGeneration[token] = nil
            if let element = nativeElements.removeValue(forKey: token) {
                nativeTokens[AXKey(element)] = nil
            }
        }
    }
}
