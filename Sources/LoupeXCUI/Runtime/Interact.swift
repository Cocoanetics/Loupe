import Foundation
import LoupeKit

extension ElementBox {

    /// `tap()` and `click()` — one verb underneath.
    ///
    /// XCUI splits these by platform, which forces the same flow to be written
    /// twice behind `#if os(…)`. Both spellings are accepted here and both mean
    /// "activate this element", because on an accessibility tree that is the
    /// only thing either one can mean. It also has the property XCUI's version
    /// does not: nothing moves on screen and the app never has to come forward.
    func activate() async throws -> ActionResult {
        let node = try await resolve()
        return try await run(.press(node: node.id))
    }

    /// XCUI types into the element, which implies focusing it first.
    func typeText(_ text: String) async throws -> ActionResult {
        let node = try await resolve()
        if try LiveSession.underlyingTarget(of: app.target).surface == .mac {
            try await verifyKeyboardFocus(on: node)
            // AXValue writes can bypass SwiftUI bindings. A typing failure must
            // stay a failure, even when setting the displayed value would work.
            // The token is from the first resolution. The check above re-describes,
            // which rebuilds the path cache, so delivery must not look the field
            // up by path alone.
            return try await run(
                .typeInto(node: node.id, text: text, nativeIdentity: node.nativeIdentity))
        }
        if !node.focused {
            // Focus by pressing. Plenty of text fields do not advertise AXPress,
            // so a failure here is expected rather than exceptional.
            _ = try? await run(.press(node: node.id))
        }
        do {
            return try await run(.type(text))
        } catch {
            // Nothing had focus and the field would not take a press. Setting
            // the value directly is the only route left, and it is the right one
            // often enough to be worth trying before giving up — except on
            // secure fields, where macOS refuses it outright.
            let existing = node.value ?? ""
            guard !(node.rawRole ?? "").localizedCaseInsensitiveContains("Secure") else {
                throw LoupeError.failed(
                    "could not type into \(description): it took neither focus nor a value. "
                        + "Secure fields must be focused first — click the field, or press Tab to it.")
            }
            return try await run(.setValue(node: node.id, value: existing + text))
        }
    }

    private func verifyKeyboardFocus(on node: UINode) async throws {
        do {
            if !node.focused {
                _ = try await run(.press(node: node.id))
            }
            // A successful press may act through an ancestor or do nothing.
            // Re-read even an already-focused field. This describe rebuilds the
            // path cache, and another focused field can share the path,
            // identifier, and role. Delivery keeps the first resolution's
            // native object and compares that with keyboard focus.
            let current = try await resolve()
            guard current.id == node.id, current.identifier == node.identifier,
                current.role == node.role, current.rawRole == node.rawRole,
                current.focused else {
                throw LoupeError.failed("the resolved field changed or does not have keyboard focus")
            }
        } catch {
            throw LoupeError.failed(
                "could not verify keyboard focus on \(description) (\(node.id)) in \(app.target). "
                    + "No text was sent. Focus this field first — click it or press Tab to it — "
                    + "then retry typeText. \(error.localizedDescription)")
        }
    }

    /// Replace the value outright.
    ///
    /// Not XCUI — there the idiom is select-all then type. Direct assignment is
    /// both faster and more reliable on an accessibility tree, so it is exposed
    /// rather than emulated. macOS refuses it on secure text fields; the error
    /// says so.
    func setText(_ text: String) async throws -> ActionResult {
        let node = try await resolve()
        return try await run(.setValue(node: node.id, value: text))
    }

    /// Ask the app to bring the element into view.
    ///
    /// XCUI scrolls implicitly before interacting and offers no way to say
    /// "just reveal this". Loupe has one, and it beats guessing a scroll
    /// distance — `AXScrollToVisible` is what VoiceOver uses to follow focus,
    /// and it does the right thing inside nested scrollers.
    func scrollToVisible() async throws -> ActionResult {
        let node = try await resolve()
        return try await run(.scrollTo(node: node.id))
    }

