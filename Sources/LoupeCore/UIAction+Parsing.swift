import Foundation

extension UIAction {
    /// Parse an ordered step written as `kind:argument`.
    ///
    /// Exists so callers can express a *sequence* whose order is preserved
    /// exactly. Grouping flags by kind (all the `--set`s, then all the
    /// `--press`es) silently reorders "fill the form, then submit it" into
    /// "submit the empty form, then fill it" — which fails in a way that looks
    /// like a broken selector rather than a mis-ordered script.
    public static func parse(step raw: String) throws -> UIAction {
        guard let colon = raw.firstIndex(of: ":") else {
            throw LoupeError.failed("step '\(raw)' is missing its kind, e.g. press:Login")
        }
        let kind = String(raw[raw.startIndex..<colon]).lowercased()
        let argument = String(raw[raw.index(after: colon)...])

        // Each group returns nil for a kind it does not own. Grouping the kinds by
        // what they do — address an element, inject input, act on the target,
        // wait — keeps every branch next to the syntax notes that explain it.
        if let action = try nodeStep(kind: kind, argument: argument, raw: raw) { return action }
        if let action = fieldStep(kind: kind, argument: argument) { return action }
        if let action = try inputStep(kind: kind, argument: argument, raw: raw) { return action }
        if let action = try targetStep(kind: kind, argument: argument) { return action }
        if let action = try waitStep(kind: kind, argument: argument, raw: raw) { return action }

        throw LoupeError.failed(
            "unknown step kind '\(kind)' — use open, launch, set, press, doubletap, longpress, "
                + "showmenu, focus, confirm, click, cursorclick, cursorrightclick, cursordoubleclick, "
                + "type, key, scroll, eval or wait")
    }

    /// Steps that name an element: `press:Login`, `set:Email=…`, `reveal:Footer`.
    private static func nodeStep(kind: String, argument: String, raw: String) throws -> UIAction? {
        switch kind {
            case "press": return .press(node: argument)
            case "set", "typeinto":
                // Split on the FIRST '=' only: values legitimately contain more.
                guard let equals = argument.firstIndex(of: "=") else {
                    throw LoupeError.failed("step '\(raw)' needs field=value")
                }
                // The selector is not expanded — an element's label can genuinely be
                // something like "$3.94".
                let node = String(argument[argument.startIndex..<equals])
                let value = try EnvironmentInterpolation.expand(String(argument[argument.index(after: equals)...]))
                return kind == "typeinto" ? .typeInto(node: node, text: value) : .setValue(node: node, value: value)
            case "scrollto", "reveal": return .scrollTo(node: argument)
            // `rightclick:` names an element, so it means the menu that element
            // offers, not a pointer — the real click is `cursorrightclick:x,y`.
            case "showmenu", "rightclick": return .showMenu(node: argument)
            case "doubletap", "doubleclick": return .doubleTap(node: argument)
            // `longpress:Row@2` holds for two seconds; without `@seconds`, one.
            case "longpress":
                let (node, duration) = splitSeconds(argument, default: 1)
                guard isValidLongPress(duration) else {
                    throw LoupeError.failed(
                        "step '\(raw)' needs a duration above 0 and at most "
                            + "\(Int(maximumLongPressDuration)) seconds, e.g. longpress:Row@2")
                }
                return .longPress(node: node, duration: duration)
            default: return nil
        }
    }

    /// Steps for a field `press` cannot reach: `focus:Password` gives it keyboard
    /// focus from the background, so a `type:` after it lands there, and
    /// `confirm:Password` is its Return.
    private static func fieldStep(kind: String, argument: String) -> UIAction? {
        switch kind {
            case "focus": return .focus(node: argument)
            case "confirm": return .confirm(node: argument)
            default: return nil
        }
    }

