import Foundation
import LoupeCore

/// Blocking process and pipe work stays off Swift's cooperative pool. Simctl
/// and cold bridge builds share the same timeout, cancellation and reaping path.
enum ToolProcess {
    private static let queue = DispatchQueue(
        label: "com.cocoanetics.loupe.tools", qos: .userInitiated, attributes: .concurrent)

    struct Output: Sendable {
        var status: Int32
        var out: Data
        var err: Data
    }

    private final class Cancellation: Sendable {
        let requested = Locked(false)
        let wake = DispatchSemaphore(value: 0)
    }

    static func run(
        executable: URL, arguments: [String], timeout: Double, environment: [String: String] = [:]
    ) async throws -> Output {
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let output: Output = try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        try runBlocking(
                            executable: executable, arguments: arguments, timeout: timeout,
                            environment: environment, cancellation: cancellation)
                    })
                }
            }
            try Task.checkCancellation()
            return output
        } onCancel: {
            // Only the worker touches Process. A cancellation before or during
            // launch is retained and wakes it as soon as the child has started.
            cancellation.requested.value = true
            cancellation.wake.signal()
        }
    }

    private static func runBlocking(
        executable: URL, arguments: [String], timeout: Double, environment: [String: String],
        cancellation: Cancellation
    ) throws -> Output {
        guard !cancellation.requested.value else { throw CancellationError() }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // Preserve inherited SIMCTL_CHILD_* variables and per-call overrides.
        if !environment.isEmpty {
            process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        }
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            finished.signal()
            cancellation.wake.signal()
        }
        try process.run()

        // Each stream gets its own reader: either may fill before the other
        // produces anything, especially with xcodebuild diagnostics on stderr.
        let outBytes = Locked(Data())
        let errBytes = Locked(Data())
        let readers = DispatchGroup()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        queue.async(group: readers) { outBytes.value = (try? outHandle.readToEnd()) ?? Data() }
        queue.async(group: readers) { errBytes.value = (try? errHandle.readToEnd()) ?? Data() }

        let timedOut = cancellation.wake.wait(timeout: .now() + timeout) == .timedOut
        if timedOut || cancellation.requested.value {
            if process.isRunning {
                process.terminate()
                if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            // No bounded wait after SIGKILL: returning while the child is still
            // running would abandon the build we promised to stop.
            process.waitUntilExit()
            _ = readers.wait(timeout: .now() + 2)
            if cancellation.requested.value { throw CancellationError() }
            throw LoupeError.timeout(
                "`\(executable.lastPathComponent) \(arguments.joined(separator: " "))` "
                    + "did not finish within \(timeout.formatted())s")
        }
        process.waitUntilExit()
        // A descendant can inherit the pipes after the direct child exits.
        // Preserve Simctl's bounded drain instead of waiting forever for EOF.
        if readers.wait(timeout: .now() + 10) == .timedOut {
            if cancellation.requested.value { throw CancellationError() }
            throw LoupeError.timeout(
                "`\(executable.lastPathComponent) \(arguments.joined(separator: " "))` "
                    + "exited, but its output never closed")
        }
        return Output(status: process.terminationStatus, out: outBytes.value, err: errBytes.value)
    }
}
