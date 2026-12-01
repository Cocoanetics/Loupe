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

    @Test(arguments: [false, true], [false, true])
    func stoppingToolTerminatesItsProcessGroup(_ cancel: Bool, _ exitsFirst: Bool) async throws {
        let fixture = try ToolProcessFixture()
        defer { fixture.cleanup() }
        let control = Process()
        control.executableURL = URL(fileURLWithPath: "/bin/sleep")
        control.arguments = ["30"]
        control.standardOutput = FileHandle.nullDevice
        control.standardError = FileHandle.nullDevice
        try control.run()
        defer {
            if control.isRunning { control.terminate() }
            control.waitUntilExit()
        }
        // The parent exits naturally or on TERM, but its descendant ignores TERM
        // and retains both output pipes. Stopping must still reach that descendant.
        let script = """
            /bin/sh -c 'trap "" TERM; printf "%s\\n" "$$" > "$1"; while :; do :; done' fixture "$2" &
            \(exitsFirst ? "exit 0" : "wait")
            """
        let task = Task { try await fixture.run(script, timeout: cancel ? 30 : 2) }
        let pid = try await fixture.readyPID(for: task)
        let descendant = try await fixture.readyDescendantPID(for: task)
        // getpgid cannot query an exited leader on macOS; its live descendant
        // still identifies the owned group, whose ID must equal the leader PID.
        #expect(getpgid(descendant) == pid, "the descendant must inherit the tool's group")
        #expect(getpgid(control.processIdentifier) != pid)
        if exitsFirst { #expect(try await Self.waitUntilStopped(pid), "the parent did not exit before stopping") }
        if cancel { task.cancel() }

        switch await task.result {
            case .failure(is CancellationError) where cancel: break
            case .failure(LoupeError.timeout) where !cancel: break
            default: Issue.record("stopping a process group did not throw the expected error")
        }

        #expect(!fixture.watchdogFired)
        #expect(Self.isGone(pid), "runTool returned before its child was reaped")
        // Orphan reaping belongs to launchd; a zombie is stopped and no longer
        // holds the pipes, even if its PID has not disappeared yet.
        #expect(!Self.isRunning(descendant), "runTool left a descendant alive after stopping its parent")
        #expect(control.isRunning, "stopping the tool affected a process outside its group")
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

    @Test(arguments: [SIGTERM, SIGKILL])
    func preservesSignalExitStatus(_ signal: Int32) async throws {
        let output = try await Bridge.runTool(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "kill -\(signal) $$"], timeout: 5)

        #expect(output.status == signal)
    }

    @Test func preservesArgumentsAndEnvironment() async throws {
        let argument = "spaces, '$' and \"quotes\""
        let output = try await ToolProcess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '%s|%s' \"$1\" \"$LOUPE_PROCESS_TEST\"", "fixture", argument],
            timeout: 5, environment: ["LOUPE_PROCESS_TEST": "override"])

        #expect(String(bytes: output.out, encoding: .utf8) == argument + "|override")
        #expect(output.status == 0)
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

    private static func isRunning(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != SZOMB
    }

    private static func waitUntilStopped(_ pid: pid_t) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while isRunning(pid) {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }
}

/// A separate watchdog releases blocked pipe reads even if process management
/// regresses. Its intervention is always a test failure, never a successful timeout.
private final class ToolProcessFixture: @unchecked Sendable {
    private let directory: URL
    private let pidFile: URL
    private let descendantPIDFile: URL
    private let watchdog: DispatchSourceTimer
    private let lock = NSLock()
    private var finished = false
    private var expired = false

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-tool-\(UUID())")
        pidFile = directory.appendingPathComponent("child.pid")
        descendantPIDFile = directory.appendingPathComponent("descendant.pid")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 15, repeating: .milliseconds(50))
        watchdog.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.finished else { return }
                self.expired = true
                self.killChildren()
            }
        }
        watchdog.resume()
    }

    var watchdogFired: Bool { lock.withLock { expired } }

    var pid: pid_t? {
        readPID(at: pidFile)
    }

    private func readPID(at file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    private func killChildren() {
        // Signal only published PIDs, so a regression that omits process-group
        // isolation cannot accidentally signal the test runner's own group.
        for file in [pidFile, descendantPIDFile] {
            if let pid = readPID(at: file) { kill(pid, SIGKILL) }
        }
    }

    func run(_ script: String, timeout: Double, ignoringTermination: Bool = false) async throws -> Bridge.ToolOutput {
        let setup = ignoringTermination ? "trap '' TERM; " : ""
        return try await Bridge.runTool(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "\(setup)printf '%s\\n' \"$$\" > \"$1\" || exit 99; \(script)",
                        "fixture", pidFile.path, descendantPIDFile.path],
            timeout: timeout)
    }

    func readyPID(for task: Task<Bridge.ToolOutput, any Error>) async throws -> pid_t {
        try await readyPID(at: pidFile, for: task)
    }

    func readyDescendantPID(for task: Task<Bridge.ToolOutput, any Error>) async throws -> pid_t {
        try await readyPID(at: descendantPIDFile, for: task)
    }

    private func readyPID(at file: URL, for task: Task<Bridge.ToolOutput, any Error>) async throws -> pid_t {
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while true {
                if let pid = readPID(at: file) { return pid }
                guard ContinuousClock.now < deadline else {
                    throw NSError(domain: "ToolProcessFixture", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "child did not publish its PID"])
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        } catch {
            task.cancel()
            killChildren()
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
            killChildren()
        }
        watchdog.cancel()
        try? FileManager.default.removeItem(at: directory)
    }
}
