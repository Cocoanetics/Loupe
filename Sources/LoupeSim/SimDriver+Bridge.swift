import Foundation
import LoupeCore

extension SimDriver {

    /// The bridge for this driver's device, started on first use.
    func bridge(displayScoped: Bool = false) async throws -> Bridge {
        if displayScoped, let context = expectedContext {
            guard context.active != false, context.scaleVerified, context.generation != nil else {
                throw LoupeError.failed(
                    "inactive or unverified capture context; capture and describe again before input")
            }
        }
        let device = try await ensureReady().device
        let selection: Data?
        if displayScoped { selection = try await bridgeDisplay(on: device.udid) } else { selection = nil }
        var bridge = try await Bridge.live(for: device.udid, cached: liveBridge.value)
        bridge.selectedDisplay = selection
        liveBridge.value = bridge
        return bridge
    }

    /// Reject before starting a runner. Inventory includes inactive panels, unlike
    /// XCUIScreen's active-only list; a closed Duo is still a multi-display device.
    func bridgeDisplay(on udid: String) async throws -> Data {
        let budget = min(20, Bridge.observationDeadline?.timeIntervalSinceNow ?? 20)
        guard budget > 0 else { throw LoupeError.timeout("simulator observation deadline expired") }
        let inventory = try await captureIO.inventory(udid, budget)
        let selected = try inventory.selected(invocationSelection, device: udid)
        let mapping = SimulatorDisplayMapping(simulatorID: udid, selected: selected,
            bundleID: "", generation: .init(epoch: UUID(), revision: 0), continuousObservation: false)
        guard inventory.displays.count == 1, selected.active else {
            throw LoupeError.unsupported("unverified selected display \(selected.displayId): "
                + "\(mapping.resolvePublicAPIs()); it can still be captured, without annotations; "
                + "use a single-display simulator for describe and input")
        }
        return try JSONEncoder().encode(selected)
    }

    /// The tree of whatever the bridge is pointed at.
    func describeViaBridge(_ options: DescribeOptions) async throws -> [UINode] {
        let bridge = try await bridge(displayScoped: true)
        if try await bridge.health().bundleID.isEmpty {
            throw LoupeError.failed(
                "no app is selected on the simulator — run `loupe act sim:… --step launch:<bundle id>` "
                    + "first, or open the app on the device")
        }
        let roots = try await bridge.describe()
        // The bridge hands back the whole tree whatever the depth, so re-rooting
        // is just picking the branch — and it has to happen *before* the prune,
        // or the depth would be spent reaching the branch instead of exploring it.
        if let root = options.root, !root.isEmpty {
            guard let branch = roots.compactMap({ $0.subtree(withID: root) }).first else {
                throw LoupeError.nodeNotFound(root)
            }
            return Self.prune([branch], options: options, depth: 0)
        }
        return Self.prune(roots, options: options, depth: 0)
    }

    /// XCUI's tree is faithful but enormous: a SwiftUI screen arrives as twenty
    /// nested `other` containers before anything with a name. Collapsing them
    /// costs nothing — a container with no label, no identifier and no action is
    /// not something a script can address — and it is the difference between a
    /// tree an agent can read and one it cannot.
    static func prune(
        _ nodes: [UINode], options: DescribeOptions, depth: Int
    ) -> [UINode] {
        var kept: [UINode] = []
        for node in nodes {
            // At the frontier, say what is under here instead of returning an
            // empty list. Twenty nested containers before anything named is
            // normal on this surface, so a caller who stops one level short sees
            // a screen that looks empty and concludes the app is unreachable.
            let atFrontier = depth + 1 >= options.maxDepth
            let children =
                atFrontier ? [] : prune(node.children, options: options, depth: depth + 1)
            let elided =
                (atFrontier && !node.children.isEmpty)
                ? Elision(children: node.children.count, reason: .depth) : nil

            if Self.isPassThrough(node), elided == nil {
                // Hoist the children into the parent's place rather than
                // dropping them with their container.
                kept.append(contentsOf: children)
                continue
            }
            if options.interestingOnly, !Self.isInteresting(node), children.isEmpty, elided == nil {
                continue
            }
            // An elided node survives the filter: its subtree was never walked,
            // so "does not match" is not something we know.
            if let needle = options.filter, !Self.subtreeMatches(node, needle), elided == nil {
                continue
            }
            var copy = node
            copy.children = children
            copy.elided = elided
            kept.append(copy)
        }
        return kept
    }

