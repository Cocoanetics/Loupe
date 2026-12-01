import Darwin
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("Bridge tool process ownership")
struct BridgeRunToolTests {
    @Test func drainsStderrWhileStdoutIsStillOpen() async throws {
        let fixture = try ToolProcessFixture()
        defer { fixture.cleanup() }
        let script = """
            count=0
            while [ "$count" -lt 4096 ]; do
                printf '0123456789abcdef0123456789abcdef\\n' >&2
                count=$((count + 1))
            done
            printf 'stdout complete\\n'
            """

        let output = try await fixture.run(script, timeout: 10)

        #expect(!fixture.watchdogFired)
        #expect(output.status == 0)
        #expect(output.out == "stdout complete\n")
        #expect(output.err == String(repeating: "0123456789abcdef0123456789abcdef\n", count: 4096))
    }

    @Test(arguments: [false, true])
    func timeoutKillsAndReapsChild(_ ignoresTermination: Bool) async throws {
        let fixture = try ToolProcessFixture()
        defer { fixture.cleanup() }
        // A builtin loop leaves no descendants holding the pipes when SIGKILL
        // is needed. Publish readiness only after installing the TERM handler.
        let script = ignoresTermination ? "while :; do :; done" : "exec /bin/sleep 30"
        let task = Task { try await fixture.run(script, timeout: 1, ignoringTermination: ignoresTermination) }
        let pid = try await fixture.readyPID(for: task)

        switch await task.result {
            case .failure(LoupeError.timeout): break
            default: Issue.record("a process past its deadline did not throw LoupeError.timeout")
        }

        #expect(!fixture.watchdogFired)
        #expect(Self.isGone(pid), "runTool returned before its child was reaped")
    }

    @Test(arguments: [false, true])
    func cancellationKillsAndReapsChild(_ ignoresTermination: Bool) async throws {
        let fixture = try ToolProcessFixture()
        defer { fixture.cleanup() }
        let script = ignoresTermination ? "while :; do :; done" : "exec /bin/sleep 30"
        let task = Task { try await fixture.run(script, timeout: 30, ignoringTermination: ignoresTermination) }
        let pid = try await fixture.readyPID(for: task)
        task.cancel()

        switch await task.result {
            case .failure(is CancellationError): break
            default: Issue.record("a cancelled process did not throw CancellationError")
        }

        #expect(!fixture.watchdogFired)
        #expect(Self.isGone(pid), "runTool returned before its child was reaped")
    }

    @Test(arguments: [0, 7])
    func preservesOutputAndExitStatus(_ status: Int) async throws {
        let output = try await Bridge.runTool(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf 'output\\n'; printf 'diagnostic\\n' >&2; exit \(status)"], timeout: 5)

        #expect(output.status == Int32(status))
        #expect(output.out == "output\n")
        #expect(output.err == "diagnostic\n")
    }

    @Test func alreadyCancelledTaskDoesNotLeaveAChild() async throws {
        let fixture = try ToolProcessFixture()
        defer { fixture.cleanup() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await fixture.run("exec /bin/sleep 30", timeout: 30)
        }

        switch await task.result {
            case .failure(is CancellationError): break
            default: Issue.record("an already cancelled call did not throw CancellationError")
        }

        #expect(!fixture.watchdogFired)
        if let pid = fixture.pid { #expect(Self.isGone(pid)) }
    }

    @Test func launchFailureThrows() async throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-missing-\(UUID())")
        await #expect(throws: (any Error).self) {
            try await Bridge.runTool(executable: missing, arguments: [], timeout: 1)
        }
    }

    private static func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }
}

/// A separate watchdog releases blocked pipe reads even if process management
/// regresses. Its intervention is always a test failure, never a successful timeout.
private final class ToolProcessFixture: @unchecked Sendable {
    private let directory: URL
    private let pidFile: URL
    private let watchdog: DispatchSourceTimer
    private let lock = NSLock()
    private var finished = false
    private var expired = false

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-tool-\(UUID())")
        pidFile = directory.appendingPathComponent("child.pid")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 15, repeating: .milliseconds(50))
        watchdog.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.finished else { return }
                self.expired = true
                if let pid = self.pid { kill(pid, SIGKILL) }
            }
        }
        watchdog.resume()
    }

    var watchdogFired: Bool { lock.withLock { expired } }

    var pid: pid_t? {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    func run(_ script: String, timeout: Double, ignoringTermination: Bool = false) async throws -> Bridge.ToolOutput {
        let setup = ignoringTermination ? "trap '' TERM; " : ""
        return try await Bridge.runTool(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "\(setup)printf '%s\\n' \"$$\" > \"$1\" || exit 99; \(script)", "fixture", pidFile.path],
            timeout: timeout)
    }

    func readyPID(for task: Task<Bridge.ToolOutput, any Error>) async throws -> pid_t {
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while true {
                if let pid { return pid }
                guard ContinuousClock.now < deadline else {
                    throw NSError(domain: "ToolProcessFixture", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "child did not publish its PID"])
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            task.cancel()
            if let pid { kill(pid, SIGKILL) }
            // Keep watching for a delayed launch until the task has finished;
            // disabling cleanup here could leave a regressed runner abandoned.
            watchdog.schedule(deadline: .now(), repeating: .milliseconds(50))
            _ = await task.result
            throw error
        }
    }

    func cleanup() {
        lock.withLock {
            finished = true
            if let pid { kill(pid, SIGKILL) }
        }
        watchdog.cancel()
        try? FileManager.default.removeItem(at: directory)
    }
}
