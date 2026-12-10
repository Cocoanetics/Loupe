import ApplicationServices
import LoupeCore

@testable import LoupeMac

/// An accessibility tree held in memory, counting what is read from it.
final class FakeAXTree: AccessibilityTree {
    struct Element {
        var role: String
        var title: String?
        var value: String?
        var identifier: String?
        var domIdentifier: String?
        var children: [Int] = []
        var depth: Int
        /// Lets two nodes stand for one element, as two AX handles can.
        var key: Int?
    }

    var elements: [Element] = []
    private(set) var attributeReads: [Int: Int] = [:]
    private(set) var childrenReads: [Int: Int] = [:]
    /// Nodes whose role was read, which the search does once per element.
    private(set) var visitedNodes: Set<Int> = []
    var onRead: (() -> Void)?

    @discardableResult
    func add(
        under parent: Int? = nil, role: String, title: String? = nil, value: String? = nil,
        identifier: String? = nil, domIdentifier: String? = nil, key: Int? = nil
    ) -> Int {
        let index = elements.count
        elements.append(
            Element(
                role: role, title: title, value: value, identifier: identifier, domIdentifier: domIdentifier,
                depth: parent.map { elements[$0].depth + 1 } ?? 0, key: key))
        if let parent { elements[parent].children.append(index) }
        return index
    }

    func key(_ node: Int) -> Int { elements[node].key ?? node }

    func string(_ node: Int, _ attribute: String) -> String? {
        attributeReads[node, default: 0] += 1
        if attribute == kAXRoleAttribute { visitedNodes.insert(node) }
        onRead?()
        let element = elements[node]
        switch attribute {
            case kAXRoleAttribute: return element.role
            case kAXTitleAttribute: return element.title
            case kAXIdentifierAttribute: return element.identifier
            case "AXDOMIdentifier": return element.domIdentifier
            default: return nil
        }
    }

    func scalarDescription(_ node: Int, _ attribute: String) -> String? {
        attributeReads[node, default: 0] += 1
        onRead?()
        return attribute == kAXValueAttribute ? elements[node].value : nil
    }

    func children(_ node: Int) -> [Int] {
        childrenReads[node, default: 0] += 1
        return elements[node].children
    }

    /// The tree as a full describe would report it: every element, with ids,
    /// labels and identifiers built the way the describe walk builds them.
    func describe(_ roots: [LabelSearch<FakeAXTree>.Root]) -> [UINode] {
        var seen = Set<Int>()
        func walk(_ node: Int, id: String) -> [UINode] {
            guard seen.insert(key(node)).inserted else { return [] }
            let element = elements[node]
            let children = element.children.enumerated().flatMap { index, child in
                walk(child, id: MacDriver.childID(parent: id, axRole: elements[child].role, index: index))
            }
            return [
                UINode(
                    id: id, role: RoleMap.normalize(element.role),
                    label: MacDriver.label(
                        title: element.title, description: nil, value: element.value, roleDescription: nil,
                        axRole: element.role),
                    value: element.value, identifier: element.identifier ?? element.domIdentifier,
                    children: children)
            ]
        }
        return roots.flatMap { walk($0.node, id: $0.id) }
    }
}

extension LabelSearch.Outcome {
    var foundID: String? {
        if case .found(let id, _) = self { return id }
        return nil
    }

    /// The outcome in the reference's vocabulary, for comparison.
    var summary: String {
        switch self {
            case .found(let id, _): return "found \(id)"
            case .ambiguous(let matches): return "ambiguous \(matches.map(\.id))"
            case .unproven(let matches, _): return "unproven \(matches.map(\.id))"
            case .noExactMatch(let candidates, _, _, _): return "none \(candidates.map(\.id))"
        }
    }
}
