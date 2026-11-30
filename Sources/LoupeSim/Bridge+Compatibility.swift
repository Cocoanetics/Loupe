import Foundation
import LoupeCore

extension Bridge {
    // Must match the literal compiled into BridgeServer.swift. Bump when the runner changes.
    static let runnerRevision = "loupe-orientation-state-20261130-1"
    static let protocolVersion = 2
    static let requiredCapabilities: Set<String> = ["orientation", "state", "passive-selection"]

    struct Health: Codable, Sendable {
        var bundleID: String
        var protocolVersion: Int?
        var capabilities: [String]?
        var runnerRevision: String?

        var compatible: Bool {
            protocolVersion == Bridge.protocolVersion
                && runnerRevision == Bridge.runnerRevision
                && Bridge.requiredCapabilities.isSubset(of: Set(capabilities ?? []))
        }
    }

    /// Lifecycle seams keep recovery tests on the production decision path.
    struct LifecycleOperations {
        var health: (Bridge) async throws -> Health = { try await $0.health() }
        var replace: (String) async throws -> Bridge = { udid in
            let app = try await runnerApp(for: udid)
            try await install(app, on: udid)
            return try await start(on: udid)
        }
        var select: (Bridge, String) async throws -> Void = { try await $0.select(bundleID: $1) }
    }

    /// Validate both persisted and in-memory runners. Only explicit launch/activate may foreground an app.
    static func compatibleLive(
        for udid: String, cached: Bridge? = nil, registry: URL = root,
        operations: LifecycleOperations = LifecycleOperations()
    ) async throws -> Bridge {
        let descriptor = try? load(udid, registry: registry)
        var candidates = [cached].compactMap { $0 }.filter { $0.udid == udid }
        if let descriptor, !candidates.contains(where: { $0.port == descriptor.port && $0.token == descriptor.token }) {
            candidates.append(Bridge(udid: udid, port: descriptor.port, token: descriptor.token))
        }
        // Another process may have replaced the cached runner and persisted a new
        // endpoint. Try each distinct port/token pair before disrupting that session.
        for candidate in candidates {
            guard let health = try? await operations.health(candidate), health.compatible else { continue }
            if let app = descriptor?.app, health.bundleID != app {
                try await operations.select(candidate, app)
            }
            if var descriptor, descriptor.runnerRevision != runnerRevision {
                descriptor.runnerRevision = runnerRevision
                try save(descriptor, registry: registry)
            }
            return candidate
        }
        do {
            let bridge = try await operations.replace(udid)
            let health = try await operations.health(bridge)
            guard health.compatible else {
                throw LoupeError.unsupported("runner protocol, capabilities or compiled revision do not match")
            }
            if let app = descriptor?.app { try await operations.select(bridge, app) }
            // Preserve every legacy field, scoped to this device alone.
            var updated = descriptor ?? Descriptor(
                udid: udid, port: bridge.port, token: bridge.token, startedAt: Date())
            updated.port = bridge.port
            updated.token = bridge.token
            updated.startedAt = Date()
            updated.runnerRevision = runnerRevision
            try save(updated, registry: registry)
            return bridge
        } catch {
            throw LoupeError.unsupported(
                "cannot recover a compatible simulator bridge for \(udid): \(error). "
                    + "Rebuild Loupe and Bridge/LoupeBridge.xcodeproj from the same checkout, then retry. "
                    + "The remembered app selection is retained; do not erase ~/.loupe.")
        }
    }

    /// Inspect the compiled test executable, not a host-written version stamp or the runner shell.
    static func productIsCompatible(_ app: URL) -> Bool {
        let executable = app.appendingPathComponent(
            "PlugIns/LoupeBridgeUITests.xctest/LoupeBridgeUITests")
        guard let data = try? Data(contentsOf: executable, options: .mappedIfSafe) else { return false }
        return data.range(of: Data(runnerRevision.utf8)) != nil
    }

    static func cachedRunner(in products: URL) -> URL? {
        let app = products.appendingPathComponent("Debug-iphonesimulator/LoupeBridgeUITests-Runner.app")
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: products, includingPropertiesForKeys: nil)) ?? []
        guard productIsCompatible(app), entries.contains(where: { $0.pathExtension == "xctestrun" }) else {
            return nil
        }
        return app
    }
}
