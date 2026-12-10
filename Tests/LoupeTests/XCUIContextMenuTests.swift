import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeXCUI

@Suite struct XCUIContextMenuTests {
    private let target = Target(surface: .mac, locator: "fixture", windowTitle: "Documents")

    private func run(_ driver: ContextMenuDriver, _ body: String, on suppliedTarget: Target? = nil)
        async -> ScriptRunner.Outcome {
        var runner = ScriptRunner(defaultTarget: suppliedTarget ?? target)
        runner.driverFactory = { _, _ in driver }
        return await runner.run(source: """
            import XCUIAutomation
            let app = XCUIApplication()
            \(body)
            """, fileName: "context-menu.swift")
    }

    @Test func rightClickOpensTheMenuWithShowMenu() async {
        let driver = ContextMenuDriver()
        let outcome = await run(driver, #"app.cells["menu-row"].rightClick()"#)
        guard case .passed = outcome.result else {
            Issue.record("expected rightClick() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "showmenu:w0/c0"])
    }

    @Test func rightClickWithoutShowMenuNamesTheCursorFallback() async {
        let driver = ContextMenuDriver()
        let outcome = await run(driver, #"app.cells["plain-row"].rightClick()"#)
        guard case .failed(let message) = outcome.result else {
            Issue.record("expected rightClick() to fail, got \(outcome.result)")
            return
        }
        #expect(message.contains("AXShowMenu"))
        #expect(message.contains("cursorRightClick()"))
        #expect(await driver.events == ["describe"])
    }

    @Test func cursorRightClickClicksTheFrameCentre() async {
        let driver = ContextMenuDriver()
        let outcome = await run(driver, #"app.cells["plain-row"].cursorRightClick()"#)
        guard case .passed = outcome.result else {
            Issue.record("expected cursorRightClick() to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "cursorrightclick:screen:60.0,130.0"])
    }

    @Test func simulatorRefusesBothWithAHint() async {
        for call in ["rightClick()", "cursorRightClick()"] {
            let driver = ContextMenuDriver()
            let outcome = await run(
                driver, #"app.cells["menu-row"].\#(call)"#,
                on: Target(surface: .sim, locator: "booted"))
            guard case .failed(let message) = outcome.result else {
                Issue.record("expected \(call) to fail on a simulator, got \(outcome.result)")
                continue
            }
            #expect(message.contains("long press"))
            #expect(await driver.events == ["describe"])
        }
    }

    @Test func menuItemsPreferTheOpenContextMenu() async {
        let driver = ContextMenuDriver()
        let outcome = await run(driver, #"app.menuItems["Copy"].tap()"#)
        guard case .passed = outcome.result else {
            Issue.record("expected the tap to pass, got \(outcome.result)")
            return
        }
        #expect(await driver.events == ["describe", "press:cm/i0"])
    }
}

/// A window with two rows, the menu bar's Edit menu listed first, and an open
/// context menu after it — the order a resolver that only trusts the tree gets
/// wrong.
private actor ContextMenuDriver: UIDriver {
    nonisolated let targetDescription = "mac:fixture#Documents"
    private(set) var events: [String] = []

    func capture(_ options: CaptureOptions) throws -> Capture {
        throw LoupeError.unsupported("unexpected capture")
    }

    func describe(_ options: DescribeOptions) throws -> [UINode] {
        events.append("describe")
        let editMenu = UINode(
            id: "mb", role: "menu", rawRole: "AXMenuBar",
            children: [
                UINode(id: "mb/i0", role: "menuitem", rawRole: "AXMenuItem", label: "Copy",
                       actions: ["AXPress"])
            ])
        let window = UINode(
            id: "w0", role: "window", rawRole: "AXWindow", label: "Documents",
            children: [
                UINode(id: "w0/c0", role: "cell", rawRole: "AXCell", identifier: "menu-row",
                       frame: Frame(x: 10, y: 20, width: 100, height: 40),
                       actions: ["AXShowMenu"]),
                UINode(id: "w0/c1", role: "cell", rawRole: "AXCell", identifier: "plain-row",
                       frame: Frame(x: 10, y: 110, width: 100, height: 40))
            ])
        let contextMenu = UINode(
            id: "cm", role: "menu", rawRole: "AXMenu",
            children: [
                UINode(id: "cm/i0", role: "menuitem", rawRole: "AXMenuItem", label: "Copy",
                       actions: ["AXPress"])
            ])
        return [editMenu, window, contextMenu]
    }

    func perform(_ action: UIAction) throws -> ActionResult {
        events.append(action.step)
        return ActionResult(message: "fixture action succeeded")
    }
}
