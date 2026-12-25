import Foundation
import XCTest

/// Turns an `XCUIElementSnapshot` into the shape Loupe's `UINode` decodes.
///
/// The snapshot is the whole reason for the bridge: it is the same tree XCUI
/// itself matches against, with real nesting, device-point frames and element
/// types — none of which survive the accessibility route.
@MainActor
enum Tree {

    static func node(of app: XCUIApplication) throws -> [String: Any] {
        node(of: try app.snapshot(), path: "e")
    }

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

    /// The live element at the place of a node.
    static func element(at path: String, in app: XCUIApplication) -> XCUIElement {
        path.split(separator: "/").dropFirst().compactMap { Int($0) }.reduce(app as XCUIElement) { parent, index in
            parent.children(matching: .any).element(boundBy: index)
        }
    }

    static func frame(of node: [String: Any]) -> CGRect {
        guard let frame = node["frame"] as? [String: Double], let x = frame["x"], let y = frame["y"],
              let width = frame["width"], let height = frame["height"] else { return .null }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// - Parameter path: the element's position in the tree, used as its handle.
    ///   Index-based rather than anything semantic, because it has to survive
    ///   being sent to the host and quoted back — and, like every Loupe handle,
    ///   it is only valid until the next describe.
    private static func node(of snapshot: XCUIElementSnapshot, path: String) -> [String: Any] {
        let frame = snapshot.frame
        var node: [String: Any] = [
            "id": path,
            "role": role(for: snapshot.elementType),
            "rawRole": name(for: snapshot.elementType),
            "enabled": snapshot.isEnabled,
            "focused": snapshot.hasFocus,
            "actions": actions(for: snapshot),
            "frame": [
                "x": frame.origin.x, "y": frame.origin.y,
                "width": frame.size.width, "height": frame.size.height
            ] as [String: Double]
        ]
        if !snapshot.label.isEmpty { node["label"] = snapshot.label }
        if !snapshot.identifier.isEmpty { node["identifier"] = snapshot.identifier }
        if let value = snapshot.value, !"\(value)".isEmpty { node["value"] = "\(value)" }
        // `isSelected` has no UINode field of its own; it rides along on the
        // focus flag, which is the closest thing Loupe models.
        if snapshot.isSelected { node["focused"] = true }

        let children = snapshot.children.enumerated().map { index, child in
            self.node(of: child, path: "\(path)/\(index)")
        }
        if !children.isEmpty { node["children"] = children }
        return node
    }

    /// What the element can plausibly be asked to do. The host uses this to
    /// decide whether an element is worth offering, exactly as it does for the
    /// macOS and web surfaces.
    private static func actions(for snapshot: XCUIElementSnapshot) -> [String] {
        guard snapshot.isEnabled else { return [] }
        switch snapshot.elementType {
            case .button, .link, .cell, .menuItem, .tab, .toolbarButton, .radioButton,
                 .checkBox, .switch, .staticText, .image, .icon, .key, .keyboard:
                return ["press"]
            case .textField, .secureTextField, .searchField, .textView:
                return ["press", "setValue"]
            case .slider, .stepper, .pickerWheel, .segmentedControl:
                return ["press", "adjust"]
            default:
                return []
        }
    }

    /// XCUI's own case name for the element type, which is what typed queries
    /// (`app.tabBars`, `app.alerts`, …) match on the host.
    ///
    /// Spelled out rather than `String(describing:)`, which only yields
    /// `XCUIElementType(rawValue: 22)`. The host keeps the same table, indexed by
    /// raw value, to read runners built before this existed.
    private static func name(for type: XCUIElement.ElementType) -> String {
        switch type {
            case .any: return "any"
            case .other: return "other"
            case .application: return "application"
            case .group: return "group"
            case .window: return "window"
            case .sheet: return "sheet"
            case .drawer: return "drawer"
            case .alert: return "alert"
            case .dialog: return "dialog"
            case .button: return "button"
            case .radioButton: return "radioButton"
            case .radioGroup: return "radioGroup"
            case .checkBox: return "checkBox"
            case .disclosureTriangle: return "disclosureTriangle"
            case .popUpButton: return "popUpButton"
            case .comboBox: return "comboBox"
            case .menuButton: return "menuButton"
            case .toolbarButton: return "toolbarButton"
            case .popover: return "popover"
            case .keyboard: return "keyboard"
            case .key: return "key"
            case .navigationBar: return "navigationBar"
            case .tabBar: return "tabBar"
            case .tabGroup: return "tabGroup"
            case .toolbar: return "toolbar"
            case .statusBar: return "statusBar"
            case .table: return "table"
            case .tableRow: return "tableRow"
            case .tableColumn: return "tableColumn"
            case .outline: return "outline"
            case .outlineRow: return "outlineRow"
            case .browser: return "browser"
            case .collectionView: return "collectionView"
            case .slider: return "slider"
            case .pageIndicator: return "pageIndicator"
            case .progressIndicator: return "progressIndicator"
            case .activityIndicator: return "activityIndicator"
            case .segmentedControl: return "segmentedControl"
            case .picker: return "picker"
            case .pickerWheel: return "pickerWheel"
            case .switch: return "switch"
            case .toggle: return "toggle"
            case .link: return "link"
            case .image: return "image"
            case .icon: return "icon"
            case .searchField: return "searchField"
            case .scrollView: return "scrollView"
            case .scrollBar: return "scrollBar"
            case .staticText: return "staticText"
            case .textField: return "textField"
            case .secureTextField: return "secureTextField"
            case .datePicker: return "datePicker"
            case .textView: return "textView"
            case .menu: return "menu"
            case .menuItem: return "menuItem"
            case .menuBar: return "menuBar"
            case .menuBarItem: return "menuBarItem"
            case .map: return "map"
            case .webView: return "webView"
            case .incrementArrow: return "incrementArrow"
            case .decrementArrow: return "decrementArrow"
            case .timeline: return "timeline"
            case .ratingIndicator: return "ratingIndicator"
            case .valueIndicator: return "valueIndicator"
            case .splitGroup: return "splitGroup"
            case .splitter: return "splitter"
            case .relevanceIndicator: return "relevanceIndicator"
            case .colorWell: return "colorWell"
            case .helpTag: return "helpTag"
            case .matte: return "matte"
            case .dockItem: return "dockItem"
            case .ruler: return "ruler"
            case .rulerMarker: return "rulerMarker"
            case .grid: return "grid"
            case .levelIndicator: return "levelIndicator"
            case .cell: return "cell"
            case .layoutArea: return "layoutArea"
            case .layoutItem: return "layoutItem"
            case .handle: return "handle"
            case .stepper: return "stepper"
            case .tab: return "tab"
            case .touchBar: return "touchBar"
            case .statusItem: return "statusItem"
            @unknown default: return "XCUIElementType(rawValue: \(type.rawValue))"
        }
    }

    /// XCUI's element types collapsed onto the fifteen roles Loupe normalizes
    /// every hierarchy down to, so a `sim:` tree reads like a `mac:` one.
    private static func role(for type: XCUIElement.ElementType) -> String {
        switch type {
            case .button, .toolbarButton, .popUpButton, .menuButton, .disclosureTriangle,
                 .tab, .key:
                return "button"
            case .radioButton: return "radio"
            case .checkBox, .switch, .toggle: return "checkbox"
            case .link: return "link"
            case .staticText: return "text"
            case .textField, .secureTextField, .searchField, .comboBox, .datePicker, .textView:
                return "textfield"
            case .image, .icon: return "image"
            case .window, .sheet, .alert, .dialog: return "window"
            case .menu, .menuBar: return "menu"
            case .menuItem, .menuBarItem: return "menuitem"
            case .table, .collectionView, .outline, .scrollView, .grid, .pickerWheel, .picker:
                return "list"
            case .cell, .tableRow, .outlineRow, .tableColumn: return "cell"
            case .slider: return "slider"
            case .group, .navigationBar, .tabBar, .tabGroup, .toolbar, .statusBar, .layoutArea,
                 .splitGroup, .drawer, .popover, .radioGroup, .segmentedControl, .other:
                return type == .other ? "other" : "group"
            default:
                return "other"
        }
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

    init(_ raw: Any) throws {
        guard let raw = raw as? [String: Any], let path = raw["id"] as? String,
              let x = raw["x"] as? Double, let y = raw["y"] as? Double else {
            throw BridgeError("an element needs an id and a point")
        }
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
    @MainActor
    func currentPath(in root: [String: Any]) -> String? {
        let similar = Tree.flattened(root).filter {
            $0["rawRole"] as? String == type && $0["identifier"] as? String == identifier
        }
        var same = similar.filter { $0["label"] as? String == label }
        if same.isEmpty {
            // A clock or a counter in the label has moved on.
            same = similar.filter { Self.withoutDigits($0["label"] as? String) == Self.withoutDigits(label) }
        }
        let paths = same.filter { Tree.frame(of: $0).contains(point) }.compactMap { $0["id"] as? String }
        if paths.contains(path) { return path }
        // Without a name, only its place tells it from others.
        return identifier == nil && label == nil ? nil : paths.first
    }

    private static func withoutDigits(_ label: String?) -> String? {
        label?.filter { !$0.isNumber }
    }
}
