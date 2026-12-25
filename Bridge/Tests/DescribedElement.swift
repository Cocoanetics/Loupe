import CoreGraphics
import Foundation

// What the runner decides without XCUI. Tests/LoupeTests links to this file, so the package's
// tests run it as well, without a simulator.

/// Questions to a tree as `/describe` returns it.
enum DescribedTree {
    /// A node and everything below it, parents first, which is also the order of XCUI's queries.
    static func flattened(_ node: [String: Any]) -> [[String: Any]] {
        [node] + (node["children"] as? [[String: Any]] ?? []).flatMap { flattened($0) }
    }

    /// The windows, in the order of `app.windows`.
    static func windows(in root: [String: Any]) -> [[String: Any]] {
        flattened(root).filter { $0["rawRole"] as? String == "window" }
    }

    /// The window that holds the node at `path`, by its number. Alerts and sheets are not among
    /// the windows, so they count as part of the one they are in.
    static func windowIndex(containing path: String, in root: [String: Any]) -> Int? {
        windows(in: root).firstIndex { window in
            guard let id = window["id"] as? String else { return false }
            return path == id || path.hasPrefix(id + "/")
        }
    }

    /// The labels in the list row that holds the node at `path`, or nil outside of lists.
    static func rowLabels(containing path: String?, in nodes: [[String: Any]]) -> [String]? {
        let row = nodes.last { node in
            guard node["rawRole"] as? String == "cell", let id = node["id"] as? String, let path else { return false }
            return path == id || path.hasPrefix(id + "/")
        }
        return row.map { flattened($0).compactMap { $0["label"] as? String } }
    }

    static func frame(of node: [String: Any]) -> CGRect {
        guard let frame = node["frame"] as? [String: Double], let x = frame["x"], let y = frame["y"],
              let width = frame["width"], let height = frame["height"] else { return .null }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}

/// An element as `/describe` returned it, which the host sends along when it acts on one.
struct DescribedElement {
    let path: String
    let type: String?
    let identifier: String?
    let label: String?
    /// The labels in its list row. Every row may have the same buttons.
    let rowLabels: [String]?
    /// Its centre, which is where the touch goes.
    let point: CGPoint

    /// Nil without a place in the tree and a point.
    init?(_ raw: Any?) {
        guard let raw = raw as? [String: Any], let path = raw["id"] as? String,
              let x = raw["x"] as? Double, let y = raw["y"] as? Double else { return nil }
        self.path = path
        type = raw["rawRole"] as? String
        identifier = raw["identifier"] as? String
        label = raw["label"] as? String
        rowLabels = raw["rowLabels"] as? [String]
        point = CGPoint(x: x, y: y)
    }

    /// Where the element is in a fresh tree, or nil once it has moved or gone.
    ///
    /// Whatever comes or goes shifts the paths and window numbers after it, so a path alone can
    /// lead to something else by now. It has to have the same type and name, to be in the same
    /// list row, and the point must still lie on it.
    func currentPath(in root: [String: Any]) -> String? {
        let nodes = DescribedTree.flattened(root)
        let similar = nodes.filter {
            $0["rawRole"] as? String == type && $0["identifier"] as? String == identifier
        }.map { node in
            (node: node, name: Self.name(node["label"] as? String,
                                         DescribedTree.rowLabels(containing: node["id"] as? String, in: nodes)))
        }
        let name = Self.name(label, rowLabels)
        var same = similar.filter { $0.name == name }
        if same.isEmpty {
            // A clock or a counter in the label or the row has moved on.
            same = similar.filter { $0.name.map(Self.withoutDigits) == name.map(Self.withoutDigits) }
        }
        let paths = same.map(\.node).filter { DescribedTree.frame(of: $0).contains(point) }
            .compactMap { $0["id"] as? String }
        if paths.contains(path) { return path }
        // Without a name, only its place tells it from others.
        return identifier == nil && label == nil ? nil : paths.first
    }

    /// Its own label, then those in its row. An element without a row is not one in an empty row.
    private static func name(_ label: String?, _ rowLabels: [String]?) -> [String?] {
        [label] + (rowLabels.map { ["row"] + $0 } ?? [])
    }

    private static func withoutDigits(_ label: String?) -> String? {
        label?.filter { !$0.isNumber }
    }
}
