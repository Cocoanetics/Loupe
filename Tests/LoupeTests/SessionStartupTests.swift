import Foundation
import Testing

@testable import LoupeCore
@testable import LoupeMCP
@testable import LoupeWeb

@Suite struct SessionStartupTests {
    @Test @MainActor func openerAllowsNavigationToReportItsOwnTimeout() {
        #expect(LoupeMCPServer.sessionStartupTimeout > WebDriver(url: "about:blank").navigationTimeout)
    }

    @Test func pageURLReadKeepsRedirect() async {
        let result = await WebDriver.postNavigationURL(
            requested: "https://requested.test", deadline: .now.advanced(by: .seconds(30))
        ) { "https://redirected.test" }
        #expect(result == "https://redirected.test")
    }

    @Test func expiredNavigationBudgetDoesNotStartPageRead() async {
        let result = await WebDriver.postNavigationURL(requested: "https://requested.test", deadline: .now) {
            Issue.record("no navigation budget remains for JavaScript")
            return "unexpected"
        }
        #expect(result == "https://requested.test")
    }

    @Test func failedPageReadFallsBackToRequestedURL() async {
        let result = await WebDriver.postNavigationURL(
            requested: "https://requested.test", deadline: .now.advanced(by: .seconds(30))
        ) { throw LoupeError.failed("WebKit did not answer") }
        #expect(result == "https://requested.test")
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
        #expect(result == "https://requested.test")
        #expect(scope.snapshot.hasOutstandingWork)
        await release.open()
        await scope.completion.waitUntilDrained()
        #expect(result == "https://requested.test")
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
            _ = try await LoupeMCPServer.waitForSession(
                child, name: "startup-test-\(UUID().uuidString)", logURL: logURL, timeout: 0)
            Issue.record("expected a startup timeout")
        } catch LoupeError.timeout(let message) {
            #expect(message.contains(running ? "still running" : "exited with status 0"))
            #expect(message.contains("Serving session\nNavigating to fixture"))
        }
    }
}