    /// Synthetic input: aimed at a point, or at whatever currently has focus.
    private static func inputStep(kind: String, argument: String, raw: String) throws -> UIAction? {
        switch kind {
            case "click", "cursorclick":
                let (point, space) = try clickPoint(argument: argument, raw: raw)
                return .click(x: point.x, y: point.y, space: space, viaCursor: kind == "cursorclick")
            case "cursorrightclick":
                let (point, space) = try clickPoint(argument: argument, raw: raw)
                return .cursorRightClick(x: point.x, y: point.y, space: space)
            case "cursordoubleclick":
                let (point, space) = try clickPoint(argument: argument, raw: raw)
                return .cursorDoubleClick(x: point.x, y: point.y, space: space)
            case "type": return .type(try EnvironmentInterpolation.expand(argument))
            case "key": return .key(argument)
            case "scroll":
                let parts = argument.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
                guard let (dx, dy) = numberPair(String(parts[0])) else {
                    throw LoupeError.failed(
                        "step '\(raw)' needs two numbers: dx,dy or dx,dy@element, e.g. scroll:0,-400")
                }
                return .scroll(dx: dx, dy: dy, node: parts.count == 2 ? String(parts[1]) : nil)
            default: return nil
        }
    }

    /// `click:120,340` is window points; `click:px:240,680`, `click:n:0.35,0.62`
    /// and `click:screen:1500,900` name another space explicitly.
    private static func clickPoint(
        argument: String, raw: String
    ) throws -> (point: CGPoint, space: CoordinateSpace) {
        var space = CoordinateSpace.windowPoints
        var coordinates = argument
        if let colon = argument.firstIndex(of: ":"),
            let named = CoordinateSpace.parse(String(argument[argument.startIndex..<colon])) {
            space = named
            coordinates = String(argument[argument.index(after: colon)...])
        }
        guard let (x, y) = numberPair(coordinates) else {
            throw LoupeError.failed(
                "step '\(raw)' needs two numbers: x,y (window points), screen:x,y (screen points), "
                    + "px:x,y (window pixels) or n:x,y (fractions, 0 to 1)")
        }
        if space == .normalized, [x, y].contains(where: { $0 < 0 || $0 > 1 }) {
            throw LoupeError.failed(
                "step '\(raw)' uses normalized coordinates, which must be between 0 and 1")
        }
        return (CGPoint(x: x, y: y), space)
    }

    /// Exactly two comma-separated finite numbers, or nil. A part that is not a
    /// number fails the pair: skipping it would read `1,x,2` as the point 1,2.
    private static func numberPair(_ text: String) -> (Double, Double)? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }.filter(\.isFinite)
        guard parts.count == 2, numbers.count == 2 else { return nil }
        return (numbers[0], numbers[1])
    }

    /// Steps aimed at the target as a whole rather than at anything inside it.
    private static func targetStep(kind: String, argument: String) throws -> UIAction? {
        switch kind {
            case "open", "navigate":
                return .navigate(try EnvironmentInterpolation.expand(argument))
            // The step may be carried out in another process, in another directory.
            case "launch": return .launch(Target.absoluteLocator(argument))
            case "terminate": return .terminate(Target.absoluteLocator(argument))
            // JavaScript is left alone: `$` is a variable name in half the web, and
            // `{}` is everywhere in it.
            case "eval": return .evaluate(argument)
            default: return nil
        }
    }

    /// Waiting, either on pixels (`wait:2`) or on elements (`await:`, `gone:`).
    private static func waitStep(kind: String, argument: String, raw: String) throws -> UIAction? {
        switch kind {
            case "wait": return .settle(timeout: Double(argument) ?? 3)
            // `await:Save` waits for it to be there and usable; `gone:Loading` waits
            // for it to vanish; `await:A|B` returns as soon as either shows up;
            // `await:Dashboard|!Invalid password` also fails fast on the error
            // instead of burning the whole timeout; `await:Save@30` overrides the
            // default timeout.
            case "await", "gone":
                let (body, timeout) = splitTimeout(argument)
                let (nodes, failures) = splitSelectors(body)
                guard !nodes.isEmpty || !failures.isEmpty else {
                    throw LoupeError.failed(
                        "step '\(raw)' needs something to wait for, e.g. await:Sign In")
                }
                return .waitFor(
                    nodes: nodes, failIf: failures, gone: kind == "gone", timeout: timeout)
            default: return nil
        }
    }

    /// Peel the optional trailing `@seconds` off an `await`/`gone` argument.
    ///
    /// Only a trailing `@` followed by a number counts, so an email address or a
    /// handle in the selector itself stays part of the selector.
    private static func splitTimeout(_ argument: String) -> (body: String, timeout: Double) {
        splitSeconds(argument, default: 10)
    }

    /// Peel an optional trailing `@seconds` off an argument, the same way for
    /// every step that takes one.
    private static func splitSeconds(_ argument: String, default fallback: Double) -> (String, Double) {
        guard let atSign = argument.lastIndex(of: "@"),
            let seconds = Double(argument[argument.index(after: atSign)...])
        else { return (argument, fallback) }
        return (String(argument[argument.startIndex..<atSign]), seconds)
    }

    /// Split `A|B|!Error` into what to wait for and what means "stop, this failed".
    private static func splitSelectors(_ body: String) -> (nodes: [String], failures: [String]) {
        var nodes: [String] = []
        var failures: [String] = []
        for part in body.split(separator: "|", omittingEmptySubsequences: true) {
            let candidate = part.trimmingCharacters(in: .whitespaces)
            guard !candidate.isEmpty else { continue }
            if candidate.hasPrefix("!") {
                failures.append(String(candidate.dropFirst()))
            } else {
                nodes.append(candidate)
            }
        }
        return (nodes, failures)
    }
}

