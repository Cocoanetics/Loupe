import AppKit
import LoupeMCP
import Testing

@testable import LoupeKit
@testable import LoupeMac
@testable import LoupeXCUI

/// A Mac app addressed by path is the copy running from there in every step,
/// also while another copy with the same bundle id runs.
@Suite @MainActor struct MacPathTargetTests {
    /// So that a script can go on to drive what it just activated.
    @Test func activatePointsTheDriverAtTheNamedCopy() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        let named = apps.run(apps.debug)
        let driver = apps.driver(for: apps.debug.path)
        _ = try await driver.activate(apps.debug.path, arguments: [], environment: [:])
        #expect(driver.runningApplication?.processIdentifier == named)
    }

    @Test func terminateQuitsOnlyTheNamedCopy() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        let named = apps.run(apps.debug)
        let result = try await apps.driver.terminate(apps.debug.path)
        #expect(result.payload == "\(named)")
        #expect(apps.running.filter { !$0.isTerminated }.map(\.url) == [apps.release])
    }

    @Test func aBundleIDSharedByTwoCopiesSuggestsTheirPaths() throws {
        let apps = try FakeLaunchServices()
        let pids = [apps.run(apps.release), apps.run(apps.debug)]
        do {
            try apps.driver(for: apps.bundleID).resolveApplication()
            Issue.record("expected the bundle id to be ambiguous")
        } catch LoupeError.targetNotFound(let message) {
            #expect(message.contains("a path"))
            #expect(message.contains("pid:\(pids[0]), \(apps.release.path)"))
            #expect(message.contains("pid:\(pids[1]), \(apps.debug.path)"))
        }
    }

    @Test func stateIsThatOfTheNamedCopy() async throws {
        let apps = try FakeLaunchServices()
        let release = apps.run(apps.release)
        #expect(try await state("mac:\(apps.debug.path)", apps) == "notRunning", "only the release copy runs")
        #expect(try await state("mac:pid:\(release)", apps) == "runningBackground")
        #expect(try await state("mac:pid:\(release + 1)", apps) == "notRunning")
        apps.run(apps.debug)
        #expect(try await state("mac:\(apps.debug.path)", apps) == "runningBackground")
    }

    /// A background helper can carry the app's name and run while it is closed.
    @Test func stateByNameCountsRegularAppsOnly() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug, policy: .accessory)
        #expect(try await state("mac:Fixture", apps) == "notRunning")
        #expect(try await state("mac:\(apps.bundleID)", apps) == "notRunning")
        #expect(try await state("mac:\(apps.debug.path)", apps) == "runningBackground")
        apps.run(apps.release)
        #expect(try await state("mac:Fixture", apps) == "runningBackground")
    }

    /// Whatever shares the bundle id, `terminate()` must not quit it instead.
    @Test(arguments: [
        ("mac:/Build/Debug/Fixture.app", "/Build/Debug/Fixture.app"), ("mac:pid:4711", "pid:4711"),
        ("mac:Fixture", "com.example.Fixture"), ("sim:booted", "com.example.Fixture")
    ])
    func onlyATargetNamingOneCopyWinsOverTheBundleID(_ target: String, _ identifier: String) throws {
        let app = AppBox(
            target: try Target.parse(target), bundleID: "com.example.Fixture", session: XCUISession())
        #expect(app.launchIdentifier == identifier)
    }

    @Test func whatReadsAsAPath() throws {
        func path(_ target: String) throws -> String? { try Target.parse(target).bundleURL?.path }
        let current = FileManager.default.currentDirectoryPath
        #expect(try path("mac:/Build/Debug/Fixture.app") == "/Build/Debug/Fixture.app")
        #expect(try path("mac:~/Fixture.app/") == NSHomeDirectory() + "/Fixture.app")
        #expect(try path("mac:Debug/Fixture.app") == current + "/Debug/Fixture.app")
        #expect(try path("mac:Debug/Fixture.app/") == current + "/Debug/Fixture.app")
        for other in ["mac:Fixture", "mac:com.example.app", "mac:pid:4711", "web:/Fixture.app", "sim:booted"] {
            #expect(try path(other) == nil, "\(other)")
        }
    }

    /// Two checkouts with the same layout, each running its own build: a target
    /// typed in one still means that one when it is read in the other.
    @Test func aStoredRelativePathKeepsNamingTheSameCopy() throws {
        let apps = try FakeLaunchServices()
        let checkouts = ["C#", "Other"].map { apps.root.appendingPathComponent($0, isDirectory: true) }
        let pids = try checkouts.map { checkout in
            let app = checkout.appendingPathComponent("build/Debug/Fixture.app", isDirectory: true)
            try apps.createBundle(at: app)
            return apps.run(app)
        }
        let store = apps.root.appendingPathComponent("current.json")
        try Target.$workingDirectory.withValue(checkouts[0]) {
            let typed = try Target.parse("mac:build/Debug/Fixture.app#main")
            try CurrentTarget.save(CurrentTarget(target: typed.description), to: store)
        }
        let read = try Target.$workingDirectory.withValue(checkouts[1]) {
            try CurrentTarget.resolve(nil, storeURL: store)
        }
        #expect(apps.driver.findApplication(matching: read.locator).map(\.processIdentifier) == [pids[0]])
        #expect(read.windowTitle == "main")
    }

    /// Steps travel to a live session, whose process may run in another directory.
    @Test func stepsNameTheAppInTheCallersDirectory() throws {
        let typed = [
            "terminate:build/Fixture.app", "launch: build/Fixture.app ", "launch:../Fixture.app",
            "launch:com.example.app"
        ]
        let steps = try Target.$workingDirectory.withValue(URL(fileURLWithPath: "/checkout")) {
            try typed.map { try UIAction.parse(step: $0).step }
        }
        #expect(steps == [
            "terminate:/checkout/build/Fixture.app", "launch:/checkout/build/Fixture.app", "launch:/Fixture.app",
            "launch:com.example.app"
        ])
    }

    /// A script asks for its apps from inside the call a host is answering.
    @Test func aHostedScriptNamesTheAppInTheCallersDirectory() async {
        var options = Loupe.Options.default
        options.driverFactory = { target, _ in throw LoupeError.failed("asked for \(target.locator)") }
        let request = ScriptRequest(
            source: "import XCUIAutomation\nXCUIApplication(target: \"mac:build/Fixture.app\").activate()",
            options: options)
        let context = LoupeCallContext(workingDirectory: URL(fileURLWithPath: "/checkout"))
        let report = await context.perform { await LoupeScript.run(request, timeout: 10) }
        #expect(report.error?.contains("asked for /checkout/build/Fixture.app") == true, "\(report.text)")
    }

    /// Whatever a folder is called, a target reads back as it was written.
    @Test(arguments: [
        ("mac:/C#/Fixture.app", "/C#/Fixture.app"), ("mac:/C#/Fixture.app#main", "/C#/Fixture.app"),
        ("mac:/C#/Fixture.app@48211", "/C#/Fixture.app"), ("mac:/C@2/Fixture.app#A#2", "/C@2/Fixture.app"),
        ("mac:/Fixture.app#Other.app", "/Fixture.app"), ("mac:Fixture#docs/notes.app", "Fixture")
    ])
    func aSelectorFollowsThePath(_ raw: String, _ locator: String) throws {
        let target = try Target.parse(raw)
        #expect(target.locator == locator)
        #expect(target.description == raw)
    }

    @Test func aFileNameTakesTheAppAloneFromAPath() throws {
        #expect(try Target.parse("mac:/Build/Debug/Fixture.app").shortName == "Fixture.app")
        #expect(try Target.parse("mac:My App").shortName == "My App")
    }

    /// The state a script would see if only the apps in `apps` were running.
    private func state(_ target: String, _ apps: FakeLaunchServices) async throws -> String {
        try await AppBox(target: try Target.parse(target), session: XCUISession()).state(among: apps.running)
    }
}
