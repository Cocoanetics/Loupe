import Darwin
import Foundation
import LoupeCore

extension LiveSession {
    /// Leave time for the web driver's 30s navigation budget and process startup.
    public static let startupTimeout: Double = 45

    /// The arguments that start a session's own process. The CLI and the MCP server
    /// both open sessions, so what a session is told is spelled once.
    public static func serveArguments(
        for target: Target, name: String, viewport: String? = nil, scale: Double? = nil,
        profile: String? = nil, display: Int? = nil, idleTimeout: Double? = nil
    ) -> [String] {
        var args = ["session", "serve", target.description, "--as", name]
        if let viewport { args += ["--viewport", viewport] }
        if let scale { args += ["--scale", "\(scale)"] }
        if let idleTimeout { args += ["--idle-timeout", "\(idleTimeout)"] }
        if let profile { args += ["--profile", profile] }
        if let display { args += ["--display", "\(display)"] }
        return args
    }

    /// Both CLI and MCP openers use the same deadline, diagnostics and ownership
    /// rule: an unpublished child belongs to the opener until startup succeeds.
    public static func waitForStartup(
        _ child: Process, name: String, logURL: URL,
        timeout: Double = startupTimeout
    ) async throws -> Descriptor {
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if !child.isRunning {
                    throw LoupeError.failed("session failed to start: \(startupDiagnostics(child, logURL: logURL))")
                }
                if let live = startupDescriptor(name, pid: child.processIdentifier) { return live }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw LoupeError.timeout(
                "session '\(name)' did not come up within \(Int(timeout))s. "
                    + startupDiagnostics(child, logURL: logURL))
        } catch {
            await stopStartupChild(child)
            if startupDescriptor(name, pid: child.processIdentifier) != nil { remove(name) }
            throw error
        }
    }

    /// Read without `load`'s stale-file cleanup: another opener may own this name.
    private static func startupDescriptor(_ name: String, pid: Int32) -> Descriptor? {
        guard let descriptor = try? readDescriptor(at: descriptorURL(name)),
              descriptor.pid == pid else { return nil }
        return descriptor
    }

    private static func stopStartupChild(_ child: Process) async {
        // Independent cancellation state gives CommandSignals time to stop the
        // child's own tools even when the opener was already cancelled.
        await Task.detached {
            if child.isRunning { child.terminate() }
            if await hasExited(child, within: 4) { return }
            kill(child.processIdentifier, SIGKILL)
            _ = await hasExited(child, within: 2)
        }.value
    }

    /// Polls, because `waitUntilExit()` is only safe on the thread that started the child.
    /// A task may continue on another one, where it can wait forever for a child that has ended.
    private static func hasExited(_ child: Process, within seconds: Double) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while child.isRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    private static func startupDiagnostics(_ child: Process, logURL: URL) -> String {
        let status = child.isRunning ? "still running" : "exited with status \(child.terminationStatus)"
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return "Child \(status). Child log:\n\(log.isEmpty ? "(empty)" : log)"
    }
}
