import Foundation
import LoupeCore
import Testing

@testable import LoupeSim
@testable import LoupeXCUI

/// A node as the simulator bridge reports it: the normalized role plus XCUI's
/// element type in `rawRole`.
private func simNode(
    id: String, role: String, rawRole: String, label: String? = nil, children: [UINode] = []
) -> UINode {
    UINode(
        id: id, role: role, rawRole: Bridge.elementTypeName(for: rawRole), label: label, value: nil,
        identifier: nil, frame: Frame(x: 0, y: 0, width: 10, height: 10),
        enabled: true, focused: false, actions: [], children: children)
}

@Suite("Typed queries on simulator trees")
struct XCUISimElementTypeTests {

    private func app() -> AppBox {
        AppBox(target: Target(surface: .sim, locator: "booted"), session: XCUISession())
    }

    /// A tab bar, navigation bar and alert, each holding a button — the shape of
    /// a pasted XCUITest navigating an iPhone app.
    private func tree(tabBar: String, navigationBar: String, alert: String) -> ResolvedTree {
        let tabs = simNode(
            id: "e/0", role: "group", rawRole: tabBar, label: "Tab Bar",
            children: [
                simNode(id: "e/0/0", role: "button", rawRole: "button", label: "Home"),
                simNode(id: "e/0/1", role: "button", rawRole: "button", label: "More")
            ])
        let nav = simNode(
            id: "e/1", role: "group", rawRole: navigationBar, label: "Activity",
            children: [simNode(id: "e/1/0", role: "button", rawRole: "button", label: "Back")])
        let sheet = simNode(
            id: "e/2", role: "window", rawRole: alert, label: "Delete?",
            children: [simNode(id: "e/2/0", role: "button", rawRole: "button", label: "OK")])
        return ResolvedTree(roots: [
            simNode(id: "e", role: "other", rawRole: "application", children: [tabs, nav, sheet])
        ])
    }

    private func resolve(_ container: String, _ key: String, in tree: ResolvedTree) throws -> [String] {
        let type = try #require(ElementType.named(container))
        let buttons = try #require(ElementType.named("buttons"))
        return try QueryBox(app: app()).queryingType(type).queryingType(buttons).adding(.key(key))
            .candidates(in: tree).map(\.id)
    }

    @Test("tabBars, navigationBars and alerts resolve on a current bridge's names")
    func currentBridgeNames() throws {
        let tree = tree(tabBar: "tabBar", navigationBar: "navigationBar", alert: "alert")
        #expect(try resolve("tabBars", "More", in: tree) == ["e/0/1"])
        #expect(try resolve("navigationBars", "Back", in: tree) == ["e/1/0"])
        #expect(try resolve("alerts", "OK", in: tree) == ["e/2/0"])
    }

    @Test("an older bridge's enum debug strings are read as the same names")
    func legacyBridgeStrings() throws {
        let tree = tree(
            tabBar: "XCUIElementType(rawValue: 22)",
            navigationBar: "XCUIElementType(rawValue: 21)",
            alert: "XCUIElementType(rawValue: 7)")
        #expect(try resolve("tabBars", "More", in: tree) == ["e/0/1"])
        #expect(try resolve("navigationBars", "Back", in: tree) == ["e/1/0"])
        #expect(try resolve("alerts", "OK", in: tree) == ["e/2/0"])
    }

    @Test("legacy translation covers XCUI's raw values and leaves anything else alone")
    func legacyTranslation() {
        #expect(Bridge.elementTypeNames.count == 83)
        #expect(Bridge.elementTypeName(for: "XCUIElementType(rawValue: 0)") == "any")
        #expect(Bridge.elementTypeName(for: "XCUIElementType(rawValue: 50)") == "secureTextField")
        #expect(Bridge.elementTypeName(for: "XCUIElementType(rawValue: 82)") == "statusItem")
        #expect(Bridge.elementTypeName(for: "XCUIElementType(rawValue: 83)") == "XCUIElementType(rawValue: 83)")
        #expect(Bridge.elementTypeName(for: "tabBar") == "tabBar")
        #expect(Bridge.elementTypeName(for: "AXGroup") == "AXGroup")
    }

    /// Every typed query that filters on the native role, paired with the role
    /// and element-type name the bridge reports for it (`Tree.role(for:)`).
    @Test(
        "every filtered typed query accepts the simulator's element type",
        arguments: [
            ("sheets", "window", "sheet"), ("drawers", "group", "drawer"),
            ("alerts", "window", "alert"), ("dialogs", "window", "dialog"),
            ("radioGroups", "group", "radioGroup"), ("disclosureTriangles", "button", "disclosureTriangle"),
            ("popUpButtons", "button", "popUpButton"), ("comboBoxes", "textfield", "comboBox"),
            ("menuButtons", "button", "menuButton"), ("popovers", "group", "popover"),
            ("navigationBars", "group", "navigationBar"), ("tabBars", "group", "tabBar"),
            ("tabGroups", "group", "tabGroup"), ("toolbars", "group", "toolbar"),
            ("tables", "list", "table"), ("tableColumns", "cell", "tableColumn"),
            ("outlines", "list", "outline"), ("browsers", "other", "browser"),
            ("progressIndicators", "other", "progressIndicator"),
            ("activityIndicators", "other", "activityIndicator"),
            ("segmentedControls", "group", "segmentedControl"), ("switches", "checkbox", "switch"),
            ("toggles", "checkbox", "toggle"), ("searchFields", "textfield", "searchField"),
            ("scrollViews", "list", "scrollView"), ("scrollBars", "other", "scrollBar"),
            ("secureTextFields", "textfield", "secureTextField"), ("datePickers", "textfield", "datePicker"),
            ("textViews", "textfield", "textView"), ("menuBars", "menu", "menuBar"),
            ("menuBarItems", "menuitem", "menuBarItem"), ("layoutAreas", "group", "layoutArea"),
            ("layoutItems", "other", "layoutItem"), ("handles", "other", "handle"),
            ("splitGroups", "group", "splitGroup"), ("splitters", "other", "splitter"),
            ("relevanceIndicators", "other", "relevanceIndicator"), ("rulers", "other", "ruler"),
            ("rulerMarkers", "other", "rulerMarker"), ("grids", "list", "grid"),
            ("levelIndicators", "other", "levelIndicator"), ("helpTags", "other", "helpTag"),
            ("mattes", "other", "matte"), ("dockItems", "other", "dockItem"),
            ("timelines", "other", "timeline"), ("valueIndicators", "other", "valueIndicator"),
            ("incrementArrows", "other", "incrementArrow"), ("decrementArrows", "other", "decrementArrow"),
            ("steppers", "other", "stepper"), ("colorWells", "other", "colorWell"),
            ("webViews", "other", "webView"), ("maps", "other", "map"),
            ("statusItems", "other", "statusItem"), ("ratingIndicators", "other", "ratingIndicator")
        ])
    func simulatorNames(query: String, role: String, rawRole: String) throws {
        let type = try #require(ElementType.named(query))
        #expect(type.matches(simNode(id: "e", role: role, rawRole: rawRole)))
    }

    @Test("a simulator group that is not a tab bar does not satisfy tabBars")
    func plainGroupIsNotATabBar() throws {
        let tabBars = try #require(ElementType.named("tabBars"))
        #expect(!tabBars.matches(simNode(id: "e", role: "group", rawRole: "group")))
        #expect(!tabBars.matches(simNode(id: "e", role: "group", rawRole: "XCUIElementType(rawValue: 3)")))
    }
}
