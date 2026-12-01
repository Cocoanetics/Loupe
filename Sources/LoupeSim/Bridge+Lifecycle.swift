import Foundation
import LoupeCore

extension Bridge {

    /// Get a live bridge for a device, reusing one if it is already answering.
    ///
    /// Three costs, in increasing order and each paid at most once: building the
    /// runner (~8 s, ever, cached in `~/.loupe/bridge`), installing it on a
    /// device (~0.5 s, once per device), and starting a session (~3 s warm).
    /// A second `loupe` invocation against the same device pays none of them.
    /// Do not call during a finite native audit: that test must own the device's
    /// sole XCTest session through window setup, inputs, captures and restoration.
    static func live(for udid: String, cached: Bridge? = nil) async throws -> Bridge {
        try await compatibleLive(for: udid, cached: cached)
    }

    // MARK: - Building

    /// The prebuilt runner, built on first use and then cached.
    ///
    /// Products and build scratch are revision-scoped. An explicit DerivedData
    /// override lets callers keep build output in their managed build directory.
    static var productsRoot: URL {
        root.appendingPathComponent("Products/\(runnerRevision)", isDirectory: true)
    }

    static var buildScratch: URL {
        if let path = ProcessInfo.processInfo.environment["LOUPE_BRIDGE_DERIVED_DATA"] {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return root.appendingPathComponent("Build/\(runnerRevision)", isDirectory: true)
    }

    static func runnerApp(for udid: String) async throws -> URL {
        let cached = productsRoot
            .appendingPathComponent("Debug-iphonesimulator/LoupeBridgeUITests-Runner.app")
        if let cached = cachedRunner(in: productsRoot) { return cached }

        guard let project = projectURL() else {
            throw LoupeError.failed(
                "cannot find the bridge Xcode project — expected Bridge/LoupeBridge.xcodeproj "
                    + "beside the Loupe package")
        }
        let scratch = buildScratch
        let build = try await runTool(
            "xcodebuild",
            [
                "build-for-testing",
                "-project", project.path,
                "-scheme", "LoupeBridge",
                "-destination", "platform=iOS Simulator,id=\(udid)",
                "-derivedDataPath", scratch.path,
                "-quiet"
            ], timeout: 900)
        let product = scratch
            .appendingPathComponent("Build/Products/Debug-iphonesimulator")
            .appendingPathComponent("LoupeBridgeUITests-Runner.app")
        guard build.status == 0, productIsCompatible(product) else {
            throw LoupeError.failed(
                "could not build the simulator bridge (exit \(build.status)):\n"
                    + (build.err.isEmpty ? build.out : build.err))
        }
        // Keep the whole products tree, not just the .app: the xcodebuild
        // fallback needs the .xctestrun that sits beside it, and that file
        // addresses everything through __TESTROOT__, so it stays valid here.
        // Caching only the .app left the plan in the system temp directory,
        // where it is eventually swept and the next run silently rebuilt.
        try FileManager.default.createDirectory(
            at: productsRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: productsRoot)
        try FileManager.default.copyItem(
            at: scratch.appendingPathComponent("Build/Products"), to: productsRoot)
        return cached
    }

    /// Walk up from this source file to find the package, so the project is
    /// found whether Loupe runs from a checkout or an installed binary.
    private static func projectURL() -> URL? {
        var candidates: [URL] = []
        var directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(directory.appendingPathComponent("Bridge/LoupeBridge.xcodeproj"))
            directory = directory.deletingLastPathComponent()
        }
        candidates.append(root.appendingPathComponent("LoupeBridge.xcodeproj"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Run a developer tool through `xcrun`. `Simctl` only speaks simctl, and
    /// building the runner needs xcodebuild.
    /// What a tool run produced. A named type rather than a tuple: the two
    /// string fields are indistinguishable at the use site otherwise.
    struct ToolOutput: Sendable {
        var status: Int32
        var out: String
        var err: String
    }

    private static func runTool(
        _ tool: String, _ arguments: [String], timeout: Double
    ) async throws -> ToolOutput {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                process.arguments = [tool] + arguments
                let output = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                // Drain both pipes before waiting: xcodebuild produces far more
                // than a pipe buffer holds, and a full buffer deadlocks it.
                let out = output.fileHandleForReading.readDataToEndOfFile()
                let err = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(
                    returning: ToolOutput(
                        status: process.terminationStatus,
                        out: String(bytes: out, encoding: .utf8) ?? "",
                        err: String(bytes: err, encoding: .utf8) ?? ""))
            }
        }
    }

    // MARK: - Installing and starting

    static func install(_ app: URL, on udid: String) async throws {
        let result = try await Simctl.run(["install", udid, app.path], timeout: 120)
        guard result.status == 0 else {
            throw LoupeError.failed("could not install the bridge runner:\n\(result.diagnostics)")
        }
    }

    /// Startup seams exercise the real readiness/ownership path without a simulator.
    struct StartupOperations: Sendable {
        var prepare: @Sendable (String) async throws -> Void = { udid in
            _ = try? await Simctl.run(["terminate", udid, bundleID], timeout: 20)
        }
        var launch: @Sendable (Bridge) async throws -> DetachedHost = { bridge in
            try await startViaXcodebuild(on: bridge.udid, port: bridge.port, token: bridge.token)
        }
        var terminate: @Sendable (DetachedHost) async -> Void = { await $0.terminate() }
        var answers: @Sendable (Bridge, TimeInterval) async throws -> Bool = { try await $0.answers(within: $1) }
    }

    static func start(
        on udid: String, registry: URL = root, operations: StartupOperations = StartupOperations(),
        readinessTimeout: TimeInterval = 120,
        validate: (Bridge) async throws -> Void = { bridge in
            guard try await bridge.health().compatible else {
                throw LoupeError.unsupported("runner protocol, capabilities or compiled revision do not match")
            }
        }
    ) async throws -> Bridge {
        // Survives the restart, so a reconnect does not lose which app is being
        // driven.
        let previousApp = (try? load(udid, registry: registry))?.app
        // Launching an app that is already running re-focuses it and ignores the
        // new environment, so a stale runner would keep its old port and the
        // wait below would time out with everything apparently fine.
        try Task.checkCancellation()
        try await operations.prepare(udid)
        try Task.checkCancellation()

        let port = try freePort()
        let token = UUID().uuidString
        let bridge = Bridge(udid: udid, port: port, token: token)

        // Always started through xcodebuild, never by launching the runner
        // directly. Two reasons, each fatal on its own: on iPad simulators the
        // direct route connects and then never runs the test; and the runner it
        // produces is an ordinary app, so the moment it backgrounds itself to
        // drive the app under test, iOS suspends it and the socket dies. Under
        // xcodebuild, testmanagerd owns the session and keeps it alive.
        let host = try await operations.launch(bridge)
        do {
            try Task.checkCancellation()
            let ready = try await operations.answers(bridge, readinessTimeout)
            try Task.checkCancellation()
            guard ready else { throw startupTimeout(port: port, seconds: readinessTimeout) }
        } catch {
            // Only this attempt owns this handle. A later attempt, or another
            // device's shared bridge, must never be stopped by this failure.
            await operations.terminate(host)
            if error is CancellationError { throw error }
            if let error = error as? URLError, error.code == .cancelled { throw error }
            throw startupTimeout(port: port, seconds: readinessTimeout)
        }

        do {
            // An answering runner is not established until its contract and any
            // remembered app selection are validated by the caller.
            try await validate(bridge)
            try Task.checkCancellation()
        } catch {
            await operations.terminate(host)
            throw error
        }

        // Successful validation transfers ownership to the shared bridge. A
        // registry write failure must not tear down an established session.
        var descriptor = (try? load(udid, registry: registry)) ?? Descriptor(
            udid: udid, port: port, token: token, startedAt: Date(), app: previousApp)
        descriptor.port = port
        descriptor.token = token
        descriptor.startedAt = Date()
        descriptor.runnerRevision = runnerRevision
        try save(descriptor, registry: registry)
        return bridge
    }

    private static func startupTimeout(port: UInt16, seconds: TimeInterval) -> LoupeError {
        LoupeError.timeout(
            "the simulator bridge did not answer on port \(port) within \(seconds.formatted())s. Check that "
                + "`xcodebuild` can reach this device. Rebuild Loupe and the bridge from the same checkout.")
    }

    /// Start the runner the supported way, in the background: this process never
    /// ends, so waiting for xcodebuild to exit would wait forever.
    private static func startViaXcodebuild(
        on udid: String, port: UInt16, token: String
    ) async throws -> DetachedHost {
        guard let testRun = xctestrunURL() else {
            throw LoupeError.failed(
                "the bridge runner could not be started, and no .xctestrun was found to retry "
                    + "with. Rebuild Loupe and the bridge from the same checkout.")
        }
        // xcodebuild does not forward this process's environment to the test, so
        // the port and token have to be written into the .xctestrun itself.
        // Only one runner per device: a previous session's xcodebuild keeps its
        // test alive forever, so without this they accumulate.
        await stopXcodebuild(for: udid)
        try Task.checkCancellation()
        let patched = try patch(testRun, port: port, token: token, udid: udid)

        // A separate session plus nohup lets the bridge survive this short-lived
        // CLI. Unlike `nohup … &`, native spawning also retains the exact host.
        return try DetachedHost.launch([
            "/usr/bin/xcrun", "xcodebuild", "test-without-building",
            "-xctestrun", patched.path,
            "-destination", "platform=iOS Simulator,id=\(udid)",
            "-derivedDataPath", buildScratch.path,
            "-only-testing:LoupeBridgeUITests/BridgeServer/testServe"
        ])
    }

    /// Write the bridge's port and token into a copy of the test plan, since
    /// that is the only channel xcodebuild offers into the test process.
    private static func patch(
        _ testRun: URL, port: UInt16, token: String, udid: String
    ) throws -> URL {
        let data = try Data(contentsOf: testRun)
        guard var plan = try PropertyListSerialization.propertyList(
            from: data, options: [], format: nil) as? [String: Any]
        else { throw LoupeError.failed("could not read \(testRun.lastPathComponent)") }

        let variables = ["LOUPE_BRIDGE_PORT": "\(port)", "LOUPE_BRIDGE_TOKEN": token]
        for (key, value) in plan {
            guard key != "__xctestrun_metadata__", var target = value as? [String: Any] else {
                continue
            }
            var environment = target["EnvironmentVariables"] as? [String: String] ?? [:]
            environment.merge(variables) { _, new in new }
            target["EnvironmentVariables"] = environment
            var testing = target["TestingEnvironmentVariables"] as? [String: String] ?? [:]
            testing.merge(variables) { _, new in new }
            target["TestingEnvironmentVariables"] = testing
            plan[key] = target
        }

        // Named per device. One shared filename meant a second device rewrote
        // the first device's port and token, so whichever started last silently
        // took over — and the other's bridge answered on a port nobody was
        // asking about.
        let patched = testRun.deletingLastPathComponent()
            .appendingPathComponent("loupe-bridge-\(udid).xctestrun")
        let output = try PropertyListSerialization.data(
            fromPropertyList: plan, format: .xml, options: 0)
        try output.write(to: patched, options: .atomic)
        return patched
    }

    /// Stop any xcodebuild still hosting a runner for this device.
    private static func stopXcodebuild(for udid: String) async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        process.arguments = ["-f", "xcodebuild test-without-building.*\(udid)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        // pkill returns before the process is gone; give it a beat so the port
        // it held is free.
        try? await Task.sleep(for: .milliseconds(600))
    }

    private static func xctestrunURL() -> URL? {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: productsRoot, includingPropertiesForKeys: nil)) ?? []
        return entries.first { $0.pathExtension == "xctestrun" }
    }

    /// Ask the kernel for a port rather than picking one, so two devices driven
    /// at once never collide.
    private static func freePort() throws -> UInt16 {
        let handle = socket(AF_INET, SOCK_STREAM, 0)
        guard handle >= 0 else { throw LoupeError.failed("could not open a socket") }
        defer { close(handle) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(handle, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw LoupeError.failed("could not reserve a port") }
        var assigned = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &assigned) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(handle, $0, &length)
            }
        }
        guard named == 0 else { throw LoupeError.failed("could not read the reserved port") }
        return UInt16(bigEndian: assigned.sin_port)
    }

    // MARK: - Registry

    private static func descriptorURL(_ udid: String, registry: URL) -> URL {
        registry.appendingPathComponent("\(udid).json")
    }

    static func load(_ udid: String, registry: URL = root) throws -> Descriptor {
        let data = try Data(contentsOf: descriptorURL(udid, registry: registry))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Descriptor.self, from: data)
    }

    static func save(_ descriptor: Descriptor, registry: URL = root) throws {
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(descriptor).write(
            to: descriptorURL(descriptor.udid, registry: registry), options: .atomic)
    }

    /// Remember which app this device is being driven against.
    static func rememberApp(_ bundleID: String, on udid: String) {
        guard var descriptor = try? load(udid) else { return }
        descriptor.app = bundleID
        try? save(descriptor)
    }

    static func remove(_ udid: String) {
        try? FileManager.default.removeItem(at: descriptorURL(udid, registry: root))
    }
}
