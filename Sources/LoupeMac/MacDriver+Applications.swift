import AppKit
import ApplicationServices
import Darwin
import Foundation
import LoupeCore

extension MacDriver {
    // MARK: - Opening URLs

    func navigate(_ string: String) async throws -> ActionResult {
        try ensureResolved()
        guard let application = runningApplication, let bundleURL = application.bundleURL else {
            throw LoupeError.targetNotFound(appLocator)
        }
        guard let url = URL(string: string), url.scheme != nil else {
            throw LoupeError.failed(
                "'\(string)' is not a URL with a scheme — pass something like https://example.com "
                    + "or myapp://path")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false

        let pid: pid_t = try await withCheckedThrowingContinuation { continuation in
            // Completion-handler form on purpose: it lets the pid — a Sendable
            // scalar — cross back instead of a non-Sendable NSRunningApplication.
            NSWorkspace.shared.open(
                [url], withApplicationAt: bundleURL, configuration: configuration
            ) { launched, error in
                if let error {
                    continuation.resume(throwing: LoupeError.failed(
                        "opening \(url.absoluteString) failed: \(error.localizedDescription)"))
                } else if let launched {
                    continuation.resume(returning: launched.processIdentifier)
                } else {
                    continuation.resume(
                        throwing: LoupeError.failed("opening \(url.absoluteString) returned no app"))
                }
            }
        }
        return ActionResult(
            message: "opened \(url.absoluteString) in \(application.localizedName ?? appLocator) "
                + "without activating it",
            payload: "\(pid)")
    }

    // MARK: - Launching and quitting

    func launch(_ locator: String) async throws -> ActionResult {
        try await launch(locator, arguments: [], environment: [:])
    }

    /// NSWorkspace hands back a running copy as-is, so opening one activates it
    /// without restarting — and without raising it. A stopped app is started
    /// with the options.
    ///
    /// Only a copy the locator names counts as running: the one at its path, or
    /// any it matches by bundle id, name or pid. A path is refused while only some
    /// other copy runs, with or without options: starting the named one beside it
    /// would have both share one set of preferences and data.
    public func activate(
        _ locator: String, arguments: [String], environment: [String: String]
    ) async throws -> ActionResult {
        let url = try applicationURL(for: locator)
        let matches = findApplication(matching: locator)
        return try await open(
            url, namedByPath: Self.isPath(locator), arguments: arguments, environment: environment
        ) { copy in
            matches.contains(copy) || runs(copy, from: url)
        }
    }

    /// Arguments and an environment only reach a new process, and NSWorkspace
    /// hands back the running copy when there is one. Quitting it here is not
    /// this driver's call to make — it may hold someone's unsaved work — so a
    /// running app with options to deliver is refused instead.
    ///
    /// Without options there is nothing for a running copy to miss, so the one
    /// the locator names is brought forward, as ``activate(_:arguments:environment:)``
    /// does.
    public func launch(
        _ locator: String, arguments: [String], environment: [String: String]
    ) async throws -> ActionResult {
        guard !arguments.isEmpty || !environment.isEmpty else {
            return try await activate(locator, arguments: [], environment: [:])
        }
        let url = try applicationURL(for: locator)
        return try await open(
            url, namedByPath: Self.isPath(locator), arguments: arguments, environment: environment
        ) { _ in false }
    }

    private static func isPath(_ locator: String) -> Bool {
        Target(surface: .mac, locator: locator).bundleURL != nil
    }

    /// Opens the app at `url`, bringing forward a running copy that `mayReuse`
    /// accepts or starting a new process. Fails when the options reached neither,
    /// when macOS brings forward another copy although an accepted one runs, or
    /// when a path names a copy and only another one runs.
    private func open(
        _ url: URL, namedByPath: Bool, arguments: [String], environment: [String: String],
        mayReuse: (NSRunningApplication) -> Bool
    ) async throws -> ActionResult {
        let copies = runningCopies(of: url)
        let reusable = copies.filter(mayReuse)
        let others = copies.filter { !mayReuse($0) }
        let namedCopyRuns = copies.contains { runs($0, from: url) }
        if namedByPath, !namedCopyRuns, let other = others.first { throw onlyOtherCopyRuns(url, other) }
        let configuration = NSWorkspace.OpenConfiguration()
        let deliversOptions = !arguments.isEmpty || !environment.isEmpty
        let requested = Date()
        if deliversOptions {
            if reusable.isEmpty, let other = others.first { throw optionsNotDelivered(url, running: other) }
            // Also for a copy about to be reused, which ignores them: if it quits
            // before it is opened, the process started in its place needs them.
            configuration.arguments = arguments
            configuration.environment = environment
        }
        // With several copies running, NSWorkspace hands back the one that started
        // first, whichever path it is given (measured on macOS 27.2) — unless it is
        // told not to substitute.
        if !reusable.isEmpty, !others.isEmpty { configuration.allowsRunningApplicationSubstitution = false }
        // The entire promise of this driver in one line: launch it, do not raise
        // it. `NSWorkspace.launchApplication` is not just deprecated, it has no
        // way to express this.
        configuration.activates = false
        configuration.addsToRecentItems = false

        let pid = try await launchOperations.open(url, configuration)
        // NSWorkspace can still hand back the wrong running copy, or one the check
        // above missed, and that copy never saw the options. A process older than
        // this request is not one it started.
        let known = copies.first { $0.processIdentifier == pid }
        if let copy = known ?? NSRunningApplication(processIdentifier: pid), !mayReuse(copy),
            known != nil || (copy.launchDate ?? requested) < requested.addingTimeInterval(-1) {
            if namedByPath, !namedCopyRuns, !runs(copy, from: url) { throw onlyOtherCopyRuns(url, copy) }
            if deliversOptions { throw optionsNotDelivered(url, running: copy) }
            if !reusable.isEmpty { throw otherCopyOpened(url, copy) }
        }

        // An app is not useful the instant it launches: wait for a window to
        // exist before claiming success, or the very next capture would fail.
        var windowCount = 0
        for _ in 0..<40 {
            windowCount = launchOperations.windowCount(pid)
            if windowCount > 0 { break }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        // Always look the app and its window up again. prepare() may already
        // have found this process with no window, and that stored failure must
        // not outlive the open that was meant to give it one. A remaining
        // failure is stored by reresolve() and describes the app as it is now.
        try? reresolve()
        return ActionResult(
            message: "launched \(url.lastPathComponent) as pid \(pid) without activating it; "
                + "\(windowCount) window(s) available",
            payload: "\(pid)")
    }

    /// Every running copy of the app at `url`, matched by bundle id as well as by
    /// path: any of them can be what NSWorkspace hands back for it.
    private func runningCopies(of url: URL) -> [NSRunningApplication] {
        let bundleID = Bundle(url: url)?.bundleIdentifier
        return launchOperations.running().filter { application in
            guard !application.isTerminated else { return false }
            if let bundleID, application.bundleIdentifier == bundleID { return true }
            return runs(application, from: url)
        }
    }

    private func runs(_ application: NSRunningApplication, from url: URL) -> Bool {
        Self.runs(application, from: url, fileIdentity: launchOperations.fileIdentity)
    }

    /// Matched by filesystem identity after following symlinks: a symlinked or
    /// differently cased path to the same bundle reads as the same copy, while
    /// distinct installations on a case-sensitive volume stay distinct.
    nonisolated private static func runs(
        _ application: NSRunningApplication, from url: URL, fileIdentity: (URL) -> FileIdentity?
    ) -> Bool {
        guard let bundleURL = application.bundleURL, bundleURL.isFileURL, url.isFileURL else {
            return false
        }
        switch (fileIdentity(bundleURL), fileIdentity(url)) {
            case let (runningID?, targetID?):
                return runningID == targetID
            case (nil, nil):
                return bundleURL.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
            case (_?, nil), (nil, _?):
                return false
        }
    }

    private func optionsNotDelivered(_ url: URL, running copy: NSRunningApplication) -> LoupeError {
        let name = runs(copy, from: url) ? url.lastPathComponent : Self.otherCopy(copy, of: url)
        return LoupeError.unsupported(
            "launchEnvironment/launchArguments were set, but \(name) is "
                + "already running and would not see them. Quit it first, or drop them.")
    }

    private func onlyOtherCopyRuns(_ url: URL, _ copy: NSRunningApplication) -> LoupeError {
        let pid = copy.processIdentifier
        let path = copy.bundleURL.map { ", \($0.path)" } ?? ""
        return LoupeError.unsupported(
            "\(url.path) is not running, but another copy of the same app is (pid \(pid)\(path)). "
                + "Both would share their preferences and data, so the named copy was not started. Quit "
                + "the running one first, with terminate() on mac:pid:\(pid), or name that copy instead.")
    }

    private func otherCopyOpened(_ url: URL, _ copy: NSRunningApplication) -> LoupeError {
        LoupeError.failed(
            "\(url.path) is running, but macOS brought forward \(Self.otherCopy(copy, of: url)) "
                + "instead. Quit that copy and try again.")
    }

    /// Copies share a name, so this says which one is in the way.
    private static func otherCopy(_ copy: NSRunningApplication, of url: URL) -> String {
        "another copy of \(url.lastPathComponent) (\(copy.bundleURL?.path ?? "pid \(copy.processIdentifier)"))"
    }

    func terminate(_ locator: String) async throws -> ActionResult {
        let wanted = locator.isEmpty ? appLocator : locator
        let matches = findApplication(matching: wanted)
        guard let application = matches.first else {
            throw LoupeError.targetNotFound(
                "no running application matches '\(wanted)' — nothing to terminate")
        }
        guard matches.count == 1 else { throw Self.ambiguity(of: wanted, among: matches) }
        let name = application.localizedName ?? wanted
        let pid = application.processIdentifier
        // terminate(), never forceTerminate(): a polite quit lets the app save the
        // user's work. Killing an editor to make a test pass is not a trade this
        // tool gets to make.
        guard application.terminate() else {
            throw LoupeError.failed("\(name) refused the quit request")
        }
        for _ in 0..<50 {
            if application.isTerminated { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        if application.isTerminated {
            if application.processIdentifier == runningApplication?.processIdentifier {
                await shutdown()
            }
            return ActionResult(message: "\(name) (pid \(pid)) quit", payload: "\(pid)")
        }
        return ActionResult(
            ok: false,
            message: "\(name) (pid \(pid)) was asked to quit but is still running after 5s — it is "
                + "probably showing a save or confirmation dialog. Describe it and press the right "
                + "button; this driver will not force-kill an app that may hold unsaved work.",
            payload: "\(pid)")
    }

    // MARK: - Finding applications

    /// What ``applications(named:among:)`` finds, then unique case-insensitive
    /// partial name — in that order, so an exact match always beats a fuzzy one.
    func findApplication(matching locator: String) -> [NSRunningApplication] {
        let running = launchOperations.running()
        let named = Self.applications(
            named: locator, among: running, fileIdentity: launchOperations.fileIdentity)
        if !named.isEmpty || Target(surface: .mac, locator: locator).namesOneCopy { return named }
        return running.filter {
            $0.activationPolicy == .regular
                && (($0.localizedName ?? "").localizedCaseInsensitiveContains(locator)
                    || ($0.bundleIdentifier ?? "").localizedCaseInsensitiveContains(locator))
        }
    }

    /// The apps among `running` that `locator` names exactly: by process id,
    /// bundle id, path or full name, whichever finds one first. A path finds only
    /// the copy running from there, however many share its bundle id.
    ///
    /// `nonisolated`, so asking whether an app runs need not wait for the main actor.
    nonisolated public static func applications(
        named locator: String, among running: [NSRunningApplication]
    ) -> [NSRunningApplication] {
        applications(named: locator, among: running, fileIdentity: fileIdentity(of:))
    }

    nonisolated private static func applications(
        named locator: String, among running: [NSRunningApplication], fileIdentity: (URL) -> FileIdentity?
    ) -> [NSRunningApplication] {
        let target = Target(surface: .mac, locator: locator)
        if let pid = target.processIdentifier {
            let application = running.first { $0.processIdentifier == pid }
                ?? NSRunningApplication(processIdentifier: pid)
            return application.map { [$0] } ?? []
        }
        let byBundle = running.filter {
            $0.bundleIdentifier?.caseInsensitiveCompare(locator) == .orderedSame
        }
        if !byBundle.isEmpty { return byBundle }
        if let url = target.bundleURL {
            return running.filter { runs($0, from: url, fileIdentity: fileIdentity) }
        }
        return running.filter {
            $0.localizedName?.caseInsensitiveCompare(locator) == .orderedSame
        }
    }

    /// Resolve a launch locator to an app bundle: a path, a bundle id, or a name
    /// looked up in the usual application folders.
    private func applicationURL(for locator: String) throws -> URL {
        if let url = Target(surface: .mac, locator: locator).bundleURL {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LoupeError.targetNotFound("no application bundle at \(url.path)")
            }
            return url
        }
        if let url = launchOperations.locate(locator) {
            return url
        }
        if let running = findApplication(matching: locator).first, let url = running.bundleURL {
            return url
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let searched = [
            "/Applications/\(locator).app",
            "/System/Applications/\(locator).app",
            "/System/Applications/Utilities/\(locator).app",
            "/Applications/Utilities/\(locator).app",
            "\(home)/Applications/\(locator).app"
        ]
        for path in searched where FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw LoupeError.targetNotFound(
            "cannot find an application for '\(locator)' — pass a bundle id, an absolute .app path, "
                + "or a name present in: \(searched.joined(separator: ", "))")
    }

    // MARK: - What launching asks of macOS

    /// On-disk identity of a bundle after following symlinks.
    struct FileIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    /// Resolves symlinks via `stat(2)` and returns the target's device and inode.
    nonisolated static func fileIdentity(of url: URL) -> FileIdentity? {
        guard url.isFileURL else { return nil }
        var status = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            path.map { stat($0, &status) == 0 } ?? false
        }) else {
            return nil
        }
        return FileIdentity(device: status.st_dev, inode: status.st_ino)
    }

    /// Launch seams: which copy NSWorkspace hands back depends on what else is
    /// running, and a test must not start apps to play that out.
    struct LaunchOperations {
        var running: @MainActor () -> [NSRunningApplication] = { NSWorkspace.shared.runningApplications }
        /// The app a bundle id resolves to, whether or not that copy is running.
        var locate: @MainActor (_ bundleID: String) -> URL? = {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0)
        }
        var open: @MainActor (URL, NSWorkspace.OpenConfiguration) async throws -> pid_t = { url, configuration in
            try await withCheckedThrowingContinuation { continuation in
                NSWorkspace.shared.openApplication(
                    at: url, configuration: configuration
                ) { launched, error in
                    if let error {
                        continuation.resume(throwing: LoupeError.failed(
                            "launching \(url.lastPathComponent) failed: \(error.localizedDescription)"))
                    } else if let launched {
                        continuation.resume(returning: launched.processIdentifier)
                    } else {
                        continuation.resume(
                            throwing: LoupeError.failed("launching \(url.lastPathComponent) returned no app"))
                    }
                }
            }
        }
        var windowCount: @MainActor (pid_t) -> Int = { AXAPI.windows(AXUIElementCreateApplication($0)).count }
        /// On-disk identity of a bundle after following symlinks.
        var fileIdentity: @MainActor (URL) -> FileIdentity? = { MacDriver.fileIdentity(of: $0) }
    }
}
