import AppKit
import LoupeCore
import Testing

@testable import LoupeMac

/// Which running copy launch options are weighed against when a release and a
/// debug build share one bundle id. ``FakeLaunchServices`` answers for macOS, so
/// no test starts an app.
@Suite @MainActor struct MacLaunchOptionsTests {
    private let options = ["FIXTURE_BACKEND": "local"]

    /// Describe, press, capture and terminate all find their app this way.
    @Test func aPathFindsOnlyTheCopyAtThatPath() throws {
        let apps = try FakeLaunchServices()
        let link = apps.root.appendingPathComponent("Link.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: apps.debug)
        apps.run(apps.release)
        for path in [apps.debug.path, link.path] {
            #expect(apps.driver.findApplication(matching: path).isEmpty, "only the release copy runs")
        }
        let named = apps.run(apps.debug)
        for path in [apps.debug.path, link.path] {
            #expect(apps.driver.findApplication(matching: path).map(\.processIdentifier) == [named])
        }
    }

    /// `com.example.app` ends like a path to a bundle, but is a bundle id.
    @Test func aBundleIDEndingInAppIsNotAPath() async throws {
        let apps = try FakeLaunchServices(bundleID: "com.example.app")
        let running = apps.run(apps.release)
        #expect(apps.driver.findApplication(matching: apps.bundleID).map(\.processIdentifier) == [running])
        let result = try await apps.driver.launch(apps.bundleID)
        #expect(result.payload == "\(running)")
    }

    @Test func activateRefusesWhenOnlyAnotherCopyRuns() async throws {
        let apps = try FakeLaunchServices()
        let other = apps.run(apps.release)
        await expectOtherCopyRefusal(pid: other, at: apps.release) {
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
        let other = apps.run(otherCase)
        await expectOtherCopyRefusal(pid: other, at: otherCase) {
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
            let other = apps.run(otherCase)
            await expectOtherCopyRefusal(pid: other, at: otherCase) {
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
            apps.bundleID, arguments: [], environment: options)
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

    @Test func launchRefusesOptionsForTheRunningNamedCopy() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug)
        await expectRefusal(naming: nil) {
            try await apps.driver.launch(apps.debug.path, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty)
    }

    @Test func launchWithOptionsRefusesWhenOnlyAnotherCopyRuns() async throws {
        let apps = try FakeLaunchServices()
        let other = apps.run(apps.release)
        await expectOtherCopyRefusal(pid: other, at: apps.release) {
            try await apps.driver.launch(apps.debug.path, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty)
    }

    /// A bundle id names either copy, so it is the options that are refused.
    @Test func launchByBundleIDRefusesOptionsForACopyRunningElsewhere() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        await expectRefusal(naming: apps.release) {
            try await apps.driver.launch(apps.bundleID, arguments: [], environment: options)
        }
        #expect(apps.opened.isEmpty)
    }

    /// Without options there is nothing for a running copy to miss.
    @Test func launchWithoutOptionsBringsTheNamedCopyForwardPastAnother() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        let named = apps.run(apps.debug)
        let result = try await start("launch", apps)
        #expect(result.payload == "\(named)")
        #expect(apps.started.isEmpty)
    }

    @Test(arguments: ["launch", "activate"])
    func withoutOptionsAnotherCopyHandedBackIsAFailure(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        apps.run(apps.debug)
        apps.alwaysSubstitutes = true
        do {
            let result = try await start(verb, apps)
            Issue.record("expected a failure, got '\(result.message)'")
        } catch LoupeError.failed(let message) {
            #expect(message.contains("\(apps.debug.path) is running"))
            #expect(message.contains("another copy of Fixture.app (\(apps.release.path))"))
            #expect(!message.contains("launchEnvironment"), "no options were set")
        }
    }

    /// Starting the named copy beside the other would have both share their data.
    @Test(arguments: ["launch", "activate"])
    func withoutOptionsOnlyAnotherCopyRunningIsRefused(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        let other = apps.run(apps.release)
        await expectOtherCopyRefusal(pid: other, at: apps.release) { try await start(verb, apps) }
        #expect(apps.opened.isEmpty, "a refusal must not touch the other copy or start this one")
    }

    @Test(arguments: ["launch", "activate"])
    func withNoCopyRunningTheNamedOneStarts(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        _ = try await start(verb, apps)
        #expect(apps.started.map(\.url) == [apps.debug])
    }

    /// Starts the debug copy by path, with no options to deliver.
    private func start(_ verb: String, _ apps: FakeLaunchServices) async throws -> ActionResult {
        guard verb == "launch" else {
            return try await apps.driver.activate(apps.debug.path, arguments: [], environment: [:])
        }
        return try await apps.driver.launch(apps.debug.path)
    }

    /// Expects the error for a path whose copy is not running while another is.
    /// Dropping the options would not help, so it must not suggest that.
    private func expectOtherCopyRefusal(
        pid: pid_t, at other: URL, sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () async throws -> ActionResult
    ) async {
        do {
            let result = try await body()
            Issue.record("expected a refusal, got '\(result.message)'", sourceLocation: sourceLocation)
        } catch LoupeError.unsupported(let message) {
            #expect(message.contains("(pid \(pid), \(other.path))"), sourceLocation: sourceLocation)
            #expect(message.contains("terminate() on mac:pid:\(pid)"), sourceLocation: sourceLocation)
            #expect(!message.contains("launchEnvironment"), sourceLocation: sourceLocation)
        } catch {
            Issue.record("expected an unsupported error, got \(error)", sourceLocation: sourceLocation)
        }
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
