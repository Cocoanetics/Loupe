import ApplicationServices
import Foundation
import LoupeCore

/// The part of the accessibility API a label search reads.
///
/// A seam, so the search can run against a fake tree in tests: the counts of
/// these calls stand in for accessibility round trips, which is the cost that
/// matters and the one no unit test can otherwise see.
protocol AccessibilityTree {
    associatedtype Node
    /// Cycle guard: two handles to one element must produce equal keys.
    associatedtype Key: Hashable
    func key(_ node: Node) -> Key
    func string(_ node: Node, _ attribute: String) -> String?
    func scalarDescription(_ node: Node, _ attribute: String) -> String?
    func children(_ node: Node) -> [Node]
}

/// The live tree, one IPC round trip per call.
struct LiveAXTree: AccessibilityTree {
    func key(_ node: AXUIElement) -> AXKey { AXKey(node) }
    func string(_ node: AXUIElement, _ attribute: String) -> String? { AXAPI.string(node, attribute) }
    func scalarDescription(_ node: AXUIElement, _ attribute: String) -> String? {
        AXAPI.scalarDescription(node, attribute)
    }
    func children(_ node: AXUIElement) -> [AXUIElement] { AXAPI.children(node) }
}

/// Find the element a name refers to, reading as little of the tree as it can.
///
/// The rule: **the nearest exact match wins, and two equally near ones are an
/// error.** Depth is raw levels below a root (`w0/g2/b5` is level 2). Within a
/// level an identifier match beats a label match; if the winning kind matches
/// more than once in one root, that is ambiguous. At the same level the roots
/// rank in the order given — context menu, window, menu bar — so `press "Save"`
/// still means the toolbar button over File › Save. A substring match never
/// resolves anything; it is only collected for the "nothing matches" error.
///
/// Breadth-first, one level at a time across every root, deciding only once a
/// level has been read *completely*. Nothing deeper can change a decision made
/// at a complete level, so stopping there gives the same answer a full walk
/// would. That is what makes an early stop safe — and why a level the budget
/// cut short decides nothing: an unread sibling could be the duplicate, so the
/// search reports the truncation instead of acting.
///
/// Reads per element are the few that matching needs — role, title, value,
/// identifier, and description, role description and DOM id only as fallbacks —
/// against about fourteen for a describe. Children are asked for only when the
/// search moves a level down.
struct LabelSearch<Tree: AccessibilityTree> {
    struct Root {
        let id: String
        let node: Tree.Node
        /// Most elements this root may use, on top of the shared budget.
        var allowance: Int?
    }

    enum Outcome {
        case found(id: String, node: Tree.Node)
        /// The winning kind of match occurs more than once, at one level of one root.
        case ambiguous([UINode])
        /// Exact matches at a level the budget did not finish, so there is no
        /// telling whether one of them is the only one.
        case unproven([UINode], visited: Int)
        /// No exact match. Candidates are substring matches in describe order.
        /// `truncated` says the search did not see the whole tree, and
        /// `sawContent` whether it saw anything a caller could name at all.
        case noExactMatch(candidates: [UINode], truncated: Bool, visited: Int, sawContent: Bool)
    }

    let tree: Tree
    let roots: [Root]
    var budget = MacDriver.nodeBudget
    var maxDepth = MacDriver.resolutionDepth
    /// Checked before every element, so a search its caller has stopped waiting
    /// for stops driving the app within one element.
    var isCancelled: () -> Bool = { Task.isCancelled }

    /// One element read at the current level. Also what a near miss keeps, so
    /// the error can list them in describe order: by root, then by raw path.
    private struct Seen {
        let node: Tree.Node
        let rank: Int
        let path: [Int]
        let summary: UINode
    }

    /// An element waiting to be read: its parent's id and its raw index.
    private struct Pending {
        let node: Tree.Node
        let parent: String?
        let path: [Int]
    }

    /// What the search has spent and collected so far, across levels.
    private struct Progress {
        var visited = Set<Tree.Key>()
        var remaining: Int
        var used: [Int]
        var candidates: [Seen] = []
        var sawContent = false
        /// The frontier being read leaves out elements the budget had no room
        /// for, so that level cannot be complete whatever its reads say.
        var clipped = false
    }

