import Foundation
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeWeb

@Suite struct SessionStartupTests {
    @Test @MainActor func openerAllowsNavigationToReportItsOwnTimeout() {
        #expect(LiveSession.startupTimeout > WebDriver(url: "about:blank").navigationTimeout)
    }

    @Test func pageURLReadKeepsRedirect() async {
        let result = await WebDriver.postNavigationURL(
            requested: "https://requested.test", deadline: .now.advanced(by: .seconds(30))
        ) { "https://redirected.test" }
        #expect(result.url == "https://redirected.test")
    }

    @Test func expiredNavigationBudgetDoesNotStartPageRead() async {
        let result = await WebDriver.postNavigationURL(requested: "https://requested.test", deadline: .now) {
            Issue.record("no navigation budget remains for JavaScript")
            return "unexpected"
        }
        #expect(result.url == "https://requested.test")
        #expect(result.timedOut)
    }

    @Test func failedPageReadFallsBackToRequestedURL() async {
        let result = await WebDriver.postNavigationURL(
            requested: "https://requested.test", deadline: .now.advanced(by: .seconds(30))
        ) { throw LoupeError.failed("WebKit did not answer") }
        #expect(result.url == "https://requested.test")
        #expect(!result.timedOut)
    }

    @Test func unansweredPageReadFallsBackWithoutWaitingForCallback() async {
        let entered = WorkLatch()
        let release = WorkLatch()
        let timer = WorkLatch()
        let scope = Deadline.WorkScope()
        let call = Task {
            await timer.withDeadlineTimer {
                await scope.run {
                    await WebDriver.postNavigationURL(
                        requested: "https://requested.test", deadline: .now.advanced(by: .seconds(30))
                    ) {
                        await entered.open()
                        await release.wait() // Ignores cancellation, like a missing WebKit callback.
                        return "https://late.test"
                    }
                }
            }
        }
        await entered.wait()
        await timer.open()
        let result = await call.value
        #expect(result.url == "https://requested.test")
        #expect(result.timedOut)
        #expect(scope.snapshot.hasOutstandingWork)
        await release.open()
        await scope.completion.waitUntilDrained()
    }

    @Test func cancelledStartupReapsChildAndRemovesDescriptor() async throws {
        let name = "startup-test-\(UUID().uuidString)"
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
            LiveSession.remove(name)
        }
        // Pre-cancel so the descriptor cannot be accepted as a successful start.
        let entered = WorkLatch()
        let release = WorkLatch()
        let call = Task {
            await entered.open()
            await release.wait()
            return try await LiveSession.waitForStartup(child, name: name, logURL: logURL)
        }
        await entered.wait()
        call.cancel()
        try LiveSession.save(.init(
            name: name, target: "web:https://example.test", port: 1, token: "test", pid: child.processIdentifier))
        await release.open()
        do {
            _ = try await call.value
            Issue.record("expected cancellation")
        } catch is CancellationError { }
        #expect(!child.isRunning)
        #expect(!FileManager.default.fileExists(atPath: LiveSession.descriptorURL(name).path))
    }

    @Test(arguments: [false, true])
    func openerTimeoutIncludesChildLogAndState(_ running: Bool) async throws {
        let logURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("Serving session\nNavigating to fixture\n".utf8).write(to: logURL)
        defer { try? FileManager.default.removeItem(at: logURL) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: running ? "/bin/sleep" : "/usr/bin/true")
        child.arguments = running ? ["30"] : []
        try child.run()
        if !running { child.waitUntilExit() }
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        do {
            _ = try await LiveSession.waitForStartup(
                child, name: "startup-test-\(UUID().uuidString)", logURL: logURL, timeout: 0)
            Issue.record("expected a startup timeout")
        } catch LoupeError.timeout(let message) {
            #expect(message.contains(running ? "still running" : "exited with status 0"))
            #expect(message.contains("Serving session\nNavigating to fixture"))
            #expect(message.contains("within 0s."))
        }
    }
}