    func swipe(dx: Double, dy: Double) async throws -> ActionResult {
        let node = try await resolve()
        let surface = try LiveSession.underlyingTarget(of: app.target).surface
        return try await run(.scroll(dx: dx, dy: dy, node: surface == .sim ? node.id : nil))
    }

    /// A real cursor click at the element's centre, for the rare control that
    /// AX will not activate.
    func cursorClick() async throws -> ActionResult {
        let node = try await resolve()
        guard let frame = node.frame, !frame.isEmpty else {
            throw LoupeError.failed("\(description) has no frame to click")
        }
        // Mac and simulator frames are screen points; web frames are viewport-relative.
        let space: CoordinateSpace = [.mac, .sim].contains(app.target.surface) ? .screenPoints : .windowPoints
        return try await run(
            .click(x: frame.centerX, y: frame.centerY, space: space, viaCursor: true))
    }

    /// XCUI's `rightClick()`: open the element's context menu with `AXShowMenu`,
    /// so the pointer never moves. The open menu's items are then reachable
    /// through `app.menuItems`.
    ///
    /// An element that does not advertise `AXShowMenu` is refused rather than
    /// clicked for real: a visible secondary click is the caller's choice, and
    /// `cursorRightClick()` is how they make it.
    func rightClick() async throws -> ActionResult {
        let node = try await resolve()
        try requireContextMenuSurface("rightClick()")
        guard node.actions.contains("AXShowMenu") else {
            let offered = node.actions.isEmpty ? "no actions" : node.actions.joined(separator: ", ")
            throw LoupeError.unsupported(
                "\(description) does not advertise AXShowMenu (it offers \(offered)), so rightClick() "
                    + "cannot open its context menu without moving the pointer. Use cursorRightClick() "
                    + "for a real secondary click at its centre — visible to the user, and it needs "
                    + "the window unobscured — or right-click a parent or child element.")
        }
        return try await run(.showMenu(node: node.id))
    }

    /// A real secondary click at the element's centre, for the element whose
    /// context menu `AXShowMenu` cannot open.
    func cursorRightClick() async throws -> ActionResult {
        let node = try await resolve()
        try requireContextMenuSurface("cursorRightClick()")
        guard let frame = node.frame, !frame.isEmpty else {
            throw LoupeError.failed("\(description) has no frame to right-click")
        }
        return try await run(
            .cursorRightClick(x: frame.centerX, y: frame.centerY, space: .screenPoints))
    }

    /// XCUI's `doubleTap()` and `doubleClick()`: a double tap through the
    /// simulator's UI-test runner.
    ///
    /// On macOS there is no accessibility action for a double click, and a real
    /// one is visible to the user, so it is refused in favour of the opt-in
    /// `cursorDoubleClick()` rather than sent behind the caller's back.
    func doubleTap(_ name: String) async throws -> ActionResult {
        let node = try await resolve()
        switch try LiveSession.underlyingTarget(of: app.target).surface {
            case .sim, .live:
                // A session's own driver decides for itself.
                return try await run(.doubleTap(node: node.id))
            case .mac:
                throw LoupeError.unsupported(
                    "\(name) on \(description) cannot be expressed as an accessibility action on macOS. "
                        + "Use cursorDoubleClick() for a real double click at its centre — visible to "
                        + "the user, and it needs the window unobscured.")
            case .web:
                throw LoupeError.unsupported(
                    "\(name) is not synthesized on web pages. A page's own `dblclick` handler can be "
                        + "reached with `loupe act --eval`, dispatching a MouseEvent('dblclick') on the "
                        + "element.")
        }
    }

    /// XCUI's `press(forDuration:)`: touch and hold, through the simulator's
    /// UI-test runner. This is how iOS opens a context menu.
    func press(forDuration duration: Double) async throws -> ActionResult {
        let node = try await resolve()
        guard UIAction.isValidLongPress(duration) else {
            throw LoupeError.failed(
                "press(forDuration:) needs a duration above 0 and at most "
                    + "\(Int(UIAction.maximumLongPressDuration)) seconds, got \(duration)")
        }
        switch try LiveSession.underlyingTarget(of: app.target).surface {
            case .sim, .live:
                return try await run(.longPress(node: node.id, duration: duration))
            case .mac:
                throw LoupeError.unsupported(
                    "press(forDuration:) has no meaning on macOS: there is no accessibility action for a "
                        + "timed press. For a context menu use rightClick().")
            case .web:
                throw LoupeError.unsupported("press(forDuration:) is not synthesized on web pages.")
        }
    }

