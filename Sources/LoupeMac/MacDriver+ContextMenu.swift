import ApplicationServices
import CoreGraphics
import Foundation
import LoupeCore

extension MacDriver {
    // MARK: - Context menus

    /// Longest to wait for a context menu to appear after asking for one.
    static let contextMenuAppearTimeout: TimeInterval = 2
    /// Longest to wait for a context menu to go away after each way of closing it.
    static let contextMenuCloseTimeout: TimeInterval = 0.3
    /// How long an `AXShowMenu` call may block before it gives up waiting.
    static let showMenuCallTimeout: Float = 0.5

    /// Open an element's context menu with `AXShowMenu`, without moving the
    /// pointer, and report its items.
    ///
    /// `AXShowMenu` does not return while the app tracks the menu; it comes back
    /// with cannotComplete when its messaging timeout fires, menu still open
    /// (measured: at 1.5 s by default, at whatever the element's timeout says
    /// otherwise). So it runs on a thread of its own, listed in the call's
    /// ``Deadline/WorkScope``, with a short timeout, and this side watches for
    /// the menu instead.
    ///
    /// The result waits for that thread as well as for the menu. The scope runs
    /// ``shutdown()`` — which closes the menu — only after its work has drained,
    /// so a thread still blocked in the call would hold the close back, and a
    /// CLI that exits first would leave the menu open.
    func showMenu(_ needle: String) async throws -> ActionResult {
        let (id, element) = try await resolveElement(needle)
        let name = label(of: element, fallback: id)
        let actions = AXAPI.actions(element)
        guard actions.contains(kAXShowMenuAction) else {
            throw LoupeError.unsupported(
                "\(name) does not advertise AXShowMenu. It offers: "
                    + "\(actions.isEmpty ? "no actions at all" : actions.joined(separator: ", ")). "
                    + "Try a parent or child element, or `cursorrightclick:x,y` for a real secondary "
                    + "click at its position — which moves the pointer and brings the app forward, so "
                    + "the user sees it.")
        }
        // A menu still open would be found instead of the new one, and the app
        // may refuse to open a second while the first is tracking.
        try await closeContextMenu()

        ownsContextMenu = true
        let call = ShowMenuCall()
        let target = Unchecked(element)
        AXUIElementSetMessagingTimeout(element, Self.showMenuCallTimeout)
        Deadline.detachThread("AXShowMenu on \(name)") {
            let error = AXAPI.perform(target.value, kAXShowMenuAction)
            // Back to the global default for later reads of this element.
            AXUIElementSetMessagingTimeout(target.value, 0)
            call.finish(error)
        }

        let deadline = Date().addingTimeInterval(Self.contextMenuAppearTimeout)
        while Date() < deadline {
            // cannotComplete with a menu open is the messaging timeout, not a
            // refusal, so only other errors end the wait early.
            if let error = call.result, error != .success, error != .cannotComplete {
                throw LoupeError.failed("AXShowMenu on \(name) failed: \(AXAPI.describe(error))")
            }
            if call.result != nil, let menu = openContextMenu() {
                return ActionResult(
                    message: "opened the context menu of \(name): \(menuSummary(menu)). Press an "
                        + "item by name or by its \(contextMenuRootID)/ id; the menu closes after the "
                        + "press, and when this driver shuts down.",
                    payload: contextMenuRootID)
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Whatever the app did, leave nothing tracking behind a failed call.
        if openContextMenu() != nil { try await closeContextMenu() } else { postEscape() }
        let outcome =
            call.result == nil
            ? "did not return within \(Int(Self.contextMenuAppearTimeout))s — the app may not be answering"
            : "was accepted but no menu appeared within \(Int(Self.contextMenuAppearTimeout))s"
        throw LoupeError.failed(
            "AXShowMenu on \(name) \(outcome). A menu it left open was cancelled; with none in "
                + "sight, Escape was sent in case one is open where accessibility cannot see it.")
    }

    /// The context menu open in the app right now, if any.
    ///
    /// Where it hangs depends on the toolkit. It can be an `AXMenu` child of the
    /// application element; SwiftUI on current macOS parents it to the element
    /// that offered it instead (measured: a `List` row's `AXCell`), where nothing
    /// short of a full walk would find it. What every menu does have is an
    /// on-screen window at pop-up menu level, so a hit test inside the app's own
    /// such windows finds it wherever it is parented. The menu bar's menus sit at
    /// the same level and are skipped by their `AXMenuBarItem` parent. Some apps
    /// report it only through focus, hence the last fallback.
    ///
    /// Always looked up afresh: a closed menu's handle goes on answering its
    /// role, so a cached one cannot say whether the menu is still open.
    func openContextMenu() -> AXUIElement? {
        guard let application = applicationElement else { return nil }
        for child in AXAPI.children(application) where Self.isContextMenu(child) {
            return child
        }
        if let menu = contextMenuOnScreen(application) { return menu }
        guard let focused = AXAPI.element(application, kAXFocusedUIElementAttribute),
            AXAPI.string(focused, kAXRoleAttribute) == kAXMenuItemRole,
            let menu = AXAPI.element(focused, kAXParentAttribute),
            Self.isContextMenu(menu)
        else { return nil }
        return menu
    }

    /// Hit-test inside the app's pop-up menu windows and climb to the menu.
    ///
    /// Several points per window, because the window is larger than the menu it
    /// shows — its shadow is part of it — and a point in the margin hits whatever
    /// is underneath.
    private func contextMenuOnScreen(_ application: AXUIElement) -> AXUIElement? {
        guard let pid = runningApplication?.processIdentifier else { return nil }
        for frame in Self.popUpMenuWindowFrames(owner: pid) {
            for fractionY in [0.5, 0.25, 0.75, 0.1, 0.9] {
                let point = (x: frame.midX, y: frame.minY + frame.height * fractionY)
                guard let hit = AXAPI.elementAt(application, x: point.x, y: point.y) else { continue }
                var candidate: AXUIElement? = hit
                for _ in 0..<3 {
                    guard let current = candidate else { break }
                    if Self.isContextMenu(current) { return current }
                    candidate = AXAPI.element(current, kAXParentAttribute)
                }
            }
        }
        return nil
    }

    /// Screen frames of the on-screen windows `owner` has at pop-up menu level.
    private static func popUpMenuWindowFrames(owner: pid_t) -> [CGRect] {
        guard
            let windows = CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return [] }
        let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return windows.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == owner,
                (window[kCGWindowLayer as String] as? Int) == level,
                let bounds = window[kCGWindowBounds as String] as? [String: Any]
            else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }

    private static func isContextMenu(_ element: AXUIElement) -> Bool {
        guard AXAPI.string(element, kAXRoleAttribute) == kAXMenuRole else { return false }
        let parent = AXAPI.element(element, kAXParentAttribute)
        return parent.flatMap { AXAPI.string($0, kAXRoleAttribute) } != kAXMenuBarItemRole
    }

    /// Close whatever context menu is open: `AXCancel` first, then Escape to the
    /// process, then a check that it really went.
    ///
    /// Cancel alone does not always close it, and a menu left open is worse than
    /// a failure — every later read returns that menu — so one that survives
    /// both throws instead of being reported closed.
    func closeContextMenu() async throws {
        // Ids under `cm/` name the items of whichever menu is open, so a cached
        // one would send a press for the next menu's item to this one's.
        forgetContextMenuPaths()
        defer { if openContextMenu() == nil { ownsContextMenu = false } }
        guard let menu = openContextMenu() else { return }
        _ = AXAPI.perform(menu, kAXCancelAction)
        if await contextMenuClosed() { return }
        postEscape()
        if await contextMenuClosed() { return }
        throw LoupeError.failed(
            "a context menu is still open in \(runningApplication?.localizedName ?? appLocator) "
                + "after AXCancel and Escape, so later reads would return the menu instead of the "
                + "window. Close it by hand.")
    }

    /// `showMenu` and `cursorRightClick`, routed from ``perform(_:)``.
    func performContextMenuAction(_ action: UIAction) async throws -> ActionResult {
        switch action {
            case .showMenu(let node):
                return try await showMenu(node)
            case .cursorRightClick(let x, let y, let space):
                return try await rightClick(x: x, y: y, space: space)
            default:
                throw LoupeError.unsupported("\(action) is not a context-menu action")
        }
    }

    /// Press, then close the context menu if the pressed element was one of its
    /// items. Choosing an item normally closes the menu; this makes sure.
    func pressClosingContextMenu(_ needle: String) async throws -> ActionResult {
        let result = try await press(needle)
        if let id = result.payload { try await closeContextMenuAfterPress(id) }
        return result
    }

    private func closeContextMenuAfterPress(_ id: String) async throws {
        guard id == contextMenuRootID || id.hasPrefix("\(contextMenuRootID)/") else { return }
        // An item that opens a submenu leaves the menu open on purpose.
        if let item = nodeIndex[id],
            AXAPI.children(item).contains(where: { AXAPI.string($0, kAXRoleAttribute) == kAXMenuRole }) {
            return
        }
        try await closeContextMenu()
    }

    /// Whether the menu went away within ``contextMenuCloseTimeout``.
    ///
    /// The wait ignores cancellation: this is cleanup, and a cancelled caller is
    /// exactly the one whose menu still has to be closed.
    private func contextMenuClosed() async -> Bool {
        let deadline = Date().addingTimeInterval(Self.contextMenuCloseTimeout)
        while openContextMenu() != nil {
            guard Date() < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private func forgetContextMenuPaths() {
        nodeIndex = nodeIndex.filter { id, _ in
            id != contextMenuRootID && !id.hasPrefix("\(contextMenuRootID)/")
        }
    }

    /// Wait for a context menu after something that may open one, such as a
    /// real secondary click. Nil when none appeared.
    func awaitContextMenu() async throws -> AXUIElement? {
        let deadline = Date().addingTimeInterval(Self.contextMenuAppearTimeout)
        while Date() < deadline {
            if let menu = openContextMenu() { return menu }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// The menu's items as `cm/i3 'Rename'`, the ids describe will give them.
    /// Separators carry no title and are left out.
    func menuSummary(_ menu: AXUIElement) -> String {
        let items = AXAPI.children(menu).enumerated().compactMap { index, item -> String? in
            guard let title = AXAPI.string(item, kAXTitleAttribute) else { return nil }
            let role = RoleMap.normalize(AXAPI.string(item, kAXRoleAttribute) ?? kAXUnknownRole)
            let enabled = AXAPI.bool(item, kAXEnabledAttribute) ?? true
            return "\(contextMenuRootID)/\(RoleMap.idTag(for: role))\(index) '\(title)'"
                + (enabled ? "" : " (disabled)")
        }
        return items.isEmpty ? "no titled items" : items.joined(separator: ", ")
    }

    private func postEscape() {
        guard let pid = runningApplication?.processIdentifier,
            let escape = MacKeyboard.namedKeys["escape"]
        else { return }
        try? MacKeyboard.post(key: escape, flags: [], to: pid)
    }
}

/// The outcome of an `AXShowMenu` call running on its own thread, read from the
/// main actor while that thread may still be blocked inside it.
private final class ShowMenuCall: @unchecked Sendable {
    private let lock = NSLock()
    private var error: AXError?

    var result: AXError? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }

    func finish(_ error: AXError) {
        lock.lock()
        self.error = error
        lock.unlock()
    }
}
