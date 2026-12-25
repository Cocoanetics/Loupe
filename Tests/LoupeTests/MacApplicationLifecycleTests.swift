import AppKit
import ApplicationServices
import LoupeCore
import Testing

@testable import LoupeMac

/// A Mac app that is running with no window, then opened again. ``FakeLaunchServices``
/// stands in for LaunchServices, and a window list stands in for Accessibility, so
/// the tests need neither a grant nor a real UI.
@Suite @MainActor struct MacApplicationLifecycleTests {
    /// prepare() found the process and stored "no windows". Opening it must look
    /// again, or describe keeps throwing that saved failure.
    @Test(arguments: ["launch", "activate"])
    func openingAWindowlessAppLetsTheNextDescribeUseTheNewWindow(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        let pid = apps.run(apps.debug)
        let windows = FakeWindows()
        let driver = driver(for: apps, windows: windows)
        try await driver.prepare()
        try await expectNoWindows(from: driver)

        windows.show(count: 1, pid: pid)
        _ = try await start(verb, driver, apps)
        let nodes = try await driver.describe(.default)
        #expect(!nodes.isEmpty)
        #expect(driver.windowElement != nil)
        #expect(driver.runningApplication?.processIdentifier == pid)
    }

    /// The open still finds no window: the error names the app as it is now,
    /// not the name stored when prepare() ran.
    @Test(arguments: ["launch", "activate"])
    func aStillWindowlessAppReportsItsCurrentStateAfterOpening(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug)
        let copy = try #require(apps.running.last)
        let windows = FakeWindows()
        let driver = driver(for: apps, windows: windows)
        try await driver.prepare()
        try await expectNoWindows(from: driver, named: "Fixture")

