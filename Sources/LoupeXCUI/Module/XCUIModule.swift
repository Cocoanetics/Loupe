import Foundation
import LoupeKit
import SwiftScriptInterpreter

/// The XCUITest API, backed by Loupe's drivers.
///
/// Registered under the import name `XCUIAutomation`, which is the whole trick:
/// `registerOnImport` keys on the import name as a plain string and never
/// resolves a real module, so one unmodified file gets Apple's framework when it
/// is compiled into a UI-test target and this when it is interpreted. There is
/// no shim to opt into and no conditional import — the source is the same
/// source.
///
/// What it is not: an emulator of `testmanagerd`. XCUI's real implementation
/// throws "Device is not configured for UI testing" the moment it is
/// constructed outside a UI-test bundle, so nothing here can be Apple's code.
/// It is a faithful *surface* over an accessibility tree, which means some of
/// the API cannot be honoured — see ``XCUIModule/divergences``.
public struct XCUIModule: BuiltinModule {

    public let name = "LoupeXCUI"
    let session: XCUISession
    /// Where a bare `XCUIApplication()` with no argument points.
    let defaultTarget: Target?

    public init(session: XCUISession, defaultTarget: Target? = nil) {
        self.session = session
        self.defaultTarget = defaultTarget
    }

    public func register(into interpreter: Interpreter) {
        registerKeyModifierFlags(into: interpreter)
        registerApplication(into: interpreter)
        registerQueryProviders(into: interpreter)
        registerQuery(into: interpreter)
        registerElement(into: interpreter)
        registerSupport(into: interpreter)
        registerEvidence(into: interpreter)
    }

    /// The receivers that are query providers in XCUI: an application is an
    /// element, an element is a provider, and so is a query.
    static let providerTypes = ["XCUIApplication", "XCUIElement", "XCUIElementQuery"]

    /// Every place this surface knowingly departs from Apple's, so the list
    /// lives in one place rather than scattered across doc comments.
    public static let divergences: [String] = [
        "tap() and click() are the same verb — an accessibility tree has one notion of activation.",
        """
        Activation goes through AX, so the app is never brought forward and \
        nothing moves on screen.
        """,
        """
        launch() attaches to a running app rather than starting a fresh one, \
        unless launchEnvironment or launchArguments are set: then a simulator \
        restarts the app with them, a Mac refuses an app that is already running, \
        and pages and sessions refuse them. activate() never restarts a running \
        app; one that is not running is started with them. On a Mac, an app given \
        by path is the copy running from there, in every step; while only another \
        copy of it is running, launch() and activate() refuse, with launch \
        options or without: quit that copy with terminate(), or name it.
        """,
        """
        The keyed subscript also accepts a substring of the label, ranked below \
        every exact match, because SwiftUI merges a row's texts into one element. \
        A very short key can therefore match something XCUI would not.
        """,
        """
        waitForExistence(timeout:) gains an orFailure: argument, so a login can \
        fail on the error label instead of burning the timeout.
        """,
        """
        typeText(_:) on macOS focuses an unfocused field itself, with AXFocused \
        as Tab would — so its existing text is selected and the typing replaces \
        it — and presses it only when that does not move focus. Focus is verified \
        before the first character; a field that will not take it raises, and \
        nothing is written through AXValue instead.
        """,
        """
        rightClick() opens a context menu with AXShowMenu, on macOS only, and \
        raises naming cursorRightClick() — a real, visible secondary click — when \
        the element does not offer it. app.menuItems finds the open menu's items \
        before the menu bar's.
        """,
        """
        doubleTap() and press(forDuration:) work on the simulator, through its \
        UI-test runner. On macOS doubleTap() raises naming cursorDoubleClick() — \
        a real, visible double click — and press(forDuration:) raises.
        """,
        """
        Element type queries that only exist on iOS (keyboards, pickerWheels, \
        statusBars) report why they cannot be satisfied rather than silently \
        matching nothing.
        """,
        """
        isSelected reports focus, and isHittable reports having a non-empty \
        frame; XCUI computes both from a real hit test.
        """,
        """
        XCUIElement.frame is a CGRect-shaped value with minX/minY/width/height, \
        not a real CGRect.
        """,
        """
        typeKey(_:modifierFlags:) supports command, shift, option/alternate, control and function \
        as single flags, qualified constants or flat arrays, plus Loupe-only modifier strings. \
        Web targets reject function; simulator targets reject all nonempty modifiers. \
        Live sessions use the modifier limits of their underlying target. \
        Caps Lock/alphaShift, raw-value construction and general OptionSet algebra are unsupported.
        """
    ]
}

// MARK: - Query providers

extension XCUIModule {

    /// `app.buttons`, `element.staticTexts`, `query.cells` — 80-odd properties
    /// across three receiver types, all the same shape.
    ///
    /// Registered from the table rather than written out, because the only thing
    /// that varies is which roles satisfy them, and a hand-written copy of each
    /// would be 240 near-identical closures waiting to drift.
    fileprivate func registerQueryProviders(into interpreter: Interpreter) {
        for type in ElementType.all {
            for receiver in Self.providerTypes {
                interpreter.bridges["var \(receiver).\(type.query)"] = .computed { value in
                    let query = try Boxing.query(value, "\(receiver).\(type.query)")
                    return Boxing.value(query.queryingType(type))
                }
            }
        }
    }
}
