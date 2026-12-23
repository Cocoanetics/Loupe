import Darwin
import Foundation
import LoupeCore

extension LiveSession {
    /// Leave time for the web driver's 30s navigation budget and process startup.
    public static let startupTimeout: Double = 45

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
                if let live = try? load(name) { return live }
                if !child.isRunning {
                    throw LoupeError.failed("session failed to start: \(startupDiagnostics(child, logURL: logURL))")
                }
                try await Task.sleep(for: .milliseconds(150))
            }
            throw LoupeError.timeout(
                "session '\(name)' did not come up within \(Int(timeout))s. "
                    + startupDiagnostics(child, logURL: logURL))
        } catch {
            // Stop and reap before removing the descriptor: the child must not
            // publish after cleanup. SIGKILL also handles an unresponsive child
            // that ignores SIGTERM, without making cancellation wait indefinitely.
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    child.waitUntilExit()
                    continuation.resume()
                }
            }
            remove(name)
            throw error
        }
    }

    private static func startupDiagnostics(_ child: Process, logURL: URL) -> String {
        let status = child.isRunning ? "still running" : "exited with status \(child.terminationStatus)"
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        return "Child \(status). Child log:\n\(log.isEmpty ? "(empty)" : log)"
    }
}
