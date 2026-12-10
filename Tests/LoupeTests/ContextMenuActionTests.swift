import Foundation
import SwiftMCP
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeMCP

@Suite("Context menu actions")
struct ContextMenuActionTests {

    @Test("showmenu and its rightclick alias name an element")
    func showMenuSteps() throws {
        for raw in ["showmenu:Row 1", "rightclick:Row 1"] {
            guard case .showMenu(let node) = try UIAction.parse(step: raw) else {
                Issue.record("\(raw) is not showMenu"); continue
            }
            #expect(node == "Row 1")
        }
        #expect(try UIAction.parse(step: "rightclick:w0/c3").step == "showmenu:w0/c3")
    }

    @Test("cursorrightclick takes a point in any space and round-trips")
    func cursorRightClickSteps() throws {
        let cases: [(String, CoordinateSpace)] = [
            ("cursorrightclick:120.0,340.0", .windowPoints),
            ("cursorrightclick:px:240.0,680.0", .windowPixels),
            ("cursorrightclick:n:0.5,0.5", .normalized),
            ("cursorrightclick:screen:1500.0,900.0", .screenPoints)
        ]
        for (raw, expected) in cases {
            let action = try UIAction.parse(step: raw)
            guard case .cursorRightClick(_, _, let space) = action else {
                Issue.record("\(raw) is not cursorRightClick"); continue
            }
            #expect(space == expected, Comment(rawValue: raw))
            #expect(action.step == raw)
        }
        #expect(throws: (any Error).self) { try UIAction.parse(step: "cursorrightclick:n:2,0.5") }
    }

    @Test("both travel the live-session wire under kinds an older server refuses")
    func wireRoundTrip() throws {
        let actions: [UIAction] = [
            .showMenu(node: "w0/c3"),
            .cursorRightClick(x: 0.5, y: 0.25, space: .normalized)
        ]
        for action in actions {
            let wire = LiveSession.ActionWire(action)
            #expect(!["press", "click", "cursorclick"].contains(wire.kind))
            let data = try JSONEncoder().encode(wire)
            let decoded = try JSONDecoder().decode(LiveSession.ActionWire.self, from: data)
            #expect(decoded.action?.step == action.step)
        }
        var unknown = LiveSession.ActionWire(.showMenu(node: "w0"))
        unknown.kind = "contextMenuFromTheFuture"
        #expect(unknown.action == nil)
    }

    @Test("loupe_act maps showMenu and cursorRightClick to their actions")
    func actionRequest() throws {
        let actions = try ActionRequest(
            showMenu: "Row 1", cursorRightClick: "n:0.5,0.5").actions()
        #expect(actions.map(\.step) == ["showmenu:Row 1", "cursorrightclick:n:0.5,0.5"])
    }

    @Test("a host receives the same arguments loupe_act reads back")
    func hostArguments() throws {
        let menu = try #require(LoupeHost.actArguments(.showMenu(node: "Row 1")))
        let click = try #require(
            LoupeHost.actArguments(.cursorRightClick(x: 0.5, y: 0.5, space: .normalized)))
        #expect(Array(menu.keys) == ["showMenu"])
        #expect(Array(click.keys) == ["cursorRightClick"])

        let back = try ActionRequest(
            showMenu: Self.string(menu["showMenu"]),
            cursorRightClick: Self.string(click["cursorRightClick"])
        ).actions()
        #expect(back.map(\.step) == ["showmenu:Row 1", "cursorrightclick:n:0.5,0.5"])
    }

    private static func string(_ value: JSONValue?) -> String? {
        guard case .string(let text) = value else { return nil }
        return text
    }
}