        copy.name = "Fixture Now"
        _ = try await start(verb, driver, apps)
        try await expectNoWindows(from: driver, named: "Fixture Now")
    }

    /// A slow start: the window comes only after the open has returned. Later
    /// verbs look again instead of repeating what was found then.
    @Test(arguments: ["launch", "activate"])
    func aWindowThatComesAfterTheOpenIsFoundByTheNextDescribe(_ verb: String) async throws {
        let apps = try FakeLaunchServices()
        let pid = apps.run(apps.debug)
        let windows = FakeWindows()
        let driver = driver(for: apps, windows: windows)
        try await driver.prepare()
        _ = try await start(verb, driver, apps)
        try await expectNoWindows(from: driver)

        windows.show(count: 1, pid: pid)
        let nodes = try await driver.describe(.default)
        #expect(!nodes.isEmpty)
        #expect(driver.runningApplication?.processIdentifier == pid)
    }

    /// A name shared by two running copies says nothing about which one to quit.
    @Test func terminateRefusesANameThatTwoCopiesShare() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug)
        let release = apps.run(apps.release)
        let driver = driver(for: apps, windows: FakeWindows())
        try await driver.prepare()
        do {
            _ = try await driver.perform(.terminate(apps.bundleID))
            Issue.record("expected terminate to refuse an ambiguous name")
        } catch LoupeError.targetNotFound(let message) {
            #expect(message.contains("matches 2 running applications"))
        }
        #expect(apps.running.allSatisfy { !$0.isTerminated })

        let result = try await driver.perform(.terminate(apps.release.path))
        #expect(result.ok)
        #expect(apps.running.filter(\.isTerminated).map(\.processIdentifier) == [release])
    }

    /// Quitting needs the process, not a window. A saved "no windows" failure
    /// must not stop the polite quit request.
    @Test func terminateQuitsAWindowlessApp() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug)
        let copy = try #require(apps.running.last)
        let driver = driver(for: apps, windows: FakeWindows())
        try await driver.prepare()
        try await expectNoWindows(from: driver)

        let result = try await driver.perform(.terminate(apps.bundleID))
        #expect(result.ok)
        #expect(copy.isTerminated)
        #expect(apps.running.filter { !$0.isTerminated }.isEmpty)
    }

    @Test func terminateStillReportsAMissingApp() async throws {
        let apps = try FakeLaunchServices()
        let driver = driver(for: apps, windows: FakeWindows())
        try await driver.prepare()
        do {
            _ = try await driver.perform(.terminate(apps.bundleID))
            Issue.record("expected terminate to fail when the app is not running")
        } catch LoupeError.targetNotFound(let message) {
            #expect(message.contains("nothing to terminate"))
        }
    }

    @Test func terminateStillReportsARefusedQuit() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.debug)
        let copy = try #require(apps.running.last)
        copy.refusesQuit = true
        let driver = driver(for: apps, windows: FakeWindows())
        try await driver.prepare()

        do {
            _ = try await driver.perform(.terminate(apps.bundleID))
            Issue.record("expected the refused quit to be reported")
        } catch LoupeError.failed(let message) {
            #expect(message.contains("refused the quit request"))
        }
        #expect(!copy.isTerminated)
    }

    /// Window selectors still apply after the post-open lookup.
    @Test func openingKeepsTheWindowIndexTheDriverWasGiven() async throws {
        let apps = try FakeLaunchServices()
        let pid = apps.run(apps.debug)
        let windows = FakeWindows()
        let driver = driver(for: apps, windows: windows, windowIndex: 1)
        try await driver.prepare()

        windows.show(count: 2, pid: pid)
        _ = try await driver.perform(.launch(apps.bundleID))
        #expect(driver.resolvedWindowIndex == 1)
        _ = try await driver.describe(.default)
    }

    /// A path still names the copy running from there after the post-open lookup.
    @Test func openingAPathTargetKeepsTheNamedCopy() async throws {
        let apps = try FakeLaunchServices()
        apps.run(apps.release)
        let named = apps.run(apps.debug)
        let windows = FakeWindows()
        let driver = driver(for: apps, locator: apps.debug.path, windows: windows)
        try await driver.prepare()

        windows.show(count: 1, pid: named)
        _ = try await driver.activate(apps.debug.path, arguments: [], environment: [:])
        #expect(driver.runningApplication?.processIdentifier == named)
        _ = try await driver.describe(.default)
    }

    private func driver(
        for apps: FakeLaunchServices, locator: String? = nil, windows: FakeWindows,
        windowIndex: Int? = nil
    ) -> MacDriver {
        let locator = locator ?? apps.bundleID
        let driver = MacDriver(appLocator: locator, windowIndex: windowIndex)
        driver.launchOperations = apps.driver(for: locator).launchOperations
        windows.attach(to: driver)
        return driver
    }

    private func start(_ verb: String, _ driver: MacDriver, _ apps: FakeLaunchServices) async throws
        -> ActionResult {
        guard verb == "launch" else {
            return try await driver.activate(apps.bundleID, arguments: [], environment: [:])
        }
        return try await driver.perform(.launch(apps.bundleID))
    }

    private func expectNoWindows(
        from driver: MacDriver, named: String = "Fixture",
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        do {
            _ = try await driver.describe(.default)
            Issue.record("expected describe to fail with no windows", sourceLocation: sourceLocation)
        } catch LoupeError.targetNotFound(let message) {
            #expect(message.contains("\(named) (pid"), sourceLocation: sourceLocation)
            #expect(message.contains("has no accessibility windows"), sourceLocation: sourceLocation)
        }
    }
}

/// Accessibility windows of the fake process. Empty until a test opens one.
@MainActor private final class FakeWindows {
    var elements: [AXUIElement] = []

    func attach(to driver: MacDriver) {
        // A stand-in window has no content, and the Chromium wake would wait
        // out its timeout on every describe.
        driver.hasWokenChromium = true
        driver.resolutionOperations = MacDriver.ResolutionOperations(
            isTrusted: { true }, windows: { _ in self.elements })
    }

    func show(count: Int, pid: pid_t) {
        elements = (0..<count).map { _ in AXUIElementCreateApplication(pid) }
    }
}
