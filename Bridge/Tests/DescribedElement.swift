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
        point = CGPoint(x: x, y: y)
    }

    /// Where the element is in a fresh tree, or nil once it has moved or gone.
    ///
    /// Whatever comes or goes shifts the paths and window numbers after it, so a path alone can
    /// lead to something else by now. It has to have the same type and name, and the point must
    /// still lie on it.
    func currentPath(in root: [String: Any]) -> String? {
        let similar = DescribedTree.flattened(root).filter {
            $0["rawRole"] as? String == type && $0["identifier"] as? String == identifier
        }
        var same = similar.filter { $0["label"] as? String == label }
        if same.isEmpty {
            // A clock or a counter in the label has moved on.
            same = similar.filter { Self.withoutDigits($0["label"] as? String) == Self.withoutDigits(label) }
        }
        let paths = same.filter { DescribedTree.frame(of: $0).contains(point) }.compactMap { $0["id"] as? String }
        if paths.contains(path) { return path }
        // Without a name, only its place tells it from others.
        return identifier == nil && label == nil ? nil : paths.first
    }

    private static func withoutDigits(_ label: String?) -> String? {
        label?.filter { !$0.isNumber }
    }
}
