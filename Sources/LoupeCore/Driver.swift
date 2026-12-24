import Foundation

/// What every surface must be able to do.
///
/// Deliberately five verbs. Element resolution, scroll-into-view loops, retries
/// and before/after bookkeeping all live above this protocol, so a driver only
/// has to answer "what is on screen", "what does it look like" and "do this".
public protocol UIDriver: Sendable {
    /// Human-readable description of what this driver is pointed at.
    var targetDescription: String { get }

    /// Bring the target into existence if needed (boot a simulator, load a URL,
    /// find the window) without disturbing the user's foreground app.
    func prepare() async throws

    func capture(_ options: CaptureOptions) async throws -> Capture

    func describe(_ options: DescribeOptions) async throws -> [UINode]

    func perform(_ action: UIAction) async throws -> ActionResult

    /// Release anything held open (web view, simulator session). Must be safe to
    /// call twice.
    func shutdown() async
}

/// A driver that can start an app with its own `argv` and environment.
///
/// ``UIAction/launch(_:)`` carries only the app, which is all most callers
/// mean. A script that sets `launchEnvironment` or `launchArguments` means
/// more: a new process that sees them. Only a driver adopting this can promise
/// that, so anything else has to refuse the options rather than drop them.
public protocol AppLaunchingDriver: UIDriver {
    /// Start `app` as a new process with `arguments` and `environment`, or
    /// throw. Activating a copy that is already running does not count: it
    /// never sees either.
    func launch(_ app: String, arguments: [String], environment: [String: String]) async throws
        -> ActionResult

    /// Bring `app` forward without restarting a running copy — XCUI's
    /// `activate()`. Only when it is not running is it started, with
    /// `arguments` and `environment`. Throw when neither is possible: bringing
    /// forward a copy other than the one `app` names does not count.
    func activate(_ app: String, arguments: [String], environment: [String: String]) async throws
        -> ActionResult
}

extension UIDriver {
    public func prepare() async throws {}
    public func shutdown() async {}

    /// Resolve a node handle or a human description ("Save", "#submit") to a
    /// concrete node, re-describing so the handle is fresh.
    ///
    /// The first exact match in describe order wins. The Mac driver acts on
    /// names through its own breadth-first search instead (nearest match wins,
    /// equally near matches are an error) and comes here only for callers that
    /// need a whole node, frame included.
    public func resolve(_ needle: String, options: DescribeOptions = .init(maxDepth: 32, interestingOnly: false))
        async throws -> UINode {
        let roots = try await describe(options)
        let all = roots.flatMap { $0.flattened() }
        if let exact = all.first(where: { $0.id == needle }) { return exact }
        if let byIdentifier = all.first(where: { $0.identifier == needle }) { return byIdentifier }
        if let byLabel = all.first(where: { $0.label == needle }) { return byLabel }
        // No exact hit. Report the near misses rather than acting on the best of
        // them: a substring match is a guess, and a guess that presses something
        // is the worst outcome this tool can produce — `press "de"` activating
        // Delete Account reads exactly like success. Naming the candidates costs
        // one round trip and leaves the choice where it belongs.
        throw LoupeError.nearMisses(needle, candidates: all.filter { $0.matches(needle) })
    }
}