extension UIAction {
    /// The longest hold a long press may ask for, in seconds.
    ///
    /// The simulator runner holds the touch before it answers, and the host
    /// gives a `/act` request 120 s. A longer hold would fail the step while the
    /// runner kept the touch down, still busy when the next request arrived.
    public static let maximumLongPressDuration: Double = 60

    /// Above zero and no longer than ``maximumLongPressDuration``.
    public static func isValidLongPress(_ duration: Double) -> Bool {
        duration.isFinite && duration > 0 && duration <= maximumLongPressDuration
    }
}

extension UIAction {
    /// The `kind:argument` spelling ``parse(step:)`` reads back, so an ordered
    /// list of actions can travel as text — to a host, say — and come back in
    /// the same order. Values are already expanded; what is written is what runs.
    public var step: String {
        switch self {
            case .press(let node): return "press:\(node)"
            case .setValue(let node, let value): return "set:\(node)=\(value)"
            case .scrollTo(let node): return "reveal:\(node)"
            case .click(let x, let y, let space, let viaCursor):
                return "\(viaCursor ? "cursorclick" : "click"):\(space.stepPrefix)\(x),\(y)"
            case .showMenu(let node): return "showmenu:\(node)"
            case .cursorRightClick(let x, let y, let space):
                return "cursorrightclick:\(space.stepPrefix)\(x),\(y)"
            case .doubleTap(let node): return "doubletap:\(node)"
            case .longPress(let node, let duration): return "longpress:\(node)@\(duration)"
            case .cursorDoubleClick(let x, let y, let space):
                return "cursordoubleclick:\(space.stepPrefix)\(x),\(y)"
            case .type(let text): return "type:\(text)"
            // The text form has no slot for the native token. Live-session
            // encoding carries it; this spelling addresses the latest describe.
            case .typeInto(let node, let text, _): return "typeinto:\(node)=\(text)"
            case .focus(let node): return "focus:\(node)"
            case .confirm(let node): return "confirm:\(node)"
            case .key(let key): return "key:\(key)"
            case .scroll(let dx, let dy, let node):
                return "scroll:\(dx),\(dy)" + (node.map { "@\($0)" } ?? "")
            case .navigate(let url): return "open:\(url)"
            case .evaluate(let script): return "eval:\(script)"
            case .launch(let app): return "launch:\(app)"
            case .terminate(let app): return "terminate:\(app)"
            case .settle(let timeout): return "wait:\(timeout)"
            case .waitFor(let nodes, let failIf, let gone, let timeout):
                let selectors = (nodes + failIf.map { "!\($0)" }).joined(separator: "|")
                return "\(gone ? "gone" : "await"):\(selectors)@\(timeout)"
        }
    }
}

extension CoordinateSpace {
    /// What a `click:` step writes before the numbers to name this space.
    public var stepPrefix: String {
        switch self {
            case .windowPoints: return ""
            case .screenPoints: return "screen:"
            case .windowPixels: return "px:"
            case .normalized: return "n:"
        }
    }
}