    /// A container that exists only for layout: nothing names it and nothing can
    /// act on it.
    private static func isPassThrough(_ node: UINode) -> Bool {
        guard node.role == "other" || node.role == "group" else { return false }
        let unnamed = (node.label?.isEmpty ?? true) && (node.identifier?.isEmpty ?? true)
        return unnamed && node.actions.isEmpty
    }

    private static func isInteresting(_ node: UINode) -> Bool {
        if !node.actions.isEmpty { return true }
        if !(node.label?.isEmpty ?? true) { return true }
        if !(node.identifier?.isEmpty ?? true) { return true }
        return !(node.value?.isEmpty ?? true)
    }

    private static func subtreeMatches(_ node: UINode, _ needle: String) -> Bool {
        node.flattened().contains { $0.matches(needle) }
    }

    /// Turn a Loupe action into a bridge call.
    ///
    /// Element-addressed actions resolve to a point first: a snapshot cannot be
    /// turned back into the XCUI query that produced it, so the host looks the
    /// element up in the tree it was just given and sends the centre of its
    /// frame. `XCUICoordinate` then delivers a real touch, which is also why
    /// gestures and scrolling work rather than being approximated.
    /// This driver delivers app input in screen points; native system-window
    /// setup is a separate finite XCTest flow (Docs/simulator-audits.md), not an
    /// arbitrary size setter exposed by the SwiftScript XCUI facade.
    func performViaBridge(_ action: UIAction) async throws -> ActionResult? {
        try await performViaBridge(action, via: bridge(displayScoped: true))
    }

    /// Injectable connection; conversion and transport are the production action path.
    func performViaBridge(_ action: UIAction, via bridge: Bridge) async throws -> ActionResult? {
        switch action {
            case .press(let node):
                let target = try await locate(node, via: bridge)
                let geometry = try await inputGeometry(via: bridge, element: target)
                try requireVisible(target.point, in: geometry)
                let message = try await deliver(geometry, via: bridge,
                    kind: "tap", extra: ["x": target.point.x, "y": target.point.y])
                return ActionResult(message: "\(message) \(describe(target.node))")

            case .setValue(let node, let value):
                let target = try await locate(node, via: bridge)
                let geometry = try await inputGeometry(via: bridge, element: target)
                try requireVisible(target.point, in: geometry)
                let message = try await deliver(geometry, via: bridge,
                    kind: "tapAndType",
                    extra: ["x": target.point.x, "y": target.point.y, "text": value])
                return ActionResult(
                    message: "\(message) into \(describe(target.node))",
                    payload: Secrets.redact(value))

            case .type(let text):
                let geometry = try await inputGeometry(via: bridge)
                _ = try geometry.requireWindow()
                let message = try await deliver(geometry, via: bridge, kind: "type", extra: ["text": text])
                return ActionResult(message: message)

            case .key(let key):
                let geometry = try await inputGeometry(via: bridge)
                _ = try geometry.requireWindow()
                let message = try await deliver(geometry, via: bridge, kind: "key", extra: ["key": key])
                return ActionResult(message: "\(message): \(key)")

            case .click(let x, let y, let space, _):
                let geometry = try await inputGeometry(via: bridge)
                let point = try devicePoint(x: x, y: y, space: space, geometry: geometry)
                let message = try await deliver(geometry, via: bridge,
                    kind: "tap", extra: ["x": point.x, "y": point.y])
                return ActionResult(message: "\(message) at (\(Int(point.x)), \(Int(point.y)))")

            default:
                return try await performGesture(action, via: bridge)
        }
    }

