import Foundation
import Testing

@testable import LoupeCore

/// Cancellation deliberately does not open this latch: fixtures model native
/// APIs whose completion callbacks still have to arrive after cancellation.
actor WorkLatch {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    nonisolated func withDeadlineTimer<T>(_ body: () async throws -> T) async rethrows -> T {
        try await Deadline.$timerWait.withValue({ await self.wait() }, operation: { try await body() })
    }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@Suite struct DeadlineTests {
    enum FixtureError: Error { case timeout, nativeFailure }

    @Test(arguments: [false, true])
    func abandonmentAndEventualCompletion(_ throwsLate: Bool) async {
        let scope = Deadline.WorkScope()
        let entered = WorkLatch()
        let release = WorkLatch()
        let timer = WorkLatch()
        let call = Task {
            await timer.withDeadlineTimer {
                try? await scope.run {
                    try await Deadline.run(seconds: 1, "native operation") {
                        await entered.open()
                        await release.wait()
                        if throwsLate { throw FixtureError.nativeFailure }
                        return 42
                    }
                }
            }
        }
        await entered.wait()
        await timer.open()
        #expect(await call.value == nil)
        let snapshot = scope.snapshot
        #expect(snapshot.abandonments.count == 1)
        #expect(snapshot.abandonments.first?.reason == .deadlineExceeded)
        #expect(snapshot.abandonments.first?.label == "native operation")
        #expect(snapshot.abandonments.first?.isComplete == false)
        #expect(snapshot.hasOutstandingWork)
        #expect(snapshot.rootExited)
        #expect(!snapshot.isDrained)

        let first = Task { await scope.completion.waitUntilDrained() }
        let cancelled = Task { await scope.completion.waitUntilDrained() }
        cancelled.cancel()
        #expect(!scope.completion.snapshot.isDrained)
        await release.open()
        await first.value
        await cancelled.value
        await scope.completion.waitUntilDrained() // late observer
        #expect(scope.snapshot.isDrained)
        #expect(scope.snapshot.abandonments.first?.isComplete == true)
        #expect(snapshot.abandonments.first?.isComplete == false, "snapshots are immutable")
    }

    @Test func nestedWorkOutlivesOuterDeadline() async {
        let scope = Deadline.WorkScope()
        let innerEntered = WorkLatch()
        let innerReturned = WorkLatch()
        let outerReturned = WorkLatch()
        let release = WorkLatch()
        let timer = WorkLatch()
        let call = Task {
            await timer.withDeadlineTimer {
                try? await scope.run {
                    try await Deadline.run(seconds: 1, "outer") {
                        _ = try? await Deadline.run(seconds: 1, "inner") {
                            await innerEntered.open()
                            await release.wait()
                        }
                        await innerReturned.open()
                    }
                }
            }
            await outerReturned.open()
        }
        await innerEntered.wait()
        await timer.open()
        await outerReturned.wait()
        await innerReturned.wait()
        await call.value
        #expect(!scope.snapshot.isDrained)
        #expect(scope.snapshot.hasOutstandingWork)
        #expect(scope.snapshot.abandonments.contains { $0.label == "inner" && !$0.isComplete })
        await release.open()
        await scope.completion.waitUntilDrained()
        #expect(scope.snapshot.isDrained)
    }

    @Test func survivingProducerCanStartMoreChildren() async {
        let scope = Deadline.WorkScope()
        let entered = WorkLatch()
        let startChildren = WorkLatch()
        let childrenEntered = WorkLatch()
        let releaseChildren = WorkLatch()
        let timer = WorkLatch()
        let call = Task {
            await timer.withDeadlineTimer {
                try? await scope.run {
                    try await Deadline.run(seconds: 1, "outer") {
                        await entered.open()
                        await startChildren.wait()
                        _ = try? await Deadline.run(seconds: 1, "later child") {
                            await childrenEntered.open()
                            await releaseChildren.wait()
                        }
                    }
                }
            }
        }
        await entered.wait()
        await timer.open()
        await call.value
        #expect(!scope.snapshot.isDrained)
        await startChildren.open()
        await childrenEntered.wait()
        #expect(!scope.snapshot.isDrained)
        await releaseChildren.open()
        await scope.completion.waitUntilDrained()
        #expect(scope.snapshot.isDrained)
    }

    @Test func independentCallsAndTwoOutstandingOperations() async {
        let host = Deadline.WorkScope()
        let independent = Deadline.WorkScope()
        let firstScope = Deadline.WorkScope()
        let secondScope = Deadline.WorkScope()
        let entered = [WorkLatch(), WorkLatch()]
        let releases = [WorkLatch(), WorkLatch()]
        let timer = WorkLatch()
        let call = Task {
            await host.run {
                await timer.withDeadlineTimer {
                    async let first: Void? = firstScope.run {
                        try await Deadline.run(seconds: 1, "first") {
                            await entered[0].open()
                            await releases[0].wait()
                        }
                    }
                    async let second: Void? = secondScope.run {
                        try await Deadline.run(seconds: 1, "second") {
                            await entered[1].open()
                            await releases[1].wait()
                        }
                    }
                    _ = await (try? first, try? second)
                }
            }
        }
        await entered[0].wait()
        await entered[1].wait()
        await independent.run {}
        #expect(independent.snapshot.isDrained)
        #expect(independent.snapshot.abandonments.isEmpty)
        await timer.open()
        await call.value
        #expect(host.snapshot.abandonments.count == 2)
        await releases[0].open()
        await firstScope.completion.waitUntilDrained()
        #expect(!host.snapshot.isDrained)
        await releases[1].open()
        await host.completion.waitUntilDrained()
        #expect(host.snapshot.isDrained)
    }

    @Test func customErrorsAndCallerCancellation() async {
        for cancel in [false, true] {
            let scope = Deadline.WorkScope()
            let entered = WorkLatch()
            let release = WorkLatch()
            let timer = WorkLatch()
            let call = Task {
                await timer.withDeadlineTimer {
                    do {
                        try await scope.run {
                            try await Deadline.run(seconds: 1, timeoutError: { FixtureError.timeout }, {
                                await entered.open()
                                await release.wait()
                            })
                        }
                        Issue.record("expected deadline or cancellation")
                    } catch {
                        if cancel { #expect(error is CancellationError) } else {
                            #expect(error as? FixtureError == .timeout)
                        }
                    }
                }
            }
            await entered.wait()
            if cancel { call.cancel() } else { await timer.open() }
            await call.value
            #expect(scope.snapshot.abandonments.first?.reason == (cancel ? .callerCancelled : .deadlineExceeded))
            await release.open()
            await timer.open()
            await scope.completion.waitUntilDrained()
        }
    }

}

extension DeadlineTests {
    @Test func rootMustExitBeforeAnEmptyScopeDrains() async {
        let scope = Deadline.WorkScope()
        let entered = WorkLatch()
        let release = WorkLatch()
        let call = Task {
            await scope.run {
                await entered.open()
                await release.wait()
            }
        }
        await entered.wait()
        #expect(scope.snapshot.outstandingOperationIDs.isEmpty)
        #expect(!scope.snapshot.rootExited)
        #expect(!scope.snapshot.isDrained)
        await release.open()
        await call.value
        await scope.completion.waitUntilDrained()
    }

    @Test func concurrentScopesKeepSeparateHistoriesAndCompletion() async {
        let scopes = [Deadline.WorkScope(), Deadline.WorkScope()]
        let entered = [WorkLatch(), WorkLatch()]
        let releases = [WorkLatch(), WorkLatch()]
        let timer = WorkLatch()
        let calls = scopes.enumerated().map { index, scope in
            Task {
                await timer.withDeadlineTimer {
                    try? await scope.run {
                        try await Deadline.run(seconds: 1, "independent \(index)") {
                            await entered[index].open()
                            await releases[index].wait()
                        }
                    }
                }
            }
        }
        await entered[0].wait()
        await entered[1].wait()
        await timer.open()
        for call in calls { await call.value }
        #expect(scopes[0].snapshot.abandonments.map(\.label) == ["independent 0"])
        #expect(scopes[1].snapshot.abandonments.map(\.label) == ["independent 1"])
        await releases[0].open()
        await scopes[0].completion.waitUntilDrained()
        #expect(!scopes[1].snapshot.isDrained)
        await releases[1].open()
        await scopes[1].completion.waitUntilDrained()
    }

    @Test func operationLabelsAreRedacted() async throws {
        let secret = "scope-secret-\(UUID())"
        let label = try EnvironmentInterpolation.expand("reading {{TOKEN}}", environment: ["TOKEN": secret])
        let scope = Deadline.WorkScope()
        let entered = WorkLatch()
        let release = WorkLatch()
        let timer = WorkLatch()
        let call = Task {
            await timer.withDeadlineTimer {
                try? await scope.run {
                    try await Deadline.run(seconds: 1, label) {
                        await entered.open()
                        await release.wait()
                    }
                }
            }
        }
        await entered.wait()
        await timer.open()
        await call.value
        #expect(scope.snapshot.abandonments.first?.label == "reading ••••")
        await release.open()
        await scope.completion.waitUntilDrained()
    }

    @Test func normalResultsDoNotEvaluateTimeoutFactory() async throws {
        let timer = WorkLatch()
        let scope = Deadline.WorkScope()
        try await timer.withDeadlineTimer {
            try await scope.run {
                let value = try await Deadline.run(seconds: 1, timeoutError: {
                    Issue.record("losing timer must not construct an error")
                    return FixtureError.timeout
                }, { 42 })
                #expect(value == 42)
                do {
                    try await Deadline.run(seconds: 1, "ordinary failure") { throw FixtureError.nativeFailure }
                } catch { #expect(error as? FixtureError == .nativeFailure) }
                // Compile legacy calls, including a disabled deadline and CallTrace.
                #expect(try await Deadline.run(seconds: 0, "inline") { 7 } == 7)
                #expect(try await CallTrace.run("legacy", seconds: nil) { 8 } == 8)
            }
        }
        await timer.open()
        await scope.completion.waitUntilDrained()
        #expect(scope.snapshot.abandonments.isEmpty)
    }

    /// The abandoned body is still listed as outstanding, so the message must
    /// not tell the caller that nothing is left running.
    @Test func labelledTimeoutSaysNativeWorkMayStillRun() async {
        let scope = Deadline.WorkScope()
        let entered = WorkLatch()
        let release = WorkLatch()
        let timer = WorkLatch()
        let call = Task {
            await timer.withDeadlineTimer {
                do {
                    try await scope.run {
                        try await Deadline.run(seconds: 30, "reading this window's element tree") {
                            await entered.open()
                            await release.wait()
                        }
                    }
                    return nil as String?
                } catch { return error.localizedDescription }
            }
        }
        await entered.wait()
        await timer.open()
        let message = await call.value ?? ""
        #expect(message.hasPrefix("reading this window's element tree did not answer within 30s"))
        #expect(!message.contains("nothing is stuck"))
        #expect(message.contains("The caller stopped waiting; native work may still be running."))
        #expect(message.contains("Use Deadline.WorkScope completion before reusing native resources."))
        #expect(scope.snapshot.hasOutstandingWork)
        await release.open()
        await scope.completion.waitUntilDrained()
    }

    @Test func timeoutSuccessCancellationRaces() async {
        for _ in 0..<40 {
            let scope = Deadline.WorkScope()
            let entered = WorkLatch()
            let release = WorkLatch()
            let timer = WorkLatch()
            let call = Task {
                await timer.withDeadlineTimer {
                    try? await scope.run {
                        try await Deadline.run(seconds: 1, "racing") {
                            await entered.open()
                            await release.wait()
                        }
                    }
                }
            }
            await entered.wait()
            async let work: Void = release.open()
            async let clock: Void = timer.open()
            call.cancel()
            _ = await (work, clock, call.value)
            await scope.completion.waitUntilDrained()
            #expect(scope.snapshot.isDrained)
            #expect(scope.snapshot.abandonments.count <= 1)
            #expect(scope.snapshot.abandonments.allSatisfy { $0.isComplete })
        }
    }
}

@Suite("Detached native threads")
struct DetachedThreadTests {
    @Test("a detached native thread stays outstanding in its scope until it returns")
    func detachedThreadIsTracked() async {
        let scope = Deadline.WorkScope()
        let release = DispatchSemaphore(value: 0)
        await scope.run {
            Deadline.detachThread("blocked call") { release.wait() }
        }
        #expect(scope.snapshot.hasOutstandingWork)
        #expect(!scope.snapshot.isDrained)
        release.signal()
        await scope.completion.waitUntilDrained()
        #expect(scope.snapshot.isDrained)
    }
}
