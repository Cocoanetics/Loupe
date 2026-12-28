import Foundation
import LoupeKit

/// The optional action arguments the acting tools take, gathered into one value
/// so the conversion has a single parameter instead of thirteen.
struct ActionRequest {
    var press: String?
    var setValue: String?
    var showMenu: String?
    var click: String?
    var cursorClick: String?
    var cursorRightClick: String?
    var type: String?
    var key: String?
    var scroll: String?
    var open: String?
    var launch: String?
    var eval: String?
    var steps: [String]?

    /// The steps in the order a form actually wants them: get to the right place,
    /// activate, put values in, then point and type. The same ordering the CLI
    /// uses, and for the same reason — pressing before setting submits an empty
    /// form. Explicit ordered steps take precedence over the individual arguments.
    func actions() throws -> [UIAction] {
        if let steps, !steps.isEmpty { return try steps.map(UIAction.parse(step:)) }
        var out: [UIAction] = []
        out += try arrivalActions()
        out += try elementActions()
        out += try inputActions()
        if let eval { out.append(.evaluate(eval)) }
        return out
    }

    /// Getting to the screen the rest of the steps expect.
    private func arrivalActions() throws -> [UIAction] {
        var out: [UIAction] = []
        if let launch { out.append(.launch(Target.absoluteLocator(launch))) }
        if let open { out.append(.navigate(try EnvironmentInterpolation.expand(open))) }
        return out
    }

    /// Steps that name an element rather than a coordinate.
    private func elementActions() throws -> [UIAction] {
        var out: [UIAction] = []
        if let press { out.append(.press(node: press)) }
        // Must throw rather than fall back to the literal: an unresolved
        // {{NAME}} typed into a password field fails as "wrong credentials",
        // and the missing variable is the last thing anyone suspects.
        if let setValue { out.append(try UIAction.parse(step: "set:\(setValue)")) }
        if let showMenu { out.append(.showMenu(node: showMenu)) }
        return out
    }

    /// Pointer and keyboard steps, which act on whatever is under the point or
    /// has focus.
    private func inputActions() throws -> [UIAction] {
        var out: [UIAction] = []
        // Coordinates go through the CLI's own step parser rather than a second
        // number-splitter here, so `px:`/`n:`/`screen:` prefixes work identically
        // on both surfaces, and a malformed value fails the call on both.
        if let click { out.append(try UIAction.parse(step: "click:\(click)")) }
        if let cursorClick { out.append(try UIAction.parse(step: "cursorclick:\(cursorClick)")) }
        if let cursorRightClick { out.append(try UIAction.parse(step: "cursorrightclick:\(cursorRightClick)")) }
        if let type { out.append(.type(try EnvironmentInterpolation.expand(type))) }
        if let key { out.append(.key(key)) }
        if let scroll { out.append(try UIAction.parse(step: "scroll:\(scroll)")) }
        return out
    }
}
