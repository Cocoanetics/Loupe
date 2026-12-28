import Foundation
import LoupeCore

/// The host side of the simulator bridge.
///
/// `simctl` has no notion of an element, and the accessibility Simulator.app
/// forwards to macOS is flattened and lossy — a tab bar arrives as a childless
/// group, so the five buttons a script wants are simply not there. The only
/// complete view of a running iOS app is XCUITest's, and XCUITest exists only
/// inside a UI-test process. So Loupe ships one, installs it on the device, and
/// talks to it over loopback.
///
/// Two properties make this cheap enough to be the default rather than a
/// last resort: a UI-test bundle needs no test host, so a single prebuilt
/// runner can drive any installed app on its device; the normal session starts
/// directly, with an `xcodebuild` fallback on iPad. It also keeps
/// working when the Mac's screen is locked, which neither accessibility route
/// does.
/// Finite native window audits own a separate, exclusive session on a dedicated
/// device. Never run testServe alongside them; see Docs/simulator-audits.md.
public struct Bridge: Sendable {

    /// Where the built runner and the per-device registry live.
    static var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".loupe/bridge")
    }

    static let bundleID = "com.cocoanetics.loupe.bridge.uitests.xctrunner"

    /// One live bridge, as recorded on disk so separate `loupe` invocations
    /// reuse it rather than each paying the start-up cost.
    struct Descriptor: Codable, Sendable {
        var udid: String
        var port: UInt16
        var token: String
        var startedAt: Date
        /// The app this device is being driven against.
        ///
        /// Recorded rather than detected: every `loupe` invocation is its own
        /// process, and there is no reliable public way to ask a simulator which
        /// app is frontmost — `launchctl list` reports running processes in
        /// arbitrary order, so a backgrounded app can easily win. Answering
        /// `describe` with the wrong app's tree is silently wrong, which is worse
        /// than any error, so the app Loupe launched is remembered instead.
        var app: String?
        /// Whether this device needs the xcodebuild start path.
        ///
        /// Recorded because the fast path fails *slowly*: on an iPad simulator
        /// the runner launches, XCTest connects, and the test simply never runs,
        /// so the only signal is a twenty-second silence. Paying that once per
        /// device is tolerable; paying it every session is not.
        var needsXcodebuild: Bool?
        /// Optional so descriptors from older versions retain their app selection.
        var runnerRevision: String?
    }

    let udid: String
    let port: UInt16
    let token: String
    var session: URLSession = .shared
    /// Immutable host observation; never used by the runner as ownership evidence.
    var selectedDisplay: Data?

    @TaskLocal static var observationDeadline: Date?

    // MARK: - Talking to it

    func send(
        _ path: String, body: [String: Any] = [:], timeout: TimeInterval = 60
    ) async throws -> [String: Any] {
        try Task.checkCancellation()
        let timeout = min(timeout, Self.observationDeadline?.timeIntervalSinceNow ?? timeout)
        guard timeout > 0 else { throw LoupeError.timeout("simulator observation deadline expired") }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(token, forHTTPHeaderField: "x-loupe-token")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var contextualBody = body
        if let selectedDisplay {
            contextualBody["selectedDisplay"] = try JSONSerialization.jsonObject(with: selectedDisplay)
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: contextualBody)

        let (data, status) = try await response(for: request, within: timeout)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LoupeError.failed("bridge returned something that is not JSON")
        }
        if status != 200 {
            throw LoupeError.failed(
                "bridge: \(object["error"] as? String ?? "HTTP \(status)")")
        }
        return object
    }

    /// URLRequest's timeout is an inactivity limit. This adds an absolute deadline,
    /// including cancellation of a stalled request when the polling budget expires.
    private func response(for request: URLRequest, within timeout: TimeInterval) async throws -> (Data, Int) {
        try await withThrowingTaskGroup(of: (Data, Int).self) { group in
            group.addTask {
                let (data, response) = try await session.data(for: request)
                return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(timeout))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    func health(timeout: TimeInterval = 5) async throws -> Health {
        let reply = try await send("/health", timeout: timeout)
        return try JSONDecoder().decode(Health.self, from: JSONSerialization.data(withJSONObject: reply))
    }

    func select(bundleID: String) async throws {
        _ = try await send("/select", body: ["bundleID": bundleID])
    }

    /// Point the bridge at an app. `restart` distinguishes XCUI's `launch()`
    /// from `activate()`: one relaunches, the other attaches to what is already
    /// running, which is what a script inspecting a set-up state wants.
    @discardableResult
    func attach(
        bundleID: String, restart: Bool,
        environment: [String: String] = [:], arguments: [String] = []
    ) async throws -> Bool {
        var body: [String: Any] = ["bundleID": bundleID]
        if !environment.isEmpty { body["environment"] = environment }
        if !arguments.isEmpty { body["arguments"] = arguments }
        let reply = try await send(restart ? "/launch" : "/activate", body: body, timeout: 90)
        return reply["ok"] as? Bool ?? false
    }

    /// Poll until the bridge answers, or give up.
    func answers(within seconds: TimeInterval) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if (try? await health()) != nil { return true }
            try await Task.sleep(for: .milliseconds(400))
        }
        return false
    }

    func terminate() async throws {
        _ = try await send("/terminate")
    }

    func describe() async throws -> [UINode] {
        try await contextualDescription().roots
    }

    struct Description {
        let roots: [UINode]
        let context: SimulatorGeometry.DisplayContext
    }

    func contextualDescription() async throws -> Description {
        let reply = try await send("/describe", timeout: 90)
        let context = try Self.displayContext(from: reply)
        guard let roots = reply["roots"] as? [[String: Any]] else { return Description(roots: [], context: context) }
        return Description(roots: roots.compactMap(Self.node(from:)), context: context)
    }

    static func displayContext(from reply: [String: Any]) throws -> SimulatorGeometry.DisplayContext {
        guard let raw = reply["displayContext"] as? [String: Any],
              let context = try? JSONDecoder().decode(SimulatorGeometry.DisplayContext.self,
                from: JSONSerialization.data(withJSONObject: raw)) else {
            throw LoupeError.failed("missing display context; capture and describe again with a v3 runner")
        }
        try context.requireSupportedInput()
        return context
    }

    /// Send one action and return what the runner said it did.
    @discardableResult
    func perform(kind: String, extra: [String: Any] = [:]) async throws -> String {
        var body: [String: Any] = ["kind": kind]
        body.merge(extra) { _, new in new }
        let reply = try await send("/act", body: body, timeout: 120)
        return reply["message"] as? String ?? "ok"
    }

    func quit() async {
        _ = try? await send("/quit", timeout: 3)
    }

    // MARK: - Decoding

    /// The runner speaks `UINode`'s shape directly, so this is a plain read
    /// rather than a translation — the element-type mapping happens on the
    /// device, where the real XCUI types are.
    private static func node(from raw: [String: Any]) -> UINode? {
        guard let id = raw["id"] as? String, let role = raw["role"] as? String else { return nil }
        var frame: Frame?
        if let box = raw["frame"] as? [String: Double], (box["width"] ?? 0) > 0 {
            frame = Frame(
                x: box["x"] ?? 0, y: box["y"] ?? 0,
                width: box["width"] ?? 0, height: box["height"] ?? 0)
        }
        return UINode(
            id: id,
            role: role,
            rawRole: (raw["rawRole"] as? String).map(elementTypeName(for:)),
            label: raw["label"] as? String,
            value: raw["value"] as? String,
            identifier: raw["identifier"] as? String,
            frame: frame,
            enabled: raw["enabled"] as? Bool ?? true,
            focused: raw["focused"] as? Bool ?? false,
            actions: raw["actions"] as? [String] ?? [],
            children: (raw["children"] as? [[String: Any]] ?? []).compactMap(node(from:)))
    }

    /// XCUI's element-type case names, indexed by `XCUIElement.ElementType.rawValue`.
    /// Must match the bridge's `Tree.name(for:)`.
    static let elementTypeNames: [String] = [
        "any", "other", "application", "group", "window", "sheet", "drawer", "alert", "dialog",
        "button", "radioButton", "radioGroup", "checkBox", "disclosureTriangle", "popUpButton",
        "comboBox", "menuButton", "toolbarButton", "popover", "keyboard", "key", "navigationBar",
        "tabBar", "tabGroup", "toolbar", "statusBar", "table", "tableRow", "tableColumn",
        "outline", "outlineRow", "browser", "collectionView", "slider", "pageIndicator",
        "progressIndicator", "activityIndicator", "segmentedControl", "picker", "pickerWheel",
        "switch", "toggle", "link", "image", "icon", "searchField", "scrollView", "scrollBar",
        "staticText", "textField", "secureTextField", "datePicker", "textView", "menu", "menuItem",
        "menuBar", "menuBarItem", "map", "webView", "incrementArrow", "decrementArrow", "timeline",
        "ratingIndicator", "valueIndicator", "splitGroup", "splitter", "relevanceIndicator",
        "colorWell", "helpTag", "matte", "dockItem", "ruler", "rulerMarker", "grid",
        "levelIndicator", "cell", "layoutArea", "layoutItem", "handle", "stepper", "tab",
        "touchBar", "statusItem"
    ]

    /// Runners built before the bridge spelled element types out report the
    /// enum's debug description, `XCUIElementType(rawValue: 22)`, which no typed
    /// query can match. Read those as the name a current runner would send.
    static func elementTypeName(for rawRole: String) -> String {
        let prefix = "XCUIElementType(rawValue: "
        guard rawRole.hasPrefix(prefix), rawRole.hasSuffix(")"),
              let value = Int(rawRole.dropFirst(prefix.count).dropLast()),
              elementTypeNames.indices.contains(value)
        else { return rawRole }
        return elementTypeNames[value]
    }
}
