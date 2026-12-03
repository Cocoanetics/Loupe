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

    @Test func samePathReplacementPostsNoCharacters() async throws {
        let driver = MacDriver(appLocator: "fixture")
        let original = AXUIElementCreateApplication(999_999)
        let replacement = AXUIElementCreateApplication(999_998)
        driver.beginNativeIdentityGeneration()
        let token = driver.retainNativeIdentity(original)
        driver.nodeIndex["w0/f1"] = original
        driver.pruneNativeIdentities()

        // The verification describe rebuilds the path cache. The replacement
        // occupies w0/f1 and is the focused element. Delivery has to keep
        // comparing against the original object.
        driver.beginNativeIdentityGeneration()
        let replacementToken = driver.retainNativeIdentity(replacement)
        driver.nodeIndex["w0/f1"] = replacement
        driver.pruneNativeIdentities()

        let expected = try driver.typingTarget(path: "w0/f1", nativeIdentity: token, named: "w0/f1")
        #expect(token != replacementToken)
        #expect(CFEqual(expected, original))
        #expect(!CFEqual(expected, replacement))
        var posted = ""
        await #expect(throws: LoupeError.self) {
            try await MacKeyboard.type("synthetic-canary", to: 999_999, verifyFocus: {
                try MacDriver.requireKeyboardFocus(on: expected, current: replacement, named: "w0/f1")
            }, postCharacter: { character, _, _ in posted.append(character) })
        }
        #expect(posted.isEmpty)
    }

    @Test func repeatedDescribeReusesNativeIdentity() throws {
        let driver = MacDriver(appLocator: "fixture")
        let element = AXUIElementCreateApplication(999_999)
        driver.beginNativeIdentityGeneration()
        let first = driver.retainNativeIdentity(element)
        driver.pruneNativeIdentities()
        driver.beginNativeIdentityGeneration()
        let second = driver.retainNativeIdentity(AXUIElementCreateApplication(999_999))
        driver.nodeIndex["w0/f1"] = AXUIElementCreateApplication(999_999)
        driver.pruneNativeIdentities()
        #expect(first == second)
        let resolved = try driver.typingTarget(path: "w0/f1", nativeIdentity: first, named: "w0/f1")
        #expect(CFEqual(resolved, element))

        // The next describe does not see the object, and the token must still
        // resolve — that is the verification describe. The one after drops it.
        driver.beginNativeIdentityGeneration()
        _ = driver.retainNativeIdentity(AXUIElementCreateApplication(999_998))
        driver.pruneNativeIdentities()
        #expect(driver.nativeElements[first] != nil)
        driver.beginNativeIdentityGeneration()
        _ = driver.retainNativeIdentity(AXUIElementCreateApplication(999_998))
        driver.pruneNativeIdentities()
        #expect(driver.nativeElements[first] == nil)
        // A dropped token must not fall through to whatever the path cache holds.
        driver.nodeIndex["w0/f1"] = AXUIElementCreateApplication(999_998)
        #expect(throws: LoupeError.self) {
            _ = try driver.typingTarget(path: "w0/f1", nativeIdentity: first, named: "w0/f1")
        }
    }

    @Test func pathOnlyTypingUsesTheLatestDescribe() throws {
        let driver = MacDriver(appLocator: "fixture")
        let element = AXUIElementCreateApplication(999_999)
        driver.nodeIndex["w0/f1"] = element
        let resolved = try driver.typingTarget(path: "w0/f1", nativeIdentity: nil, named: "w0/f1")
        #expect(CFEqual(resolved, element))
        #expect(throws: LoupeError.self) {
            _ = try driver.typingTarget(path: "missing", nativeIdentity: nil, named: "missing")
        }
    }
}
