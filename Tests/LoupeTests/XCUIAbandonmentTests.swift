import Foundation
import Testing

@testable import LoupeCore
@testable import LoupeKit
@testable import LoupeXCUI

@Suite struct XCUIAbandonmentTests {
    private func request(for driver: AbandonmentDriver, source: String? = nil) -> ScriptRequest {
        var options = Loupe.Options.default
        options.driverFactory = { _, _ in driver }
        return ScriptRequest(source: source ?? """
            import XCUIAutomation
            XCTFail("partial finding")
            let app = XCUIApplication()
            app.typeKey("g")
            """, fileName: "native.swift", defaultTarget: Target(surface: .mac, locator: "fixture"),
            options: options)
    }

    @Test(arguments: [false, true])
    func nativeDeadlineSurvivesScriptReportUntilDrain(_ throwsLate: Bool) async {
        let driver = AbandonmentDriver(throwsLate: throwsLate)
        let host = Deadline.WorkScope()
        let timer = WorkLatch()
        let request = request(for: driver)
        let call = Task {
            await host.run {
                await timer.withDeadlineTimer {
                    await LoupeScript.run(request)
                }
            }
        }
        await driver.nativeEntered.wait()
        await timer.open()
        let report = await call.value
        #expect(report.status == .failed)
        #expect(report.error?.contains("native.swift:4:") == true)
        #expect(report.error?.contains("did not answer") == true)
        #expect(report.issues.count == 1)
        #expect(report.nativeWork?.abandonments.count == 1)
        #expect(report.nativeWork?.abandonments.first?.reason == .deadlineExceeded)
        #expect(report.nativeWork?.hasOutstandingWork == true)
        #expect(report.nativeWork?.pendingCleanup == true)
        #expect(await driver.events == ["prepare", "native entered"])
        #expect(!host.snapshot.isDrained)

        // Keep releasing the fixture even if encoding or handle propagation
        // regresses: a failed assertion must not leave uncancellable work alive.
        let data = try? JSONEncoder().encode(report)
        let json = (try? JSONSerialization.jsonObject(with: data ?? Data())) as? [String: Any]
        #expect(json?["nativeWork"] != nil)
        #expect(json?["completion"] == nil)
        let decoded = data.flatMap { try? JSONDecoder().decode(ScriptReport.self, from: $0) }
        #expect(decoded?.nativeWork == report.nativeWork)
        #expect(decoded?.completion == nil)
        #expect(report.completion != nil)
        let completion = report.completion ?? host.completion
        let observers = (0..<3).map { _ in Task { await completion.waitUntilDrained() } }
        observers[0].cancel()
        await driver.nativeRelease.open()
        await driver.shutdownEntered.wait()
        #expect(completion.snapshot.hasOutstandingWork == false)
        #expect(completion.snapshot.pendingCleanup)
        #expect(!completion.snapshot.isDrained)
        #expect(!host.snapshot.isDrained)
        await driver.shutdownRelease.open()
        for observer in observers { await observer.value }
        await completion.waitUntilDrained()
        await host.completion.waitUntilDrained()
        #expect(completion.snapshot.isDrained)
        #expect(host.snapshot.isDrained)
        #expect(completion.snapshot.abandonments.first?.isComplete == true)
        #expect(report.nativeWork?.hasOutstandingWork == true, "JSON and reports remain snapshots")
        #expect(await driver.events == ["prepare", "native entered", "native finished", "shutdown", "closed"])
    }

    @Test func scriptTimeoutKeepsNativeWorkAndPartialFindings() async throws {
        let driver = AbandonmentDriver()
        let nativeTimer = WorkLatch()
        let scriptTimer = WorkLatch()
        let request = request(for: driver)
        let call = Task {
            await nativeTimer.withDeadlineTimer {
                await LoupeScript.$timeoutWait.withValue({ await scriptTimer.wait() }, operation: {
                    await LoupeScript.run(request, timeout: 1)
                })
            }
        }
        await driver.nativeEntered.wait()
        await scriptTimer.open()
        let report = await call.value
        #expect(report.status == .failed)
        #expect(report.error?.contains("timed out after") == true)
        #expect(report.issues.count == 1)
        #expect(report.nativeWork?.abandonments.first?.reason == .callerCancelled)
        #expect(report.nativeWork?.hasOutstandingWork == true)
        await nativeTimer.open()
        await driver.nativeRelease.open()
        await driver.shutdownRelease.open()
        await report.completion?.waitUntilDrained()
        #expect(report.completion?.snapshot.isDrained == true)
    }

    @Test func assertionsSourceOutputAndDiagnosticWordsAreNotAbandonment() async throws {
        for source in [
            "XCTFail(\"request was abandoned\")",
            "print(\"native deadline timed out abandoned\")\nXCTAssertTrue(false)",
            "let abandoned = unknownDeadlineOperation()"
        ] {
            let report = await LoupeScript.run(ScriptRequest(
                source: "import XCUIAutomation\n" + source,
                fileName: "abandoned-deadline-timed-out.swift"))
            #expect(report.status == .failed)
            #expect(report.nativeWork?.abandonments.isEmpty == true)
            #expect(report.nativeWork?.isDrained == true)
            await report.completion?.waitUntilDrained()
        }
        let driver = AbandonmentDriver(mode: .prepareFailure)
        await driver.shutdownRelease.open()
        let report = await LoupeScript.run(request(for: driver))
        #expect(report.error?.contains("request was abandoned") == true)
        #expect(report.nativeWork?.abandonments.isEmpty == true)
        #expect(report.nativeWork?.isDrained == true)
        #expect(await driver.events == ["prepare", "shutdown", "closed"])
    }

