import Foundation
import SwiftMCP
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeMCP
@testable import LoupeMac

@Suite("Double tap, long press and double click actions")
struct TouchGestureActionTests {

    @Test("doubletap and its doubleclick alias name an element")
    func doubleTapSteps() throws {
        for raw in ["doubletap:Row", "doubleclick:Row", "DoubleTap:Row"] {
            guard case .doubleTap(let node) = try UIAction.parse(step: raw) else {
                Issue.record("\(raw) is not doubleTap"); continue
            }
            #expect(node == "Row")
        }
        #expect(try UIAction.parse(step: "doubletap:Row").step == "doubletap:Row")
    }

    @Test("longpress takes an optional trailing @seconds")
    func longPressSteps() throws {
        guard case .longPress(let node, let duration) = try UIAction.parse(step: "longpress:Row@2") else {
            Issue.record("longpress:Row@2 is not longPress"); return
        }
        #expect(node == "Row")
        #expect(duration == 2)

        guard case .longPress(let plain, let fallback) = try UIAction.parse(step: "longpress:me@example.com")
        else {
            Issue.record("longpress without seconds is not longPress"); return
        }
        #expect(plain == "me@example.com")
        #expect(fallback == 1)

        let step = try UIAction.parse(step: "longpress:Row@2").step
        #expect(step == "longpress:Row@2.0")
        #expect(try UIAction.parse(step: step).step == step)
        #expect(throws: LoupeError.self) { try UIAction.parse(step: "longpress:Row@0") }
        // The runner holds the touch before it answers, so a hold must end well
        // inside the host's 120 s request deadline.
        #expect(throws: LoupeError.self) { try UIAction.parse(step: "longpress:Row@150") }
        #expect(throws: Never.self) { try UIAction.parse(step: "longpress:Row@60") }
    }

    @Test("cursordoubleclick reads every coordinate space")
    func cursorDoubleClickSteps() throws {
        let action = try UIAction.parse(step: "cursordoubleclick:screen:120,240")
        guard case .cursorDoubleClick(let x, let y, let space) = action else {
            Issue.record("cursordoubleclick is not cursorDoubleClick"); return
        }
        #expect(x == 120 && y == 240 && space == .screenPoints)
        #expect(try UIAction.parse(step: action.step).step == action.step)
    }

    @Test("the unknown-step message lists the new kinds")
    func unknownStepNamesThem() {
        do {
            _ = try UIAction.parse(step: "wiggle:Row")
            Issue.record("wiggle parsed")
        } catch {
            let message = error.localizedDescription
            for kind in ["doubletap", "longpress", "cursordoubleclick"] {
                #expect(message.contains(kind))
            }
        }
    }

    @Test("the Mac driver refuses doubletap and names the real double click")
    func macRefusalNamesCursorDoubleClick() {
        let message = MacDriver.doubleTapRefusal("Row")
        #expect(message.contains("cursorDoubleClick()"))
        #expect(message.contains("cursordoubleclick:x,y"))
    }

    @Test("all three travel the live-session wire under kinds an older server refuses")
    func wireRoundTrip() throws {
        let actions: [UIAction] = [
            .doubleTap(node: "w0/c3"),
            .longPress(node: "w0/c3", duration: 2),
            .cursorDoubleClick(x: 0.5, y: 0.25, space: .normalized)
        ]
        for action in actions {
            let wire = LiveSession.ActionWire(action)
            #expect(!["press", "click", "cursorclick", ""].contains(wire.kind))
            let data = try JSONEncoder().encode(wire)
            let decoded = try JSONDecoder().decode(LiveSession.ActionWire.self, from: data)
            #expect(decoded.action?.step == action.step)
        }
    }

    @Test("a host receives them as steps loupe_act reads back")
    func hostArguments() throws {
        let actions: [UIAction] = [
            .doubleTap(node: "Row"),
            .longPress(node: "Row", duration: 2),
            .cursorDoubleClick(x: 10, y: 20, space: .screenPoints)
        ]
        for action in actions {
            let arguments = try #require(LoupeHost.actArguments(action))
            guard case .array(let steps) = arguments["steps"] else {
                Issue.record("\(action.step) is not carried as a step"); continue
            }
            let strings = steps.compactMap { value -> String? in
                guard case .string(let text) = value else { return nil }
                return text
            }
            let back = try ActionRequest(steps: strings).actions()
            #expect(back.map(\.step) == [action.step])
        }
    }
}
