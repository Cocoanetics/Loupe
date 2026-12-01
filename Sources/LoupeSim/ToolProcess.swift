import Darwin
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
            // Only the worker owns the child. A cancellation before or during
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
        let outPipe = Pipe()
        let errPipe = Pipe()
        let child = try spawn(
            executable: executable, arguments: arguments, environment: environment,
            stdout: outPipe.fileHandleForWriting.fileDescriptor, stderr: errPipe.fileHandleForWriting.fileDescriptor)
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let exited = Locked(false)
        queue.async {
            // Observe exit without reaping: the reserved PID keeps our process
            // group identity valid even if the leader exits before descendants.
            var info = siginfo_t()
            while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
            exited.value = true
            cancellation.wake.signal()
        }

        // Each stream gets its own reader: either may fill before the other
        // produces anything, especially with xcodebuild diagnostics on stderr.
        let outBytes = Locked(Data())
        let errBytes = Locked(Data())
        let readers = DispatchGroup()
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading
        queue.async(group: readers) { outBytes.value = (try? outHandle.readToEnd()) ?? Data() }
        queue.async(group: readers) { errBytes.value = (try? errHandle.readToEnd()) ?? Data() }
        let drained = Locked(false)
        readers.notify(queue: queue) {
            drained.value = true
            cancellation.wake.signal()
        }

        let completed = waitForCompletion(
            exited: exited, drained: drained, timeout: timeout, cancellation: cancellation)
        let outputStalled = exited.value && !drained.value
        if !completed || cancellation.requested.value {
            kill(-child, SIGTERM)
            Thread.sleep(forTimeInterval: 1)
            // The leader may already be a zombie while descendants ignore TERM.
            // Always escalate the group before releasing its reserved leader PID.
            kill(-child, SIGKILL)
            _ = readers.wait(timeout: .now() + 2)
        }
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(child, &status, 0) } while result == -1 && errno == EINTR
        if result == -1 { try check(errno) }
        if cancellation.requested.value { throw CancellationError() }
        guard completed else {
            let command = "`\(executable.lastPathComponent) \(arguments.joined(separator: " "))`"
            throw LoupeError.timeout(outputStalled
                ? "\(command) exited, but its output never closed"
                : "\(command) did not finish within \(timeout.formatted())s")
        }
        let exitStatus = status & 0x7f == 0 ? (status >> 8) & 0xff : status & 0x7f
        return Output(status: exitStatus, out: outBytes.value, err: errBytes.value)
    }

    private static func waitForCompletion(
        exited: Locked<Bool>, drained: Locked<Bool>, timeout: Double, cancellation: Cancellation
    ) -> Bool {
        var deadline = DispatchTime.now() + timeout
        var observedExit = false
        while true {
            if cancellation.requested.value { return false }
            if exited.value && drained.value { return true }
            if exited.value && !observedExit {
                // Preserve Simctl's bounded drain, while keeping cancellation
                // and the original timeout active if descendants retain pipes.
                observedExit = true
                deadline = min(deadline, .now() + 10)
            }
            if cancellation.wake.wait(timeout: deadline) == .timedOut { return false }
        }
    }

    private static func spawn(
        executable: URL, arguments: [String], environment: [String: String], stdout: Int32, stderr: Int32
    ) throws -> pid_t {
        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // Unlike setpgid after Process.run(), this cannot race a child's exec.
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        var mask = sigset_t()
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        var defaults = sigset_t()
        sigfillset(&defaults)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT
                | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))

        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))
        try check(posix_spawn_file_actions_addclose(&actions, stdout))
        try check(posix_spawn_file_actions_addclose(&actions, stderr))

        let arguments = ([executable.path] + arguments).map { strdup($0) } + [nil]
        // Preserve inherited SIMCTL_CHILD_* variables and per-call overrides.
        let variables = ProcessInfo.processInfo.environment.merging(environment) { _, new in new }
        let environment = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            arguments.forEach { free($0) }
            environment.forEach { free($0) }
        }
        var child: pid_t = 0
        let result = arguments.withUnsafeBufferPointer { arguments in
            environment.withUnsafeBufferPointer { environment in
                posix_spawn(&child, executable.path, &actions, &attributes,
                            arguments.baseAddress!, environment.baseAddress!)
            }
        }
        try check(result)
        return child
    }

    private static func check(_ status: Int32) throws {
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
    }
}