    func run(_ needle: String) throws -> Outcome {
        var progress = Progress(remaining: budget, used: roots.map { _ in 0 })
        var frontier: [[Pending]] = roots.map { [Pending(node: $0.node, parent: nil, path: [])] }

        for level in 0... {
            let (seen, readAll) = try read(frontier, needle: needle, progress: &progress)
            let complete = readAll && !progress.clipped
            progress.clipped = false
            if let decided = decide(seen, complete: complete, needle: needle, progress: progress) {
                return decided
            }
            // Nothing below can be read once the budget has run out or the depth
            // cap is reached. A level that still has children is a truncation.
            let (next, hidden) = try complete ? expand(seen, level: level, progress: &progress) : ([], true)
            if hidden || next.allSatisfy(\.isEmpty) {
                let ordered = progress.candidates.sorted { lhs, rhs in
                    lhs.rank != rhs.rank ? lhs.rank < rhs.rank : lhs.path.lexicographicallyPrecedes(rhs.path)
                }
                return .noExactMatch(
                    candidates: ordered.map(\.summary), truncated: hidden, visited: budget - progress.remaining,
                    sawContent: progress.sawContent)
            }
            frontier = next
        }
        preconditionFailure("unreachable: the loop above only ends by returning")
    }

    /// Read one level in every root, and whether all of it fitted the budget.
    private func read(
        _ frontier: [[Pending]], needle: String, progress: inout Progress
    ) throws -> (seen: [Seen], complete: Bool) {
        var seen: [Seen] = []
        var complete = true
        for (rank, root) in roots.enumerated() {
            for pending in frontier[rank] {
                if isCancelled() { throw CancellationError() }
                guard progress.remaining > 0, progress.used[rank] < (root.allowance ?? .max) else {
                    complete = false
                    break
                }
                guard progress.visited.insert(tree.key(pending.node)).inserted else { continue }
                progress.remaining -= 1
                progress.used[rank] += 1
                let summary = read(pending, rootID: root.id)
                // The same test as describe's `hasContent`, less actions, which
                // are not read here.
                if summary.role != "window", summary.label != nil || summary.identifier != nil {
                    progress.sawContent = true
                }
                let item = Seen(node: pending.node, rank: rank, path: pending.path, summary: summary)
                if summary.matches(needle) { progress.candidates.append(item) }
                seen.append(item)
            }
        }
        return (seen, complete)
    }

    /// The rule, applied to one level. Nil means "look deeper".
    private func decide(_ seen: [Seen], complete: Bool, needle: String, progress: Progress) -> Outcome? {
        let byIdentifier = seen.filter { $0.summary.identifier == needle }
        let exact = byIdentifier.isEmpty ? seen.filter { $0.summary.label == needle } : byIdentifier
        guard let best = exact.first else { return nil }
        // An unread element at this level could be the duplicate, or a better
        // kind of match; uniqueness cannot be proved, so nothing is acted on.
        guard complete else { return .unproven(exact.map(\.summary), visited: budget - progress.remaining) }
        let winners = exact.filter { $0.rank == best.rank }
        guard winners.count == 1 else { return .ambiguous(winners.map(\.summary)) }
        return .found(id: best.summary.id, node: best.node)
    }

    /// The next level, and whether the depth cap hid any of it.
    ///
    /// Bounded by what each root can still read: one more element than that is
    /// all it takes to show the next level would be cut short, and asking for
    /// the rest would only cost round trips — a window of 4,000 rows with 100
    /// cells each would otherwise queue 400,000 elements to read under a thousand.
    /// Anything left out marks the next level clipped: a cycle duplicate can be
    /// skipped without spending budget, so a full frontier alone does not prove
    /// the level will be cut short.
    private func expand(
        _ seen: [Seen], level: Int, progress: inout Progress
    ) throws -> (next: [[Pending]], hidden: Bool) {
        let limits = roots.indices.map { rank in
            min(progress.remaining, (roots[rank].allowance ?? .max) - progress.used[rank]) + 1
        }
        var next: [[Pending]] = roots.map { _ in [] }
        var hidden = false
        for item in seen {
            guard next[item.rank].count < limits[item.rank] else {
                progress.clipped = true
                continue
            }
            if isCancelled() { throw CancellationError() }
            guard level < maxDepth else {
                // One child anywhere is enough to say the cap hid something.
                if !hidden { hidden = !tree.children(item.node).isEmpty }
                continue
            }
            let children = tree.children(item.node)
            let room = limits[item.rank] - next[item.rank].count
            if children.count > room { progress.clipped = true }
            next[item.rank] += children.prefix(room).enumerated().map { index, child in
                Pending(node: child, parent: item.summary.id, path: item.path + [index])
            }
        }
        return (next, hidden)
    }

