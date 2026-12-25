import AppKit
import Testing

@testable import LoupeMac

/// Two copies of one app on disk, and LaunchServices as it answered for such a
/// pair on macOS 27.2: it hands back a running copy rather than start another,
/// the one that started first whichever path it is given — or, without
/// substitution, only the copy at that path.
@MainActor final class FakeLaunchServices {
    struct Start: Equatable {
        let url: URL
        let arguments: [String]
        let environment: [String: String]
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loupe-launch-\(UUID().uuidString)", isDirectory: true)
    let release: URL
    /// Also what the bundle id resolves to.
    let debug: URL
    let bundleID: String
    var alwaysSubstitutes = false
    var quitsBeforeOpening = false
    var fileIdentity: @MainActor (URL) -> MacDriver.FileIdentity? = { MacDriver.fileIdentity(of: $0) }
    private(set) var opened: [URL] = []
    private(set) var started: [Start] = []
    private(set) var running: [RunningCopy] = []
    /// Above the highest pid macOS assigns, so never a real process.
    private var nextPID: pid_t = 1_000_000

    init(bundleID: String = "com.example.Fixture") throws {
        self.bundleID = bundleID
        release = root.appendingPathComponent("Release/Fixture.app", isDirectory: true)
        debug = root.appendingPathComponent("Debug/Fixture.app", isDirectory: true)
        for app in [release, debug] {
            try createBundle(at: app)
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func createBundle(at app: URL) throws {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": bundleID, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// Simulates a second installation whose path differs from `base` only in
    /// case, with a distinct filesystem identity so the test does not depend on
    /// the host volume being case-sensitive.
    func makeDistinctCaseSensitiveCopy(of base: URL, relativePath: String) throws -> URL {
        let copy = root.appendingPathComponent(relativePath, isDirectory: true)
        #expect(copy.path.caseInsensitiveCompare(base.path) == .orderedSame)
        #expect(copy.path != base.path)
        let baseID = try #require(MacDriver.fileIdentity(of: base))
        let distinctID = MacDriver.FileIdentity(device: baseID.device, inode: ~baseID.inode)
        let copyPath = copy.standardizedFileURL.path
        let previous = fileIdentity
        fileIdentity = { url in
            url.standardizedFileURL.path == copyPath ? distinctID : previous(url)
        }
        return copy
    }

    var driver: MacDriver { driver(for: "unrelated") }

    func driver(for locator: String) -> MacDriver {
        let driver = MacDriver(appLocator: locator)
        driver.launchOperations = MacDriver.LaunchOperations(
            running: { self.running }, locate: { $0 == self.bundleID ? self.debug : nil },
            open: { self.open($0, $1) }, windowCount: { _ in 1 },
            fileIdentity: { self.fileIdentity($0) })
        return driver
    }

    @discardableResult
    func run(_ app: URL, policy: NSApplication.ActivationPolicy = .regular) -> pid_t {
        nextPID += 1
        running.append(RunningCopy(pid: nextPID, url: app, bundleID: bundleID, policy: policy))
        return nextPID
    }

    private func open(_ url: URL, _ configuration: NSWorkspace.OpenConfiguration) -> pid_t {
        opened.append(url)
        if quitsBeforeOpening { running.removeAll() }
        let substitutes = alwaysSubstitutes || configuration.allowsRunningApplicationSubstitution
        let targetID = fileIdentity(url)
        let path = url.resolvingSymlinksInPath().path
        if let copy = running.first(where: { copy in
            if substitutes { return true }
            if let targetID, let copyID = fileIdentity(copy.url) { return copyID == targetID }
            return copy.url.resolvingSymlinksInPath().path == path
        }) {
            return copy.processIdentifier
        }
        started.append(Start(
            url: url, arguments: configuration.arguments, environment: configuration.environment))
        return run(url)
    }
}

/// A process as `NSWorkspace.runningApplications` would list it.
final class RunningCopy: NSRunningApplication, @unchecked Sendable {
    let url: URL
    private let pid: pid_t
    private let bundleID: String
    private let policy: NSApplication.ActivationPolicy
    private var hasQuit = false
    /// Mutable so a lifecycle test can tell a freshly resolved error from one
    /// stored at prepare().
    var name = "Fixture"
    var refusesQuit = false

    init(pid: pid_t, url: URL, bundleID: String, policy: NSApplication.ActivationPolicy) {
        self.pid = pid
        self.url = url
        self.bundleID = bundleID
        self.policy = policy
        super.init()
    }

    override var processIdentifier: pid_t { pid }
    override var bundleIdentifier: String? { bundleID }
    override var bundleURL: URL? { url }
    override var localizedName: String? { name }
    override var isActive: Bool { false }
    override var isTerminated: Bool { hasQuit }
    override var activationPolicy: NSApplication.ActivationPolicy { policy }
    override func terminate() -> Bool {
        guard !refusesQuit else { return false }
        hasQuit = true
        return true
    }
    override var hash: Int { Int(pid) }
    override func isEqual(_ object: Any?) -> Bool { (object as? RunningCopy)?.pid == pid }
}
