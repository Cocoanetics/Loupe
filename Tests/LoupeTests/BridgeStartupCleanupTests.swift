import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("Bridge startup ownership")
struct BridgeStartupCleanupTests {
    @Test(arguments: [false, true])
    func failedReadinessStopsOnlyItsHost(_ throwingProbe: Bool) async throws {
        let registry = Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        try Bridge.save(Self.descriptor("tablet", app: "tablet.app"), registry: registry)
        let otherURL = registry.appendingPathComponent("tablet.json")
        let otherBefore = try Data(contentsOf: otherURL)
        let host = Bridge.DetachedHost(pid: 1001)
        let otherHost = Bridge.DetachedHost(pid: 1002)
        let terminated = Locked<[Bridge.DetachedHost]>([])
        var operations = Self.operations(host: host, terminated: terminated)
        operations.answers = { bridge, timeout in
            #expect(bridge.udid == "phone")
            #expect(timeout == 0.001)
            if throwingProbe { throw URLError(.cannotConnectToHost) }
            return false
        }

        do {
            _ = try await Bridge.start(
                on: "phone", registry: registry, operations: operations, readinessTimeout: 0.001)
            Issue.record("a failed readiness probe accepted a bridge")
        } catch LoupeError.timeout(let message) {
            #expect(message.contains("simulator bridge did not answer"))
        }

        #expect(terminated.value.count == 1)
        #expect(terminated.value.first === host)
        #expect(!terminated.value.contains { $0 === otherHost })
        #expect(try Data(contentsOf: otherURL) == otherBefore)
        #expect(!FileManager.default.fileExists(atPath: registry.appendingPathComponent("phone.json").path))
    }

    @Test(arguments: [false, true])
    func cancellationWaitsForCleanupEvenIfProbeReportsReady(_ reportsReady: Bool) async throws {
        let registry = Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        let host = Bridge.DetachedHost(pid: 1001)
        let terminated = Locked<[Bridge.DetachedHost]>([])
        let probeEntered = StartupGate()
        let finishProbe = StartupGate()
        let cleanupOrFinish = StartupGate()
        let finishCleanup = StartupGate()
        let finished = Locked(false)
        var operations = Self.operations(host: host, terminated: terminated)
        operations.answers = { _, _ in
            await probeEntered.open()
            await finishProbe.wait()
            if !reportsReady { try Task.checkCancellation() }
            return reportsReady
        }
        operations.terminate = { host in
            terminated.withLock { $0.append(host) }
            await cleanupOrFinish.open()
            await finishCleanup.wait()
        }
        let configured = operations
        let startup = Task {
            let result: Result<Bridge, Error>
            do {
                result = .success(try await Bridge.start(
                    on: "phone", registry: registry, operations: configured))
            } catch {
                result = .failure(error)
            }
            finished.value = true
            await cleanupOrFinish.open()
            return result
        }

        await probeEntered.wait()
        startup.cancel()
        await finishProbe.open()
        // Either cleanup starts or the startup returns. Observing both avoids
        // hanging the regression test if cleanup is accidentally removed.
        await cleanupOrFinish.wait()
        #expect(!finished.value)
        #expect(terminated.value.count == 1)
        #expect(terminated.value.first === host)
        await finishCleanup.open()
        let result = await startup.value
        switch result {
            case .failure(is CancellationError): break
            default: Issue.record("cancelled startup did not propagate CancellationError")
        }
        #expect(!FileManager.default.fileExists(atPath: registry.path))
    }

    @Test func successfulReadinessRetainsHostAndAppSelection() async throws {
        let registry = Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        try Bridge.save(Self.descriptor("phone", app: "remembered.app"), registry: registry)
        let host = Bridge.DetachedHost(pid: 1001)
        let terminated = Locked<[Bridge.DetachedHost]>([])
        let operations = Self.operations(host: host, terminated: terminated)

        let bridge = try await Bridge.start(on: "phone", registry: registry, operations: operations)

        #expect(terminated.value.isEmpty)
        let saved = try Bridge.load("phone", registry: registry)
        #expect(saved.port == bridge.port)
        #expect(saved.token == bridge.token)
        #expect(saved.app == "remembered.app")
        #expect(saved.runnerRevision == Bridge.runnerRevision)
    }

    @Test func retryLaunchesAfterFailedHostHasStopped() async throws {
        let registry = Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        let first = Bridge.DetachedHost(pid: 1001)
        let second = Bridge.DetachedHost(pid: 1002)
        let terminated = Locked<[Bridge.DetachedHost]>([])
        let launches = Locked(0)
        var operations = Self.operations(host: first, terminated: terminated)
        operations.launch = { _ in
            let attempt = launches.withLock { count in
                count += 1
                return count
            }
            if attempt == 1 { return first }
            #expect(terminated.value.count == 1)
            #expect(terminated.value.first === first)
            return second
        }
        operations.answers = { _, _ in launches.value == 2 }

        do {
            _ = try await Bridge.start(
                on: "phone", registry: registry, operations: operations, readinessTimeout: 0.001)
            Issue.record("first startup unexpectedly succeeded")
        } catch LoupeError.timeout { }
        let bridge = try await Bridge.start(on: "phone", registry: registry, operations: operations)

        #expect(launches.value == 2)
        #expect(terminated.value.count == 1)
        #expect(terminated.value.first === first)
        #expect(!terminated.value.contains { $0 === second })
        #expect(try Bridge.load("phone", registry: registry).token == bridge.token)
    }

    @Test func registryWriteFailureKeepsEstablishedHost() async throws {
        let registry = Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        // A regular file makes saving a descriptor fail after health succeeds.
        try Data().write(to: registry)
        let host = Bridge.DetachedHost(pid: 1001)
        let terminated = Locked<[Bridge.DetachedHost]>([])
        let operations = Self.operations(host: host, terminated: terminated)

        await #expect(throws: CocoaError.self) {
            _ = try await Bridge.start(on: "phone", registry: registry, operations: operations)
        }

        #expect(terminated.value.isEmpty)
    }

    private static func registry() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("loupe-startup-\(UUID())")
    }

    private static func descriptor(_ udid: String, app: String) -> Bridge.Descriptor {
        .init(udid: udid, port: 1001, token: "previous", startedAt: Date(), app: app)
    }

    private static func operations(
        host: Bridge.DetachedHost, terminated: Locked<[Bridge.DetachedHost]>
    ) -> Bridge.StartupOperations {
        var operations = Bridge.StartupOperations()
        operations.prepare = { _ in }
        operations.launch = { _ in host }
        operations.terminate = { host in terminated.withLock { $0.append(host) } }
        operations.answers = { _, _ in true }
        return operations
    }
}

/// A one-shot signal; cancellation deliberately does not bypass cleanup gates.
private actor StartupGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
