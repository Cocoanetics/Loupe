import AppKit
import LoupeCore
import Testing

@testable import LoupeMac

/// Which running copy launch options are weighed against when a release and a
/// debug build share one bundle id. ``FakeLaunchServices`` answers for macOS, so
/// no test starts an app.
@Suite @MainActor struct MacLaunchOptionsTests {
    private let options = ["FIXTURE_BACKEND": "local"]

    @Test func activateRefusesWhenOnlyAnotherCopyRuns() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        await expectRefusal(naming: apps.release) {
            try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty, "a refusal must not touch the other copy or start this one")
    }

    @Test(arguments: [["FIXTURE_BACKEND": "local"], [:]])
    func activateBringsTheNamedCopyForwardPastAnother(_ environment: [String: String]) async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        let named = apps.run(apps.debug)
        let result = try await apps.driver.activate(apps.debug.path, arguments: [], environment: environment)
        #expect(result.payload == "\(named)")
        #expect(apps.started.isEmpty)
    }

    /// Should macOS substitute the other copy all the same, that is no success.
    @Test func activateRefusesAnotherCopyHandedBack() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        apps.run(apps.debug)
        apps.alwaysSubstitutes = true
        await expectRefusal(naming: apps.release) {
            try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
        }
    }

    @Test func activateFollowsASymlinkToTheRunningCopy() async throws {
        let apps = try FakeLaunchServices()
        let named = apps.run(apps.debug)
        let link = apps.root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: apps.debug)
        let result = try await apps.driver.activate(link.path, arguments: [], environment: options)
        #expect(result.payload == "\(named)")
    }

    /// On a case-sensitive volume, paths that differ only in case can be
    /// distinct installations; only the named installation may be reused.
    @Test func activateRefusesDistinctCaseSensitiveCopy() async throws {
        let apps = try FakeLaunchServices()
        let otherCase = try apps.makeDistinctCaseSensitiveCopy(of: apps.debug, relativePath: "debug/Fixture.app")
        apps.run(otherCase)
        await expectRefusal(naming: otherCase) {
            try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty, "a refusal must not touch the other copy or start this one")
    }

    @Test func activateBringsNamedCaseSensitiveCopyForwardPastOtherCase() async throws {
        let apps = try FakeLaunchServices()
        let otherCase = try apps.makeDistinctCaseSensitiveCopy(of: apps.debug, relativePath: "debug/Fixture.app")
        apps.run(otherCase)
        let named = apps.run(apps.debug)
        let result = try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
        #expect(result.payload == "\(named)")
        #expect(apps.started.isEmpty)
    }

    @Test func activateRefusesSubstitutedCaseSensitiveCopy() async throws {
        let apps = try FakeLaunchServices()
        let otherCase = try apps.makeDistinctCaseSensitiveCopy(of: apps.debug, relativePath: "debug/Fixture.app")
        apps.run(otherCase)
        apps.run(apps.debug)
        apps.alwaysSubstitutes = true
        await expectRefusal(naming: otherCase) {
            try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
        }
    }

    @Test func activateFollowsSymlinkPastDistinctCaseSensitiveCopy() async throws {
        let apps = try FakeLaunchServices()
        let otherCase = try apps.makeDistinctCaseSensitiveCopy(of: apps.debug, relativePath: "debug/Fixture.app")
        apps.run(otherCase)
        let named = apps.run(apps.debug)
        let link = apps.root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: apps.debug)
        let result = try await apps.driver.activate(link.path, arguments: [], environment: options)
        #expect(result.payload == "\(named)")
        #expect(apps.started.isEmpty)
    }

    /// Real filesystem identity: on a case-insensitive volume, a differently
    /// cased spelling refers to the same bundle; on a case-sensitive volume,
    /// a second bundle at that spelling is a distinct installation.
    @Test func activateRespectsHostVolumeCaseSensitivity() async throws {
        let apps = try FakeLaunchServices()
        let otherCase = apps.root.appendingPathComponent("debug/Fixture.app", isDirectory: true)
        let values = try apps.root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        if values.volumeSupportsCaseSensitiveNames == true {
            try apps.createBundle(at: otherCase)
            apps.run(otherCase)
            await expectRefusal(naming: otherCase) {
                try await apps.driver.activate(apps.debug.path, arguments: [], environment: options)
            }
            #expect(apps.opened.isEmpty)
        } else {
            let named = apps.run(apps.debug)
            let result = try await apps.driver.activate(otherCase.path, arguments: [], environment: options)
            #expect(result.payload == "\(named)")
            #expect(apps.started.isEmpty)
        }
    }

    /// A bundle id names whichever copy is running, not the one it resolves to.
    @Test func activateByBundleIDReachesACopyRunningElsewhere() async throws {
        let apps = try FakeLaunchServices()
        let running = apps.run(apps.release)
        let result = try await apps.driver.activate(
            FakeLaunchServices.bundleID, arguments: [], environment: options)
        #expect(apps.opened == [apps.debug])
        #expect(result.payload == "\(running)")
        #expect(apps.started.isEmpty)
    }

    /// Also when it was running until just before it was opened.
    @Test(arguments: [false, true])
    func activateStartsAStoppedAppWithTheOptions(_ quitsMeanwhile: Bool) async throws {
        let apps = try FakeLaunchServices()
        if quitsMeanwhile { apps.run(apps.debug) }
        apps.quitsBeforeOpening = quitsMeanwhile
        _ = try await apps.driver.activate(apps.debug.path, arguments: ["-fixture"], environment: options)
        #expect(apps.started == [.init(url: apps.debug, arguments: ["-fixture"], environment: options)])
    }

    @Test(arguments: [false, true])
    func launchRefusesEveryRunningCopy(_ namedCopyRuns: Bool) async throws {
        let apps = try FakeLaunchServices()
        apps.run(namedCopyRuns ? apps.debug : apps.release)
        await expectRefusal(naming: namedCopyRuns ? nil : apps.release) {
            try await apps.driver.launch(apps.debug.path, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty)
    }

    /// Expects the `unsupported` error, naming the path of `other` when it is a
    /// different copy that is in the way.
    private func expectRefusal(
        naming other: URL?, sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws -> ActionResult
    ) async {
        do {
            let result = try await body()
            Issue.record("expected a refusal, got '\(result.message)'", sourceLocation: sourceLocation)
        } catch LoupeError.unsupported(let message) {
            #expect(message.contains("launchEnvironment/launchArguments"), sourceLocation: sourceLocation)
            #expect(message.contains("another copy") == (other != nil), sourceLocation: sourceLocation)
            if let other { #expect(message.contains(other.path), sourceLocation: sourceLocation) }
        } catch {
            Issue.record("expected an unsupported error, got \(error)", sourceLocation: sourceLocation)
        }
    }
}

/// Two copies of one app on disk, and LaunchServices as it answered for such a
/// pair on macOS 27.2: it hands back a running copy rather than start another,
/// the one that started first whichever path it is given — or, without
/// substitution, only the copy at that path.
@MainActor private final class FakeLaunchServices {
    struct Start: Equatable {
        let url: URL
        let arguments: [String]
        let environment: [String: String]
    }

    nonisolated static let bundleID = "com.example.Fixture"

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loupe-launch-\(UUID().uuidString)", isDirectory: true)
    let release: URL
    /// Also what the bundle id resolves to.
    let debug: URL
    var alwaysSubstitutes = false
    var quitsBeforeOpening = false
    var fileIdentity: @MainActor (URL) -> MacDriver.FileIdentity? = { MacDriver.fileIdentity(of: $0) }
    private(set) var opened: [URL] = []
    private(set) var started: [Start] = []
    private var running: [RunningCopy] = []
    /// Above the highest pid macOS assigns, so never a real process.
    private var nextPID: pid_t = 1_000_000

    init() throws {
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
        let info = ["CFBundleIdentifier": Self.bundleID, "CFBundlePackageType": "APPL"]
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

    var driver: MacDriver {
        let driver = MacDriver(appLocator: "unrelated")
        driver.launchOperations = MacDriver.LaunchOperations(
            running: { self.running }, locate: { $0 == Self.bundleID ? self.debug : nil },
            open: { self.open($0, $1) }, windowCount: { _ in 1 },
            fileIdentity: { self.fileIdentity($0) })
        return driver
    }

    @discardableResult func run(_ app: URL) -> pid_t {
        nextPID += 1
        running.append(RunningCopy(pid: nextPID, url: app))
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
private final class RunningCopy: NSRunningApplication, @unchecked Sendable {
    let url: URL
    private let pid: pid_t

    init(pid: pid_t, url: URL) {
        self.pid = pid
        self.url = url
        super.init()
    }

    override var processIdentifier: pid_t { pid }
    override var bundleIdentifier: String? { FakeLaunchServices.bundleID }
    override var bundleURL: URL? { url }
    override var localizedName: String? { "Fixture" }
    override var isTerminated: Bool { false }
    override var activationPolicy: NSApplication.ActivationPolicy { .regular }
    override var hash: Int { Int(pid) }
    override func isEqual(_ object: Any?) -> Bool { (object as? RunningCopy)?.pid == pid }
}
