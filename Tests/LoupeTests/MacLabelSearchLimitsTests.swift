import ApplicationServices
import LoupeCore
import Testing

@testable import LoupeMac

/// The label search's budget, menu-bar allowance, depth cap and cycle guard:
/// where it must stop, and that stopping is reported rather than read as a
/// definite answer.
@Suite struct MacLabelSearchLimitsTests {
    @Test func aBudgetCutLevelReportsTruncationRatherThanAMatch() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        tree.add(under: window, role: "AXButton", title: "OK")
        for _ in 0..<10 { tree.add(under: window, role: "AXButton", title: "Other") }
        tree.add(under: window, role: "AXButton", title: "OK")
        var search = LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)])
        // Room for the window and five children: the first OK is seen, the
        // duplicate is not. Acting on the first would be a false unique match.
        search.budget = 6
        guard case .unproven(let matches, let visited) = try search.run("OK") else {
            Issue.record("a cut level must not resolve")
            return
        }
        #expect(matches.map(\.id) == ["w0/b0"])
        #expect(visited == 6)
    }

    @Test func aMissPastTheBudgetSaysItStopped() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        for _ in 0..<6_000 { tree.add(under: window, role: "AXButton", title: "Thumb") }
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("OK")
        guard case .noExactMatch(_, let truncated, let visited, _) = outcome else {
            Issue.record("expected no match, got \(outcome)")
            return
        }
        #expect(truncated)
        #expect(visited == MacDriver.nodeBudget)
        #expect(tree.visitedNodes.count == MacDriver.nodeBudget)
    }

    /// A level that nearly spends the budget must not queue the whole level
    /// below it: 4,000 rows of 50 cells is 200,000 elements, of which 999 fit.
    @Test func expansionStopsAtWhatTheBudgetCanRead() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        for _ in 0..<4_000 {
            let row = tree.add(under: window, role: "AXRow", title: "Row")
            for _ in 0..<50 { tree.add(under: row, role: "AXCell") }
        }
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("OK")
        guard case .noExactMatch(_, let truncated, let visited, _) = outcome else {
            Issue.record("expected no match, got \(outcome)")
            return
        }
        #expect(truncated)
        #expect(visited == MacDriver.nodeBudget)
        // The window, then 20 rows' worth of cells fill the 999 + 1 that matter.
        #expect(tree.childrenReads.values.reduce(0, +) == 21)
    }

    /// Clipping the frontier must not make a level look complete: cycle
    /// duplicates are skipped for free, so what fitted may not be all there was.
    @Test func aClippedFrontierIsNeverComplete() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        let first = tree.add(under: window, role: "AXGroup")
        tree.add(under: window, role: "AXGroup")
        tree.add(under: first, role: "AXGroup", key: window)
        tree.add(under: first, role: "AXGroup", key: first)
        tree.add(under: first, role: "AXButton", title: "OK")
        var search = LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)])
        // Room for the window, both groups and one more: the queue below holds
        // the two duplicates, so "OK" is left out.
        search.budget = 4
        guard case .noExactMatch(_, let truncated, _, _) = try search.run("OK") else {
            Issue.record("expected no match")
            return
        }
        #expect(truncated)
    }

    @Test func theMenuBarKeepsToItsAllowance() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        tree.add(under: window, role: "AXButton", title: "Go")
        let menuBar = tree.add(role: "AXMenuBar")
        for _ in 0..<3_000 { tree.add(under: menuBar, role: "AXMenuBarItem", title: "Item") }
        let outcome = try LabelSearch(
            tree: tree, roots: [.init(id: "w0", node: window), .init(id: "mb", node: menuBar, allowance: 2500)]
        ).run("nothing")
        guard case .noExactMatch(_, let truncated, let visited, _) = outcome else {
            Issue.record("expected no match, got \(outcome)")
            return
        }
        #expect(truncated)
        #expect(visited == 2 + 2500)
    }

    @Test func maxDepthIsRespectedAndReported() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        var parent = window
        for _ in 0..<5 { parent = tree.add(under: parent, role: "AXGroup") }
        tree.add(under: parent, role: "AXButton", title: "Deep")
        var search = LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)])
        search.maxDepth = 3
        guard case .noExactMatch(_, let truncated, _, _) = try search.run("Deep") else {
            Issue.record("a match past maxDepth must not be found")
            return
        }
        #expect(truncated)
        #expect(tree.attributeReads.keys.allSatisfy { tree.elements[$0].depth <= 3 })
        search.maxDepth = 6
        #expect(try search.run("Deep").foundID == "w0/g0/g0/g0/g0/g0/b0")
    }

    @Test func aCycleEnds() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        let group = tree.add(under: window, role: "AXGroup")
        // A child that is its own grandparent, under another handle.
        let loop = tree.add(under: group, role: "AXGroup", key: window)
        tree.elements[loop].children = [group]
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("nothing")
        guard case .noExactMatch(_, let truncated, let visited, _) = outcome else {
            Issue.record("expected no match, got \(outcome)")
            return
        }
        #expect(!truncated)
        #expect(visited == 2)
    }
}