    /// A real double click at the element's centre — the macOS answer to
    /// `doubleTap()`, opt-in because the user sees it.
    func cursorDoubleClick() async throws -> ActionResult {
        let node = try await resolve()
        switch try LiveSession.underlyingTarget(of: app.target).surface {
            case .mac, .live:
                break
            case .sim:
                throw LoupeError.unsupported(
                    "cursorDoubleClick() is a macOS pointer action. On a simulator use doubleTap().")
            case .web:
                throw LoupeError.unsupported(
                    "cursorDoubleClick() is a macOS pointer action. A page's own `dblclick` handler can "
                        + "be reached with `loupe act --eval`.")
        }
        guard let frame = node.frame, !frame.isEmpty else {
            throw LoupeError.failed("\(description) has no frame to double-click")
        }
        return try await run(
            .cursorDoubleClick(x: frame.centerX, y: frame.centerY, space: .screenPoints))
    }

    /// Context menus exist on macOS only; say what to do elsewhere before the
    /// driver refuses with a step-shaped message.
    private func requireContextMenuSurface(_ name: String) throws {
        switch try LiveSession.underlyingTarget(of: app.target).surface {
            case .mac, .live:
                // A session's own driver decides for itself.
                return
            case .sim:
                throw LoupeError.unsupported(
                    "\(name) opens macOS context menus only. On iOS a context menu opens with a long "
                        + "press: use press(forDuration: 1) on the element.")
            case .web:
                throw LoupeError.unsupported(
                    "\(name) opens macOS context menus only. A page's own `contextmenu` handler can be "
                        + "reached with `loupe act --eval`, dispatching a MouseEvent('contextmenu') on "
                        + "the element.")
        }
    }

    func screenshot() async throws -> Data {
        let node = try await resolve()
        let driver = try await app.driver()
        let capture = try await driver.capture(CaptureOptions(region: node.frame))
        return capture.png
    }

    private func run(_ action: UIAction) async throws -> ActionResult {
        try await Loupe.perform(action, on: try await app.driver())
    }
}

extension AppBox {

    /// What `launch()` should actually start: the explicit bundle id when there
    /// is one, otherwise the target's own locator (which on `mac:` *is* the app).
    var launchIdentifier: String? {
        if let bundleID { return bundleID }
        return target.surface == .sim ? nil : target.locator
    }

    /// XCUI launches a fresh copy of the app under test. Loupe attaches to
    /// whatever is running, which is a real difference and worth being honest
    /// about: `launch()` here means "make sure it is running and reachable".
    ///
    /// `launchEnvironment` and `launchArguments` only reach a process Loupe
    /// starts itself, so with either set the driver has to start a new one
    /// with them: a simulator restarts the app, a Mac refuses one that is
    /// already running. A driver or surface that cannot deliver them throws
    /// rather than reporting a launch the options never reached.
    func launch() async throws -> ActionResult {
        let result = try await start(.launch)
        didLaunch = true
        return result
    }

    /// XCUI's `activate()` brings a running app forward and never restarts
    /// it; only an app that is not running yet is launched, options and all.
    ///
    /// An app this script launched is running by definition, and a Mac can
    /// say whether one is. A simulator cannot without the bridge, so there an
    /// app the script did not launch goes through `launch()` and its options.
    /// Without options there is nothing to deliver, so it is always activated.
    func activate() async throws -> ActionResult {
        var running = didLaunch || !hasLaunchOptions
        if !running, target.surface == .mac {
            running = try await state() != "notRunning"
        }
        let result = try await start(running ? .activate : .launch)
        didLaunch = true
        return result
    }

    private enum Start { case launch, activate }

    private var hasLaunchOptions: Bool { !launchEnvironment.isEmpty || !launchArguments.isEmpty }

