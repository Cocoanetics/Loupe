import ApplicationServices
import LoupeCore
import Testing

@testable import LoupeMac

/// The label search behind Mac `press "<name>"`, run against a fake tree.
///
/// The fake counts every attribute and children read, which stands in for the
/// accessibility round trips a real window would cost — so "does not walk the
/// whole window" is asserted, not timed.
@Suite struct MacLabelSearchTests {
    // MARK: - Cost

    @Test func shallowTargetBesideAHugeGridReadsNothingBelowIt() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow", title: "Photos")
        // The grid comes first, as it would in tree order, and is deep and wide:
        // more cells than the whole describe budget.
        let scroll = tree.add(under: window, role: "AXScrollArea")
        let grid = tree.add(under: scroll, role: "AXGroup")
        let rows = tree.add(under: grid, role: "AXGroup")
        for index in 0..<20_000 {
            let cell = tree.add(under: rows, role: "AXCell")
            tree.add(under: cell, role: "AXStaticText", value: index == 7 ? "OK" : "IMG_\(index)")
        }
        let sheet = tree.add(under: window, role: "AXSheet")
        tree.add(under: sheet, role: "AXButton", title: "Cancel")
        tree.add(under: sheet, role: "AXButton", title: "OK")

        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("OK")

        guard case .found(let id, let node) = outcome else {
            Issue.record("expected a match, got \(outcome)")
            return
        }
        #expect(id == "w0/w1/b1")
        #expect(tree.elements[node].title == "OK")
        // Levels 0–2 hold six elements; nothing below them was touched.
        #expect(tree.visitedNodes.count == 6)
        #expect(tree.attributeReads.keys.allSatisfy { tree.elements[$0].depth <= 2 })
        #expect(tree.childrenReads.keys.allSatisfy { tree.elements[$0].depth <= 1 })
        #expect(tree.attributeReads.values.allSatisfy { $0 <= 7 })
    }

    @Test func readsOnlyWhatMatchingNeeds() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow", title: "Main", identifier: "main")
        tree.add(under: window, role: "AXButton", title: "Go", identifier: "go")
        _ = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("nothing")
        // role, title, value, AXIdentifier: no description, role description or
        // DOM id once a title and an identifier answer.
        #expect(tree.attributeReads.values.allSatisfy { $0 == 4 })
    }

    // MARK: - Ambiguity

    @Test func twoMatchesAtOneDepthAreAnError() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        let sidebar = tree.add(under: window, role: "AXOutline")
        tree.add(under: sidebar, role: "AXRow", title: "Inbox")
        tree.add(under: sidebar, role: "AXRow", title: "Inbox")
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("Inbox")
        guard case .ambiguous(let matches) = outcome else {
            Issue.record("expected ambiguity, got \(outcome)")
            return
        }
        #expect(matches.map(\.id) == ["w0/l0/c0", "w0/l0/c1"])
        let message = LoupeError.ambiguous("Inbox", matches: matches, reason: "2 elements match").localizedDescription
        #expect(message.contains("w0/l0/c0") && message.contains("w0/l0/c1"))
    }

    @Test func theShallowerMatchWins() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        let group = tree.add(under: window, role: "AXGroup")
        tree.add(under: group, role: "AXButton", title: "OK")
        tree.add(under: window, role: "AXButton", title: "OK")
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("OK")
        #expect(outcome.foundID == "w0/b1")
    }

    @Test func theWindowBeatsTheMenuBarAtOneDepth() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        let toolbar = tree.add(under: window, role: "AXToolbar")
        tree.add(under: toolbar, role: "AXButton", title: "Save")
        let menuBar = tree.add(role: "AXMenuBar")
        let file = tree.add(under: menuBar, role: "AXMenuBarItem", title: "File")
        tree.add(under: file, role: "AXMenuItem", title: "Save")
        let roots: [LabelSearch<FakeAXTree>.Root] = [
            .init(id: "w0", node: window), .init(id: "mb", node: menuBar, allowance: 2500)
        ]
        #expect(try LabelSearch(tree: tree, roots: roots).run("Save").foundID == "w0/g0/b0")
        // And a menu item that only the menu bar has is still found.
        #expect(try LabelSearch(tree: tree, roots: roots).run("File").foundID == "mb/i0")
    }

    @Test func anIdentifierBeatsALabelAtOneDepth() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        tree.add(under: window, role: "AXButton", title: "save")
        tree.add(under: window, role: "AXButton", title: "Store", identifier: "save")
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("save")
        #expect(outcome.foundID == "w0/b1")
    }

    @Test func twoIdentifiersAtOneDepthAreAnError() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        tree.add(under: window, role: "AXButton", identifier: "go")
        tree.add(under: window, role: "AXButton", domIdentifier: "go")
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("go")
        guard case .ambiguous(let matches) = outcome else {
            Issue.record("expected ambiguity, got \(outcome)")
            return
        }
        #expect(matches.count == 2)
    }

    // MARK: - Near misses

    @Test func aNearMissNeverStopsTheSearch() throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow")
        tree.add(under: window, role: "AXButton", title: "Delete Account")
        let group = tree.add(under: window, role: "AXGroup")
        let inner = tree.add(under: group, role: "AXGroup")
        tree.add(under: inner, role: "AXButton", title: "Delete")
        let outcome = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("Delete")
        #expect(outcome.foundID == "w0/g1/g0/b0")
    }

    /// Same tree, same needle: the label search's "nothing matches" message is
    /// the one ``UIDriver/resolve(_:options:)`` printed before it, word for word —
    /// including describe order, a match on the id alone, and the cut-off at six.
    @Test func noExactMatchWordsItLikeResolve() async throws {
        let tree = FakeAXTree()
        let window = tree.add(role: "AXWindow", title: "Chain")
        let deep = tree.add(under: window, role: "AXGroup")
        tree.add(under: deep, role: "AXButton", title: "Delete Account", identifier: "del")
        for index in 0..<6 { tree.add(under: window, role: "AXStaticText", value: "deleted \(index)") }
        let menuBar = tree.add(role: "AXMenuBar")
        tree.add(under: menuBar, role: "AXMenuBarItem", title: "Model")
        let roots: [LabelSearch<FakeAXTree>.Root] = [
            .init(id: "w0", node: window), .init(id: "mb", node: menuBar, allowance: 2500)
        ]

        // "de" is more than six candidates across both roots; "w0/t" matches on
        // the id alone. An exact id is not probed: on a Mac that is a path, and
        // `element(atPath:)` answers it before any search runs.
        for needle in ["de", "Account", "w0/t", "zzz"] {
            let outcome = try LabelSearch(tree: tree, roots: roots).run(needle)
            guard case .noExactMatch(let candidates, let truncated, _, _) = outcome else {
                Issue.record("expected no exact match for \(needle), got \(outcome)")
                continue
            }
            #expect(!truncated)
            let ours = LoupeError.nearMisses(needle, candidates: candidates).localizedDescription
            let theirs = await resolveMessage(needle, roots: tree.describe(roots))
            #expect(ours == theirs)
        }
    }

    // MARK: - Limits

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

    // MARK: - Ids

    @Test func childIDsAreTheOnesDescribePrints() {
        #expect(MacDriver.childID(parent: "w0", axRole: "AXGroup", index: 2) == "w0/g2")
        #expect(MacDriver.childID(parent: "w0/g2", axRole: "AXButton", index: 5) == "w0/g2/b5")
        #expect(MacDriver.childID(parent: "mb", axRole: "AXMenuBarItem", index: 0) == "mb/i0")
        #expect(MacDriver.childID(parent: "mb/i0", axRole: "AXMenu", index: 0) == "mb/i0/u0")
        #expect(MacDriver.childID(parent: "w0", axRole: "AXSomethingNew", index: 1) == "w0/x1")
    }

    // MARK: - Cancellation

    @Test func cancellationStopsWithinOneElement() async {
        let result = await Task { () -> (cancelled: Bool, visitedAfterCancel: Int) in
            let tree = FakeAXTree()
            let window = tree.add(role: "AXWindow")
            for _ in 0..<1_000 { tree.add(under: window, role: "AXButton", title: "Thumb") }
            var cancelledAt: Int?
            tree.onRead = {
                if cancelledAt == nil, tree.visitedNodes.count == 40 {
                    cancelledAt = tree.visitedNodes.count
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            do {
                _ = try LabelSearch(tree: tree, roots: [.init(id: "w0", node: window)]).run("OK")
                return (false, tree.visitedNodes.count - (cancelledAt ?? 0))
            } catch {
                return (error is CancellationError, tree.visitedNodes.count - (cancelledAt ?? 0))
            }
        }.value
        #expect(result.cancelled)
        #expect(result.visitedAfterCancel == 0)
    }

    private func resolveMessage(_ needle: String, roots: [UINode]) async -> String {
        do {
            _ = try await TreeDriver(roots: roots).resolve(needle)
            return "resolved"
        } catch {
            return error.localizedDescription
        }
    }
}

// MARK: - Fixtures

private struct TreeDriver: UIDriver {
    let targetDescription = "label search fixture"
    let roots: [UINode]
    func capture(_ options: CaptureOptions) async throws -> Capture { throw LoupeError.failed("unused") }
    func describe(_ options: DescribeOptions) async throws -> [UINode] { roots }
    func perform(_ action: UIAction) async throws -> ActionResult { ActionResult(message: "unused") }
}