    @Test func swallowedNativeErrorStillContributesToScope() async {
        let driver = AbandonmentDriver()
        let timer = WorkLatch()
        let request = request(for: driver, source: """
            import XCUIAutomation
            let app = XCUIApplication()
            print(app.buttons["missing"].exists)
            """)
        let call = Task {
            await timer.withDeadlineTimer {
                await LoupeScript.run(request)
            }
        }
        await driver.nativeEntered.wait()
        await timer.open()
        let report = await call.value
        #expect(report.status == .passed)
        #expect(report.output == "false\n")
        #expect(report.nativeWork?.abandonments.count == 1)
        #expect(report.nativeWork?.hasOutstandingWork == true)
        await driver.nativeRelease.open()
        await driver.shutdownRelease.open()
        await report.completion?.waitUntilDrained()
    }

    @Test func preparationAbandonmentRetainsDriverUntilCleanup() async {
        let driver = AbandonmentDriver(mode: .prepareTimeout)
        let timer = WorkLatch()
        let request = request(for: driver)
        let call = Task {
            await timer.withDeadlineTimer { await LoupeScript.run(request) }
        }
        await driver.nativeEntered.wait()
        await timer.open()
        let report = await call.value
        #expect(report.nativeWork?.hasOutstandingWork == true)
        #expect(await driver.events == ["prepare", "native entered"])
        await driver.nativeRelease.open()
        await driver.shutdownRelease.open()
        await report.completion?.waitUntilDrained()
        #expect(await driver.events == ["prepare", "native entered", "native finished", "shutdown", "closed"])
    }

    @Test(arguments: [false, true])
    func oneShotOwnerAlsoWaitsForNativeDrain(_ prepare: Bool) async {
        let driver = AbandonmentDriver(mode: prepare ? .prepareTimeout : .normal)
        var options = Loupe.Options.default
        options.driverFactory = { _, _ in driver }
        let scope = Deadline.WorkScope()
        let timer = WorkLatch()
        let configured = options
        let call = Task {
            await timer.withDeadlineTimer {
                try? await scope.run {
                    try await Loupe.withDriver(Target(surface: .mac, locator: "fixture"), options: configured) {
                        try await $0.perform(.key("g"))
                    }
                }
            }
        }
        await driver.nativeEntered.wait()
        await timer.open()
        _ = await call.value
        #expect(!scope.snapshot.isDrained)
        #expect(await driver.events == ["prepare", "native entered"])
        await driver.nativeRelease.open()
        await driver.shutdownEntered.wait()
        #expect(!scope.snapshot.isDrained)
        await driver.shutdownRelease.open()
        await scope.completion.waitUntilDrained()
        #expect(await driver.events.suffix(2) == ["shutdown", "closed"])
    }

    @Test(arguments: [false, true])
    func ordinaryOneShotOwnerAwaitsShutdown(_ failsPreparation: Bool) async {
        let driver = AbandonmentDriver(mode: failsPreparation ? .prepareFailure : .normal)
        var options = Loupe.Options.default
        options.driverFactory = { _, _ in driver }
        let configured = options
        let scope = Deadline.WorkScope()
        let call = Task {
            try? await scope.run {
                try await Loupe.withDriver(Target(surface: .mac, locator: "fixture"), options: configured) { _ in 42 }
            }
        }
        await driver.shutdownEntered.wait()
        #expect(!scope.snapshot.rootExited, "ordinary cleanup is awaited before returning")
        #expect(!scope.snapshot.isDrained)
        await driver.shutdownRelease.open()
        #expect(await call.value == (failsPreparation ? nil : 42))
        await scope.completion.waitUntilDrained()
        #expect(scope.snapshot.abandonments.isEmpty)
        #expect(await driver.events == ["prepare", "shutdown", "closed"])
    }
}

private actor AbandonmentDriver: UIDriver {
    enum Mode { case normal, prepareFailure, prepareTimeout }
    nonisolated let targetDescription = "mac:fixture"
    let nativeEntered = WorkLatch()
    let nativeRelease = WorkLatch()
    let shutdownEntered = WorkLatch()
    let shutdownRelease = WorkLatch()
    private(set) var events: [String] = []
    private let mode: Mode
    private let throwsLate: Bool

    init(mode: Mode = .normal, throwsLate: Bool = false) {
        self.mode = mode
        self.throwsLate = throwsLate
    }

    func prepare() async throws {
        events.append("prepare")
        if mode == .prepareFailure { throw LoupeError.failed("request was abandoned") }
        if mode == .prepareTimeout { try await native() }
    }

    func perform(_ action: UIAction) async throws -> ActionResult {
        try await native()
        return ActionResult(message: "done")
    }

    func describe(_ options: DescribeOptions) async throws -> [UINode] {
        try await native()
        return []
    }

    func capture(_ options: CaptureOptions) throws -> Capture { throw LoupeError.unsupported("fixture capture") }

    private func native() async throws {
        try await Deadline.run(seconds: 1, "fixture native operation") { [self] in
            await finishNative()
            if throwsLate { throw LoupeError.failed("late native failure") }
        }
    }

    private func finishNative() async {
        events.append("native entered")
        await nativeEntered.open()
        await nativeRelease.wait()
        events.append("native finished")
    }

    func shutdown() async {
        events.append("shutdown")
        await shutdownEntered.open()
        await shutdownRelease.wait()
        events.append("closed")
    }
}
