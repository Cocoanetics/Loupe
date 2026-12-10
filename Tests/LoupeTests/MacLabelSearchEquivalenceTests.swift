import ApplicationServices
import LoupeCore
import Testing

@testable import LoupeMac

/// The label search's early stop, checked against reading everything.
@Suite struct MacLabelSearchEquivalenceTests {
    /// Stopping early must give the answer a full read would. A brute-force
    /// reference reads every element and applies the rule; the search must agree
    /// on hundreds of random trees built so that collisions are common.
    @Test func agreesWithAFullReadOnRandomTrees() throws {
        let words: [String?] = ["OK", "Okay", "Cancel", "Save", nil, nil, nil]
        let needles = ["OK", "Save", "ok", "Cancel", "a"]
        for seed in 1...400 {
            var rng = SeededGenerator(seed: UInt64(seed))
            let tree = FakeAXTree()
            var roots: [LabelSearch<FakeAXTree>.Root] = []
            for (id, role) in [("w0", "AXWindow"), ("mb", "AXMenuBar")] {
                let root = tree.add(role: role)
                grow(tree, under: root, depth: 1, words: words, rng: &rng)
                roots.append(.init(id: id, node: root, allowance: id == "mb" ? 2500 : nil))
            }
            for needle in needles {
                let actual = try LabelSearch(tree: tree, roots: roots).run(needle)
                let expected = reference(tree, roots: roots, needle: needle)
                #expect(actual.summary == expected, "seed \(seed), needle \(needle)")
            }
        }
    }

    private func grow(
        _ tree: FakeAXTree, under parent: Int, depth: Int, words: [String?], rng: inout SeededGenerator
    ) {
        guard depth <= 6 else { return }
        for _ in 0..<Int.random(in: 0...(depth < 3 ? 4 : 2), using: &rng) {
            let identifier = Int.random(in: 0..<8, using: &rng) == 0 ? "save" : nil
            let node = tree.add(
                under: parent, role: Bool.random(using: &rng) ? "AXButton" : "AXGroup",
                title: words.randomElement(using: &rng) ?? nil, identifier: identifier)
            grow(tree, under: node, depth: depth + 1, words: words, rng: &rng)
        }
    }

    /// The rule, read straight: every element, level by level, no early stop.
    private func reference(_ tree: FakeAXTree, roots: [LabelSearch<FakeAXTree>.Root], needle: String) -> String {
        let all = roots.enumerated().flatMap { rank, root in
            tree.describe([root]).flatMap { $0.flattened() }.map { (rank: rank, node: $0) }
        }
        let depth = { (node: UINode) in node.id.split(separator: "/").count - 1 }
        for level in 0...(all.map { depth($0.node) }.max() ?? 0) {
            let here = all.filter { depth($0.node) == level }
            let byIdentifier = here.filter { $0.node.identifier == needle }
            let exact = byIdentifier.isEmpty ? here.filter { $0.node.label == needle } : byIdentifier
            guard let best = exact.first else { continue }
            let winners = exact.filter { $0.rank == best.rank }
            return winners.count == 1
                ? "found \(best.node.id)" : "ambiguous \(winners.map(\.node.id))"
        }
        // Describe order: depth-first, root by root.
        return "none \(all.filter { $0.node.matches(needle) }.map(\.node.id))"
    }
}

/// SplitMix64, so a failing seed can be replayed.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