    private func performGesture(_ action: UIAction, via bridge: Bridge) async throws
        -> ActionResult? {
        switch action {
            case .scroll(let dx, let dy, let node):
                let target: LocatedElement?
                if let node { target = try await locate(node, via: bridge) } else { target = nil }
                let geometry = try await inputGeometry(via: bridge, element: target)
                let origin = try target.map {
                    try Self.swipeOrigin(frame: $0.node.frame, safeBounds: safeBounds(geometry))
                }
                let message = try await scroll(dx: dx, dy: dy, origin: origin, geometry: geometry, via: bridge)
                return ActionResult(message: message + (target.map { " on \(describe($0.node))" } ?? ""))

            // The runner already implements both kinds, so neither needs a
            // protocol bump or a capability of its own.
            case .doubleTap(let node):
                let target = try await locate(node, via: bridge)
                let geometry = try await inputGeometry(via: bridge, element: target)
                try requireVisible(target.point, in: geometry)
                let message = try await deliver(geometry, via: bridge,
                    kind: "doubleTap", extra: ["x": target.point.x, "y": target.point.y])
                return ActionResult(message: "\(message) \(describe(target.node))")

            case .longPress(let node, let duration):
                guard UIAction.isValidLongPress(duration) else {
                    throw LoupeError.failed(
                        "a long press needs a duration above 0 and at most "
                            + "\(Int(UIAction.maximumLongPressDuration)) seconds, got \(duration)")
                }
                let target = try await locate(node, via: bridge)
                let geometry = try await inputGeometry(via: bridge, element: target)
                try requireVisible(target.point, in: geometry)
                let message = try await deliver(geometry, via: bridge,
                    kind: "longPress",
                    extra: ["x": target.point.x, "y": target.point.y, "duration": duration])
                return ActionResult(message: "\(message) on \(describe(target.node))")

            case .scrollTo(let node):
                let target = try await locate(node, via: bridge)
                let geometry = try await inputGeometry(via: bridge, element: target)
                // Visibility uses window edges; safe insets apply only to the gesture.
                let visible = try geometry.requireWindow().visibleBounds!
                let bounds = CGRect(x: visible.x, y: visible.y, width: visible.width, height: visible.height)
                let frame = target.node.frame!
                if bounds.contains(CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)) {
                    return ActionResult(message: "\(describe(target.node)) is already on screen")
                }
                let dx = frame.x < bounds.minX ? -300.0 : (frame.x + frame.width > bounds.maxX ? 300.0 : 0)
                let dy = frame.y < bounds.minY ? -300.0 : (frame.y + frame.height > bounds.maxY ? 300.0 : 0)
                let message = try await scroll(dx: dx, dy: dy, geometry: geometry, via: bridge)
                return ActionResult(message: "\(message) toward \(describe(target.node))")

            default:
                return nil
        }
    }

    // MARK: - Resolution

    /// An element as the runner described it a moment ago.
    struct LocatedElement {
        let node: UINode
        let context: SimulatorGeometry.DisplayContext
        let owningWindow: UINode?
        let point: CGPoint
        /// The labels in its list row. Every row may have the same buttons.
        let rowLabels: [String]?
    }

    private func locate(_ needle: String, via bridge: Bridge) async throws -> LocatedElement {
        let described = try await bridge.contextualDescription()
        let roots = described.roots
        let all = roots.flatMap { $0.flattened() }
        guard let node = Self.match(needle, in: all) else {
            throw LoupeError.nodeNotFound(needle)
        }
        guard let frame = node.frame, SimulatorGeometry.valid(frame) else {
            throw LoupeError.failed("'\(needle)' has no frame to tap")
        }
        let row = all.last { $0.rawRole == "cell" && $0.subtree(withID: node.id) != nil }
        let window = all.last { $0.rawRole == "window" && $0.subtree(withID: node.id) != nil }
        return LocatedElement(node: node, context: described.context, owningWindow: window,
                              point: CGPoint(x: frame.centerX, y: frame.centerY),
                              rowLabels: row?.flattened().compactMap(\.label))
    }

    /// Same order the other surfaces use: exact id, identifier, label, then a
    /// substring, preferring something actionable and enabled.
    private static func match(_ needle: String, in nodes: [UINode]) -> UINode? {
        if let hit = nodes.first(where: { $0.id == needle }) { return hit }
        if let hit = nodes.first(where: { $0.identifier == needle }) { return hit }
        if let hit = nodes.first(where: { $0.label == needle }) { return hit }
        let fuzzy = nodes.filter { $0.matches(needle) }
        return fuzzy.first { !$0.actions.isEmpty && $0.enabled }
            ?? fuzzy.first { $0.enabled }
            ?? fuzzy.first
    }

    func devicePoint(
        x: Double, y: Double, space: CoordinateSpace, geometry: SimulatorGeometry
    ) throws -> CGPoint {
        guard x.isFinite, y.isFinite else { throw LoupeError.failed("input coordinates must be finite") }
        if space == .normalized, !(0...1).contains(x) || !(0...1).contains(y) {
            throw LoupeError.failed("normalized input must be in 0…1")
        }
        let window = try space == .screenPoints ? geometry.displayFrame : geometry.requireWindow().frame
        if space == .windowPixels, !geometry.scaleVerification.verified {
            throw LoupeError.failed("window pixel input requires a verified backing scale")
        }
        let point = space.toScreenPoint(x: x, y: y, windowFrame: window, backingScale: geometry.backingScale)
        let result = CGPoint(x: point.x, y: point.y)
        let display = geometry.displayFrame
        guard display.containsInputPoint(result) else {
            throw LoupeError.failed("input point is outside the simulator display")
        }
        if space != .screenPoints { try requireVisible(result, in: geometry) }
        return result
    }

    private func requireVisible(_ point: CGPoint, in geometry: SimulatorGeometry) throws {
        let window = try geometry.requireWindow()
        let frame = window.visibleBounds!
        guard frame.containsInputPoint(point) else {
            throw LoupeError.failed("input point is outside the selected window's visible bounds")
        }
    }

    private func safeBounds(_ geometry: SimulatorGeometry) throws -> CGRect {
        let frame = try geometry.requireWindow().visibleBounds!
        guard frame.width >= 4, frame.height >= 4 else {
            throw LoupeError.failed("visible window is too small for a safe scroll gesture")
        }
        // Stay away from system window controls and resize handles on every side.
        let inset = min(24, min(frame.width, frame.height) / 4)
        return CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
            .insetBy(dx: inset, dy: inset)
    }

    /// Closest safe point to the element centre. Never substitute the window centre.
    static func swipeOrigin(frame: Frame?, safeBounds: CGRect) throws -> CGPoint {
        guard let frame, SimulatorGeometry.valid(frame) else {
            throw LoupeError.failed("element has no frame to swipe")
        }
        let element = CGRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height)
        let overlap = element.intersection(safeBounds)
        guard !overlap.isNull, !overlap.isEmpty else {
            throw LoupeError.failed("element has no point inside the selected window's safe visible bounds")
        }
        // CGRect.contains excludes the maximum edges, as does the bridge.
        return CGPoint(x: min(overlap.maxX.nextDown, max(overlap.minX, frame.centerX)),
                       y: min(overlap.maxY.nextDown, max(overlap.minY, frame.centerY)))
    }

    private func scroll(
        dx: Double, dy: Double, origin: CGPoint? = nil, geometry: SimulatorGeometry, via bridge: Bridge
    ) async throws -> String {
        guard dx.isFinite, dy.isFinite else { throw LoupeError.failed("scroll deltas must be finite") }
        let bounds = try safeBounds(geometry)
        let start = origin ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let endX = min(origin == nil ? bounds.maxX - 1 : bounds.maxX.nextDown, max(bounds.minX, start.x - dx))
        let endY = min(origin == nil ? bounds.maxY - 1 : bounds.maxY.nextDown, max(bounds.minY, start.y - dy))
        // Clamping at a safe edge can turn a drag into a tap on the target.
        guard hypot(endX - start.x, endY - start.y) >= 10 else {
            throw LoupeError.failed(
                "scroll gesture is too short after clamping to safe visible bounds (minimum 10 points)")
        }
        let message = try await deliver(geometry, via: bridge, kind: "swipe", extra: [
            "x": start.x, "y": start.y, "dx": endX - start.x, "dy": endY - start.y
        ])
        return "\(message) from (\(start.x), \(start.y))"
    }

    private func deliver(
        _ geometry: SimulatorGeometry, via bridge: Bridge, kind: String, extra: [String: Any]
    ) async throws -> String {
        var body = extra
        body["geometryToken"] = geometry.token
        body["coordinateSpace"] = "screenPoints"
        return try await bridge.perform(kind: kind, extra: body)
    }

    private func describe(_ node: UINode) -> String {
        let name = node.label ?? node.identifier ?? node.id
        return "\(node.role) \"\(name)\""
    }

    /// Which app the device is showing, so `describe` works without a launch.
    static func frontmostApp(on udid: String) async -> String? {
        // `simctl listapps` gives what is installed, not what is frontmost;
        // the running process list is the closest public answer.
        guard
            let output = try? await Simctl.run(
                ["spawn", udid, "launchctl", "list"], timeout: 20),
            output.succeeded
        else { return nil }
        for line in output.out.components(separatedBy: "\n") {
            // UIKitApplication:<bundle id>[…] is how launchd names a running app.
            guard let range = line.range(of: "UIKitApplication:") else { continue }
            let rest = line[range.upperBound...]
            let bundleID = rest.prefix { $0 != "[" && $0 != " " }
            if !bundleID.isEmpty, !bundleID.hasPrefix("com.apple.springboard") {
                return String(bundleID)
            }
        }
        return nil
    }
}
