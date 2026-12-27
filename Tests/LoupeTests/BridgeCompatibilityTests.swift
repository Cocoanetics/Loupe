import Foundation
import Testing

@testable import LoupeSim

@Suite("Bridge compatibility and passive reuse", .serialized)
struct BridgeCompatibilityTests {
    @Test func oldAndMissingContracts() throws {
        for raw in [
            #"{"bundleID":"remembered.app"}"#,
            #"{"bundleID":"","protocolVersion":1,"capabilities":["orientation","state","passive-selection"]}"#,
            #"{"bundleID":"","protocolVersion":2,"capabilities":[]}"#
        ] {
            #expect(try !JSONDecoder().decode(Bridge.Health.self, from: Data(raw.utf8)).compatible)
        }
        var health = Self.health()
        #expect(health.compatible)
        health.runnerRevision = "old-compiled-runner"
        #expect(!health.compatible)
        health = Self.health()
        health.capabilities = ["orientation", "state"]
        #expect(!health.compatible)
    }

    @Test func persistedAndMemoryReuseUseAuthenticatedHealth() async throws {
        for memory in [false, true] {
            let registry = try Self.registry()
            defer { try? FileManager.default.removeItem(at: registry) }
            try Bridge.save(Self.descriptor("phone", app: "remembered.app"), registry: registry)
            let requests = Locked<[String]>([])
            let health = try JSONEncoder().encode(Self.health(bundleID: "remembered.app"))
            BridgeTestProtocol.handler.value = { request in
                #expect(request.value(forHTTPHeaderField: "x-loupe-token") == "secret")
                #expect(request.httpMethod == "POST")
                requests.value += [request.url!.path]
                return (200, health)
            }
            let bridge = Self.bridge(port: 1001)
            var operations = Bridge.LifecycleOperations()
            operations.health = { candidate in
                var candidate = candidate
                candidate.session = bridge.session
                return try await candidate.health()
            }
            operations.replace = { _, _ in
                Issue.record("compatible runner replaced")
                return bridge
            }
            let reused = try await Bridge.compatibleLive(
                for: "phone", cached: memory ? bridge : nil, registry: registry, operations: operations)
            #expect(reused.port == 1001)
            #expect(requests.value == ["/health"])
            #expect(try Bridge.load("phone", registry: registry).runnerRevision == Bridge.runnerRevision)
        }
    }

