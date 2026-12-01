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
        // exec preserves ignored SIGTERM without leaving a CPU-spinning shell
        // or descendants holding the pipes. Publish readiness after the trap.
        let task = Task {
            try await fixture.run("exec /bin/sleep 30", timeout: 1, ignoringTermination: ignoresTermination)
        }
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
        let task = Task {
            try await fixture.run("exec /bin/sleep 30", timeout: 30, ignoringTermination: ignoresTermination)
        }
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
        let control = try ToolControlProcess()
        defer { control.cleanup() }
        // The parent exits naturally or on TERM, but its descendant ignores TERM
        // and retains both output pipes. Stopping must still reach that descendant.
        let script = """
            /bin/sh -c 'trap "" TERM; /bin/ps -o pgid= -p "$$" > "$2" || exit 99;
                printf "%s\\n" "$$" > "$1"; exec /bin/sleep 30' fixture "$2" "$3" &
            \(exitsFirst ? "exit 0" : "wait")
            """
        let task = Task { try await fixture.run(script, timeout: cancel ? 30 : 2) }
        let pid = try await fixture.readyPID(for: task)
        let descendant = try await fixture.readyDescendantPID(for: task)
        // Snapshot the group before readiness: the native timeout may finish
        // before this Swift continuation is scheduled on a busy test runner.
        let descendantGroup = try #require(fixture.descendantGroup)
        #expect(descendantGroup == pid, "the descendant must inherit the tool's group")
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

/// A control outside the tool's group must remain alive through cleanup. Native
/// reaping avoids Foundation Process's run-loop dependency on cooperative workers.
final class ToolControlProcess {
    let processIdentifier: pid_t
    private var reaped = false

    init() throws {
        var attributes: posix_spawnattr_t?
        try Self.check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        sigaddset(&defaults, SIGTERM)
        try Self.check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        var mask = sigset_t()
        sigemptyset(&mask)
        try Self.check(posix_spawnattr_setsigmask(&attributes, &mask))
        try Self.check(posix_spawnattr_setflags(
            &attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        let values: [String] = ["/bin/sleep", "30"]
        let arguments = values.map { strdup($0) } + [nil]
        let environment: [UnsafeMutablePointer<CChar>?] = [nil]
        defer { arguments.forEach { free($0) } }
        var child: pid_t = 0
        let result = arguments.withUnsafeBufferPointer { arguments in
            environment.withUnsafeBufferPointer { environment in
                posix_spawn(&child, "/bin/sleep", nil, &attributes,
                            arguments.baseAddress!, environment.baseAddress!)
            }
        }
        try Self.check(result)
        processIdentifier = child
    }

    var isRunning: Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processIdentifier, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != SZOMB
    }

    func cleanup() {
        guard !reaped else { return }
        kill(processIdentifier, SIGTERM)
        var status: Int32 = 0
        while waitpid(processIdentifier, &status, 0) == -1 && errno == EINTR {}
        reaped = true
    }

    private static func check(_ status: Int32) throws {
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: status) ?? .EIO) }
    }
}

/// A separate watchdog releases blocked pipe reads even if process management
/// regresses. Its intervention is always a test failure, never a successful timeout.
private final class ToolProcessFixture: @unchecked Sendable {
    private let directory: URL
    private let pidFile: URL
    private let descendantPIDFile: URL
    private let descendantGroupFile: URL
    private let watchdog: DispatchSourceTimer
    private let lock = NSLock()
    private var finished = false
    private var expired = false

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-tool-\(UUID())")
        pidFile = directory.appendingPathComponent("child.pid")
        descendantPIDFile = directory.appendingPathComponent("descendant.pid")
        descendantGroupFile = directory.appendingPathComponent("descendant.pgid")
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

    var descendantGroup: pid_t? {
        readPID(at: descendantGroupFile)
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
                        "fixture", pidFile.path, descendantPIDFile.path, descendantGroupFile.path],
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
