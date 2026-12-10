import ApplicationServices
import Foundation
import LoupeCore

extension MacDriver {
    // MARK: - Naming
    //
    // How an element is named and addressed. Shared by the describe walk and
    // the label search, so `describe` and `press` cannot disagree on a label or
    // print different handles for one element.

    /// Values longer than this are truncated: a text area can hold a whole
    /// document, and dumping it into a tree listing helps nobody.
    nonisolated private static let valueLimit = 400

    /// The element's identifier, from whichever attribute its toolkit uses.
    ///
    /// AppKit sets `AXIdentifier`. Chromium does not — it puts the DOM `id` in
    /// `AXDOMIdentifier` instead, so every Electron app looked to Loupe as though
    /// it identified nothing at all.
    ///
    /// Worth reading even though the values are often unhelpful: React generates
    /// ids like `_r_1r_` that change between renders, and seeing one is itself
    /// the useful signal — it says "do not key on this", which is a better answer
    /// than an empty column that could mean either "no id" or "not looked at".
    static func identifier(of element: AXUIElement) -> String? {
        if let native = AXAPI.string(element, kAXIdentifierAttribute), !native.isEmpty {
            return native
        }
        let dom = AXAPI.string(element, "AXDOMIdentifier")
        return (dom?.isEmpty ?? true) ? nil : dom
    }

    /// The id of an element's `index`th raw child.
    ///
    /// Built from the *raw* child index, not a filtered one, so the id stays a
    /// re-walkable path for ``element(atPath:)``.
    nonisolated static func childID(parent: String, axRole: String, index: Int) -> String {
        "\(parent)/\(RoleMap.idTag(for: RoleMap.normalize(axRole)))\(index)"
    }

    /// An element's human name, from what it says about itself. `value` is
    /// expected already truncated.
    nonisolated static func label(
        title: String?, description: String?, value: String?, roleDescription: String?, axRole: String
    ) -> String? {
        // A static text's whole content lives in AXValue, so fall back to it —
        // otherwise every label in the tree would come back nameless.
        //
        // AXRoleDescription is the last resort, and only when it says something the
        // role does not: window controls ("full screen button", "minimize button")
        // carry their only name there, and reporting them as unlabelled sends the
        // caller off to coordinates for a control that could simply be named. It is
        // skipped when it merely repeats the role, which would label every button in
        // the tree "button".
        if let name = title ?? description ?? value { return name }
        guard let roleDescription, !roleDescription.isEmpty else { return nil }
        let plain = axRole.replacingOccurrences(of: "AX", with: "").lowercased()
        return roleDescription.lowercased() == plain ? nil : roleDescription
    }

    nonisolated static func truncate(_ text: String) -> String {
        guard text.count > valueLimit else { return text }
        return String(text.prefix(valueLimit)) + "… (+\(text.count - valueLimit) more characters)"
    }
}
