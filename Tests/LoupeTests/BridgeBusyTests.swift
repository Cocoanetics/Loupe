import Foundation
import Testing

@testable import LoupeSim

@Suite("Busy bridge recovery", .serialized)
struct BridgeBusyTests {
    @Test(arguments: [false, true])
    func cancelledHealthDoesNotReplace(_ urlCancellation: Bool) async throws {
        let registry = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-cancelled-\(UUID())")
        defer { try? FileManager.default.removeItem(at: registry) }
        let bridge = Bridge(udid: "phone", port: 1001, token: "test")
        var operations = Bridge.LifecycleOperations()
        operations.health = { _ in
            if urlCancellation { throw URLError(.cancelled) }
            throw CancellationError()
        }
        operations.replace = { _, _ in
            Issue.record("cancellation must not replace a runner")
            return bridge
        }
        do {
            _ = try await Bridge.compatibleLive(
                for: "phone", cached: bridge, registry: registry, operations: operations)
            Issue.record("cancelled health accepted")
        } catch is CancellationError {
            #expect(!urlCancellation)
        } catch let error as URLError {
            #expect(urlCancellation && error.code == .cancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: registry.path))
    }

    @Test(arguments: [false, true])
    func healthTimeoutPreservesRunningOperation(_ cached: Bool) async throws {
        let server = SerialBridgeFixture()
        BusyBridgeProtocol.server.value = server
        defer { BusyBridgeProtocol.server.value = nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BusyBridgeProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let bridge = Bridge(udid: "phone", port: 1001, token: "test", session: session)
        let registry = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-busy-\(UUID())")
        defer { try? FileManager.default.removeItem(at: registry) }
        try Bridge.save(.init(udid: "phone", port: 1001, token: "test", startedAt: Date(),
                              app: "test.app", runnerRevision: Bridge.runnerRevision), registry: registry)
        let descriptorURL = registry.appendingPathComponent("phone.json")
        let before = try Data(contentsOf: descriptorURL)
        let launch = Task { try await bridge.attach(bundleID: "test.app", restart: true) }
        await server.waitForLaunch()
        var operations = Bridge.LifecycleOperations()
        operations.health = { candidate in
            var candidate = candidate
            candidate.session = session
            // Exercise the real transport deadline without a five-second test delay.
            return try await candidate.health(timeout: 0.05)
        }
        operations.replace = { _, _ in
            Issue.record("a health timeout must not replace a possibly busy runner")
            return bridge
        }
        do {
            _ = try await Bridge.compatibleLive(
                for: "phone", cached: cached ? bridge : nil, registry: registry, operations: operations)
            Issue.record("unverified busy runner accepted")
        } catch {
            #expect(String(describing: error).contains("may be busy"))
        }
        server.finishLaunch()
        #expect(try await launch.value)
        #expect(try Data(contentsOf: descriptorURL) == before)
    }
}

/// Holds launch open and queues health behind it, matching the native server's serial handler.
private final class SerialBridgeFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var launch: BusyBridgeProtocol?
    private var launchWaiter: CheckedContinuation<Void, Never>?
    private var queuedHealth: [BusyBridgeProtocol] = []

    func handle(_ connection: BusyBridgeProtocol) {
        lock.withLock {
            if connection.request.url?.path == "/launch" {
                launch = connection
                launchWaiter?.resume()
                launchWaiter = nil
            } else {
                queuedHealth.append(connection)
            }
        }
    }

    func waitForLaunch() async {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if launch != nil { continuation.resume() } else { launchWaiter = continuation }
            }
        }
    }

    func finishLaunch() {
        let connections = lock.withLock {
            let connections = [launch].compactMap { $0 } + queuedHealth
            launch = nil
            queuedHealth.removeAll()
            return connections
        }
        for connection in connections { connection.reply(["ok": true]) }
    }
}

private final class BusyBridgeProtocol: URLProtocol, @unchecked Sendable {
    static let server = Locked<SerialBridgeFixture?>(nil)
    private let stopped = Locked(false)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.server.value?.handle(self)
    }
    override func stopLoading() { stopped.value = true }

    func reply(_ json: [String: Any]) {
        guard !stopped.value else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: json) else {
            Issue.record("could not encode fixture response")
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