    /// What matching needs to know about one element, and no more.
    private func read(_ pending: Pending, rootID: String) -> UINode {
        let node = pending.node
        let axRole = tree.string(node, kAXRoleAttribute) ?? kAXUnknownRole
        let id = pending.parent.map { MacDriver.childID(parent: $0, axRole: axRole, index: pending.path.last ?? 0) }
            ?? rootID
        let title = tree.string(node, kAXTitleAttribute)
        let description = title == nil ? tree.string(node, kAXDescriptionAttribute) : nil
        let value = tree.scalarDescription(node, kAXValueAttribute).map(MacDriver.truncate)
        let roleDescription =
            title == nil && description == nil && value == nil
            ? tree.string(node, kAXRoleDescriptionAttribute) : nil
        let identifier = tree.string(node, kAXIdentifierAttribute) ?? tree.string(node, "AXDOMIdentifier")
        return UINode(
            id: id, role: RoleMap.normalize(axRole),
            label: MacDriver.label(
                title: title, description: description, value: value, roleDescription: roleDescription,
                axRole: axRole),
            value: value, identifier: identifier)
    }
}

extension MacDriver {
    /// Resolve a name by a breadth-first ``LabelSearch`` of the context menu,
    /// window and menu bar, without the full describe that
    /// ``UIDriver/resolve(_:options:)`` pays for.
    ///
    /// Returns nil only when the search saw nothing addressable and a Chromium
    /// tree has not been woken yet: the caller then falls back to the describe
    /// path, which owns the wake-and-poll.
    func findElement(named needle: String) async throws -> (id: String, element: AXUIElement)? {
        try await Deadline.run(seconds: 30, "finding '\(needle)' in this window") { [self] in
            try await findElementNow(named: needle)
        }.value
    }

    /// Wrapped where it is produced: an `AXUIElement` is not `Sendable`, and
    /// this is the one value that crosses back out of the deadline's task.
    private func findElementNow(named needle: String) throws -> Unchecked<(id: String, element: AXUIElement)?> {
        try prepareToReadTree()
        var roots: [LabelSearch<LiveAXTree>.Root] = []
        if let menu = openContextMenu() { roots.append(.init(id: contextMenuRootID, node: menu)) }
        if let window = windowElement { roots.append(.init(id: windowRootID, node: window)) }
        if let application = applicationElement,
            let menuBar = AXAPI.element(application, kAXMenuBarAttribute) {
            // The same share a describe gives it: half, so a wide menu bar never
            // starves the window.
            roots.append(.init(id: menuRootID, node: menuBar, allowance: Self.nodeBudget / 2))
        }

        switch try LabelSearch(tree: LiveAXTree(), roots: roots).run(needle) {
            case .found(let id, let element):
                // Only the winner is cached. The rest of the cache, and the
                // native-identity tokens, keep meaning "the last describe".
                nodeIndex[id] = element
                return Unchecked((id, element))
            case .ambiguous(let matches):
                throw LoupeError.ambiguous(
                    needle, matches: matches,
                    reason: "\(matches.count) elements match it exactly at the same depth")
            case .unproven(let matches, let visited):
                throw LoupeError.ambiguous(
                    needle, matches: matches,
                    reason: "it matches here, but the search stopped after \(visited) elements before "
                        + "reading everything at that depth, so this may not be the only match")
            case .noExactMatch(let candidates, let truncated, let visited, let sawContent):
                if !sawContent, !hasWokenChromium { return Unchecked(nil) }
                throw LoupeError.nearMisses(
                    needle, candidates: candidates,
                    note: truncated
                        ? "The search read \(visited) elements and stopped before the whole tree, so it may "
                            + "be further down; `loupe describe --at` a branch to look there." : nil)
        }
    }
}