    private func start(_ mode: Start) async throws -> ActionResult {
        let driver = try await driver()
        let options = mode == .launch && hasLaunchOptions
        switch target.surface {
            case .mac, .sim:
                // On a simulator the target names the device, so the app has to
                // come from the bundle id; launching the locator would try to
                // open an app called "booted".
                guard let identifier = launchIdentifier else {
                    throw LoupeError.failed(
                        "\(target) names a device, not an app — say which app to launch with "
                            + "XCUIApplication(bundleIdentifier: \"com.example.App\")")
                }
                let launcher = driver as? any AppLaunchingDriver
                // A plain `.launch` restarts the app on a simulator with a
                // bridge, which is exactly what activate must not do.
                if mode == .activate, let launcher { return try await launcher.activate(identifier) }
                guard options else { return try await Loupe.perform(.launch(identifier), on: driver) }
                guard let launcher else {
                    throw Self.optionsUnsupported(target, "cannot start \(identifier) with them")
                }
                return try await launcher.launch(
                    identifier, arguments: launchArguments, environment: launchEnvironment)
            case .web:
                if options { throw Self.optionsUnsupported(target, "is a page, not a process") }
                // The driver loaded the page when it was prepared; re-navigating
                // makes `launch()` mean the same thing it does elsewhere — start
                // from the top.
                return try await Loupe.perform(.navigate(target.locator), on: driver)
            case .live:
                if options {
                    throw Self.optionsUnsupported(target, "attaches to a session that is already running")
                }
                return ActionResult(message: "attached to session \(target.locator)")
        }
    }

    private static func optionsUnsupported(_ target: Target, _ reason: String) -> LoupeError {
        LoupeError.unsupported(
            "launchEnvironment/launchArguments were set, but \(target) \(reason). "
                + "Drop them, or launch it yourself.")
    }

    func terminate() async throws -> ActionResult {
        let driver = try await driver()
        didLaunch = false
        guard target.surface == .mac || target.surface == .sim else {
            throw LoupeError.unsupported(
                "terminate() applies to mac: and sim: targets, not \(target.surface.rawValue):")
        }
        guard let identifier = launchIdentifier else {
            throw LoupeError.failed("\(target) names a device, not an app — nothing to terminate")
        }
        return try await Loupe.perform(.terminate(identifier), on: driver)
    }

    func open(_ url: String) async throws -> ActionResult {
        try await Loupe.perform(.navigate(url), on: try await driver())
    }

    func typeKey(_ key: String) async throws -> ActionResult {
        try await Loupe.perform(.key(key), on: try await driver())
    }

    func typeText(_ text: String) async throws -> ActionResult {
        try await Loupe.perform(.type(text), on: try await driver())
    }

    func screenshot() async throws -> Data {
        try await driver().capture(.default).png
    }

    /// `app.state` — XCUI reports five states; three of them are distinguishable
    /// here.
    ///
    /// Deliberately does not answer from whether `describe` succeeds: an app
    /// that is running perfectly well but has no window open cannot be
    /// described, and reporting that as `notRunning` would be a lie the script
    /// then acts on. The process table is the authority on whether it is
    /// running; the window list only decides foreground from background.
    func state() async throws -> String {
        guard target.surface == .mac else {
            // A page or a session is reachable exactly when its driver is.
            let reachable = (try? await driver().describe(DescribeOptions(maxDepth: 1))) != nil
            return reachable ? "runningForeground" : "notRunning"
        }
        // The system's own Accessibility timeout, not the listing's short one: an
        // app busy right after launch must not read as one with no windows.
        let inventory = try await Inventory.collect(simulators: false, accessibilityTimeout: 0)
        let locator = target.locator
        guard
            let app = inventory.apps.first(where: {
                $0.bundleID?.caseInsensitiveCompare(locator) == .orderedSame
                    || $0.name.caseInsensitiveCompare(locator) == .orderedSame
            })
        else { return "notRunning" }
        // Windows still unknown: whether it is the active app is the next best answer.
        if app.windowsError != nil { return app.active ? "runningForeground" : "runningBackground" }
        return app.windows.isEmpty ? "runningBackground" : "runningForeground"
    }
}