    @Test func incompatibleRecoveryMigratesDescriptorsAndIsolatesDevices() async throws {
        for memory in [false, true] {
            for contract in ["legacy", "missing-capability", "stale-revision", "v2", "missing-display-context"] {
                let registry = try Self.registry()
                defer { try? FileManager.default.removeItem(at: registry) }
                let legacy = Self.descriptor("phone", app: "remembered.app")
                try Bridge.save(legacy, registry: registry)
                try Bridge.save(Self.descriptor("tablet", app: "tablet.app"), registry: registry)
                let tabletURL = registry.appendingPathComponent("tablet.json")
                let tabletBefore = try Data(contentsOf: tabletURL)
                let stale = try Self.staleHealth(contract)
                let fresh = try JSONEncoder().encode(Self.health())
                let requests = Locked<[String]>([])
                BridgeTestProtocol.handler.value = { request in
                    #expect(request.value(forHTTPHeaderField: "x-loupe-token") == "secret")
                    let path = request.url!.path
                    requests.value += ["\(request.url!.port!):\(path)"]
                    if path == "/select" {
                        let data = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
                        let body = try JSONSerialization.jsonObject(with: data) as? [String: String]
                        #expect(body?["bundleID"] == "remembered.app")
                        return (200, Data(#"{"ok":true}"#.utf8))
                    }
                    return (200, request.url!.port == 1001 ? stale : fresh)
                }
                var replaced: [String] = []
                var operations = Bridge.LifecycleOperations()
                operations.health = { candidate in
                    var candidate = candidate
                    candidate.session = Self.session()
                    return try await candidate.health()
                }
                operations.replace = { udid, validate in
                    replaced.append(udid)
                    let replacement = Self.bridge(port: 1002)
                    try await validate(replacement)
                    return replacement
                }
                let bridge = try await Bridge.compatibleLive(
                    for: "phone", cached: memory ? Self.bridge(port: 1001) : nil,
                    registry: registry, operations: operations)
                #expect(bridge.port == 1002)
                #expect(replaced == ["phone"])
                #expect(requests.value == ["1001:/health", "1002:/health", "1002:/select"])
                let migrated = try Bridge.load("phone", registry: registry)
                #expect(migrated.app == legacy.app)
                #expect(migrated.needsXcodebuild == legacy.needsXcodebuild)
                #expect(migrated.runnerRevision == Bridge.runnerRevision)
                #expect(try Data(contentsOf: tabletURL) == tabletBefore)
            }
        }
    }

    @Test func failedRecoveryIsActionableAndPreservesSelection() async throws {
        let registry = try Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        try Bridge.save(Self.descriptor("phone", app: "remembered.app"), registry: registry)
        let before = try Data(contentsOf: registry.appendingPathComponent("phone.json"))
        var operations = Bridge.LifecycleOperations()
        operations.health = { _ in Bridge.Health(bundleID: "", protocolVersion: nil) }
        operations.replace = { _, validate in
            let replacement = Self.bridge(port: 1002)
            try await validate(replacement)
            return replacement
        }
        do {
            _ = try await Bridge.compatibleLive(for: "phone", registry: registry, operations: operations)
            Issue.record("incompatible replacement accepted")
        } catch {
            #expect(String(describing: error).contains("Rebuild Loupe"))
        }
        #expect(try Data(contentsOf: registry.appendingPathComponent("phone.json")) == before)
    }

    @Test(arguments: ["unreachable", "incompatible", "same-port-new-token", "timed-out"])
    func persistedBridgeSurvivesStaleMemoryCache(_ scenario: String) async throws {
        let registry = try Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        var descriptor = Self.descriptor("phone", app: "remembered.app")
        descriptor.port = scenario == "same-port-new-token" ? 1001 : 1002
        descriptor.runnerRevision = Bridge.runnerRevision
        try Bridge.save(descriptor, registry: registry)
        try Bridge.save(Self.descriptor("tablet", app: "tablet.app"), registry: registry)
        let phoneURL = registry.appendingPathComponent("phone.json")
        let tabletURL = registry.appendingPathComponent("tablet.json")
        let phoneBefore = try Data(contentsOf: phoneURL)
        let tabletBefore = try Data(contentsOf: tabletURL)
        let fresh = try JSONEncoder().encode(Self.health(bundleID: "remembered.app"))
        let requests = Locked<[String]>([])
        BridgeTestProtocol.handler.value = { request in
            #expect(request.url!.path == "/health")
            let stale = request.value(forHTTPHeaderField: "x-loupe-token") == "stale"
            requests.value += [stale ? "cached" : "persisted"]
            if stale {
                if scenario == "unreachable" { throw URLError(.cannotConnectToHost) }
                if scenario == "timed-out" { throw URLError(.timedOut) }
                return (200, Data(#"{"bundleID":""}"#.utf8))
            }
            return (200, fresh)
        }
        var operations = Bridge.LifecycleOperations()
        operations.health = { candidate in
            var candidate = candidate
            candidate.session = Self.session()
            return try await candidate.health()
        }
        operations.replace = { _, _ in
            Issue.record("healthy persisted runner must not be replaced")
            return Self.bridge(port: 1003)
        }
        let cached = Bridge(udid: "phone", port: 1001, token: "stale", session: Self.session())
        let reused = try await Bridge.compatibleLive(
            for: "phone", cached: cached, registry: registry, operations: operations)
        #expect(reused.port == descriptor.port)
        #expect(reused.token == descriptor.token)
        #expect(requests.value == ["cached", "persisted"])
        #expect(try Data(contentsOf: phoneURL) == phoneBefore)
        #expect(try Data(contentsOf: tabletURL) == tabletBefore)
    }
}

extension BridgeCompatibilityTests {
    @Test func selectionFailurePreservesReusableBridge() async throws {
        let registry = try Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        var descriptor = Self.descriptor("phone", app: "remembered.app")
        descriptor.runnerRevision = Bridge.runnerRevision
        try Bridge.save(descriptor, registry: registry)
        let descriptorURL = registry.appendingPathComponent("phone.json")
        let before = try Data(contentsOf: descriptorURL)
        let bridge = Self.bridge(port: descriptor.port)
        var selections: [String] = []
        var operations = Bridge.LifecycleOperations()
        operations.health = { _ in Self.health() }
        operations.replace = { _, _ in
            Issue.record("a selection failure must not replace a healthy shared runner")
            return bridge
        }
        operations.select = { _, app in
            selections.append(app)
            throw URLError(.cannotConnectToHost)
        }

        do {
            _ = try await Bridge.compatibleLive(
                for: "phone", cached: bridge, registry: registry, operations: operations)
            Issue.record("failed selection unexpectedly succeeded")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        }

        #expect(selections == ["remembered.app"])
        #expect(try Data(contentsOf: descriptorURL) == before)
    }

    @Test func compiledProductRevisionIsRequired() throws {
        let registry = try Self.registry()
        defer { try? FileManager.default.removeItem(at: registry) }
        let app = registry.appendingPathComponent("Debug-iphonesimulator/LoupeBridgeUITests-Runner.app")
        let binary = app.appendingPathComponent("PlugIns/LoupeBridgeUITests.xctest/LoupeBridgeUITests")
        try FileManager.default.createDirectory(
            at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(!Bridge.productIsCompatible(app))
        try Data().write(to: registry.appendingPathComponent("plan.xctestrun"))
        try Data("stale compiled executable".utf8).write(to: binary)
        #expect(!Bridge.productIsCompatible(app))
        #expect(Bridge.cachedRunner(in: registry) == nil)
        try Data(Bridge.runnerRevision.utf8).write(to: binary)
        #expect(Bridge.productIsCompatible(app))
        #expect(Bridge.cachedRunner(in: registry)?.path == app.path)
        #expect(Bridge.productsRoot.lastPathComponent == Bridge.runnerRevision)
    }

    @Test func transportUsesDeadlineAndDecodesActualReadback() async throws {
        let state = SimulatorOrientationTests.state("portrait")
        let wire = try JSONEncoder().encode(SimulatorOrientationResult(requested: nil, prior: nil, observed: state))
        BridgeTestProtocol.handler.value = { request in
            #expect(request.url!.path == "/state")
            #expect(request.timeoutInterval > 0 && request.timeoutInterval <= 5)
            #expect(request.value(forHTTPHeaderField: "x-loupe-token") == "secret")
            return (200, wire)
        }
        let result = try await Self.bridge(port: 1001).orientation(nil, timeout: 5)
        #expect(result.observed == state)
        BridgeTestProtocol.handler.value = { _ in (403, Data(#"{"error":"bad or missing token"}"#.utf8)) }
        do {
            _ = try await Self.bridge(port: 1001).orientation(nil, timeout: 5)
            Issue.record("unauthenticated response accepted")
        } catch let error as SimulatorOrientationError {
            #expect(error.message.contains("bad or missing token"))
        }
    }

    @Test func stalledTransportHasAbsoluteDeadline() async throws {
        BridgeTestProtocol.handler.value = { _ in (0, Data()) }
        let clock = ContinuousClock()
        let start = clock.now
        do {
            _ = try await Self.bridge(port: 1001).orientation(nil, timeout: 0.1)
            Issue.record("stalled readback succeeded")
        } catch let error as SimulatorOrientationError {
            #expect(error.lastObserved == nil)
        }
        #expect(start.duration(to: clock.now) < .seconds(10))
    }

    private static func registry() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-compatibility-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func health(bundleID: String = "") -> Bridge.Health {
        Bridge.Health(bundleID: bundleID, protocolVersion: Bridge.protocolVersion,
                      capabilities: Array(Bridge.requiredCapabilities), runnerRevision: Bridge.runnerRevision)
    }

    private static func staleHealth(_ contract: String) throws -> Data {
        if contract == "legacy" { return Data(#"{"bundleID":"remembered.app"}"#.utf8) }
        var health = health()
        if contract == "missing-capability" { health.capabilities = ["state"] }
        if contract == "v2" { health.protocolVersion = 2 }
        if contract == "missing-display-context" {
            health.capabilities = Array(Bridge.requiredCapabilities.subtracting(["display-context"]))
        }
        if contract == "stale-revision" { health.runnerRevision = "stale" }
        return try JSONEncoder().encode(health)
    }

    private static func descriptor(_ udid: String, app: String) -> Bridge.Descriptor {
        Bridge.Descriptor(udid: udid, port: 1001, token: "secret", startedAt: Date(),
                          app: app, needsXcodebuild: true)
    }

    private static func bridge(port: UInt16) -> Bridge {
        Bridge(udid: "phone", port: port, token: "secret", session: session())
    }

    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BridgeTestProtocol.self]
        return URLSession(configuration: configuration)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}

private final class BridgeTestProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, Data)
    static let handler = Locked<Handler?>(nil)

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler.value!(request)
            if status == 0 { return } // Simulate a connected runner that never replies.
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}
}
