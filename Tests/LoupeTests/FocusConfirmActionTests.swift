import Foundation
import SwiftMCP
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeMCP

@Suite("Focus and confirm actions")
struct FocusConfirmActionTests {

    @Test("focus and confirm name an element and round-trip")
    func steps() throws {
        guard case .focus(let focused) = try UIAction.parse(step: "focus:Password") else {
            Issue.record("focus:Password is not focus"); return
        }
        #expect(focused == "Password")
        guard case .confirm(let confirmed) = try UIAction.parse(step: "Confirm:w0/f3") else {
            Issue.record("Confirm:w0/f3 is not confirm"); return
        }
        #expect(confirmed == "w0/f3")
        for raw in ["focus:fixture.secret", "confirm:fixture.secret"] {
            #expect(try UIAction.parse(step: raw).step == raw)
        }
    }

    @Test("the unknown-step message lists them")
    func unknownStepNamesThem() {
        do {
            _ = try UIAction.parse(step: "wiggle:Row")
            Issue.record("wiggle parsed")
        } catch {
            #expect(error.localizedDescription.contains("focus"))
            #expect(error.localizedDescription.contains("confirm"))
        }
    }

    @Test("both travel the live-session wire under kinds an older server refuses")
    func wireRoundTrip() throws {
        for action in [UIAction.focus(node: "w0/f3"), .confirm(node: "w0/f3")] {
            let wire = LiveSession.ActionWire(action)
            #expect(!["press", "setValue", "typeInto", ""].contains(wire.kind))
            let data = try JSONEncoder().encode(wire)
            let decoded = try JSONDecoder().decode(LiveSession.ActionWire.self, from: data)
            #expect(decoded.action?.step == action.step)
        }
    }

    @Test("a host receives them as steps loupe_act reads back")
    func hostArguments() throws {
        for action in [UIAction.focus(node: "Password"), .confirm(node: "Password")] {
            let arguments = try #require(LoupeHost.actArguments(action))
            guard case .array(let steps) = arguments["steps"] else {
                Issue.record("\(action.step) is not carried as a step"); continue
            }
            let strings = steps.compactMap { value -> String? in
                guard case .string(let text) = value else { return nil }
                return text
            }
            #expect(try ActionRequest(steps: strings).actions().map(\.step) == [action.step])
        }
    }
}
