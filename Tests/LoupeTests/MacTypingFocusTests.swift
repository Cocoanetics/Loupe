import ApplicationServices
import LoupeCore
import Testing

@testable import LoupeMac

/// Native identity checks and the actual per-character delivery loop, with an
/// injected poster so no test sends keyboard events to a running application.
@Suite @MainActor struct MacTypingFocusTests {
    @Test(arguments: [false, true])
    func changedOrUnreadableFocusRefusesDelivery(_ unreadable: Bool) async {
        let expected = AXUIElementCreateApplication(999_999)
        let current = unreadable ? nil : AXUIElementCreateApplication(999_998)
        var posted = ""
        await #expect(throws: LoupeError.self) {
            try await MacKeyboard.type("synthetic-canary", to: 999_999, verifyFocus: {
                try MacDriver.requireKeyboardFocus(on: expected, current: current, named: "second-field-id")
            }, postCharacter: { character, _, _ in posted.append(character) })
        }
        #expect(posted.isEmpty)
    }

    @Test func nativeIdentityAllowsDelivery() async throws {
        let expected = AXUIElementCreateApplication(999_999)
        // Different wrapper objects for the same native element compare equal.
        let current = AXUIElementCreateApplication(999_999)
        var posted = ""
        try await MacKeyboard.type("synthetic-canary", to: 999_999, verifyFocus: {
            try MacDriver.requireKeyboardFocus(on: expected, current: current, named: "second-field-id")
        }, postCharacter: { character, _, _ in posted.append(character) })
        #expect(posted == "synthetic-canary")
    }

    @Test func focusChangeDuringTypingStopsRemainingCharacters() async {
        let expected = AXUIElementCreateApplication(999_999)
        var current = expected
        var intendedValue = ""
        var otherValue = "metadata"
        await #expect(throws: LoupeError.self) {
            try await MacKeyboard.type("synthetic-canary", to: 999_999, verifyFocus: {
                try MacDriver.requireKeyboardFocus(on: expected, current: current, named: "second-field-id")
            }, postCharacter: { character, _, _ in
                if CFEqual(current, expected) {
                    intendedValue.append(character)
                } else {
                    otherValue.append(character)
                }
                current = AXUIElementCreateApplication(999_998)
            })
        }
        #expect(intendedValue == "s")
        #expect(otherValue == "metadata")
    }
}
