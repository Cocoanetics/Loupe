import Darwin
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

@Suite("CLI command signal cancellation", .serialized)
struct CommandSignalsTests {
    @Test(arguments: [SIGINT, SIGTERM], [false, true])
    func interruptedCommandStopsItsOwnedProcesses(_ signal: Int32, _ graceful: Bool) async throws {
        let fixture = try CommandSignalFixture()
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
        // Swift Testing runs this closure in its own process. Signals reach only
        // that command parent, never the test runner or the owned tool's group.
        let directory = fixture.directory.path
        await #expect(
            processExitsWith: .exitCode(graceful ? 0 : 128 + signal)
        ) { [directory = directory as String, signal, graceful] in
            await CommandSignalsTests.runInterruptedCommand(in: directory, signal: signal, graceful: graceful)
        }

        #expect(!fixture.watchdogFired)
        let child = try #require(CommandSignalFixture.readPID(in: directory, named: "tool.pid"))
        let descendant = try #require(CommandSignalFixture.readPID(in: directory, named: "descendant.pid"))
        #expect(Self.isGone(child), "the interrupted command did not reap its tool")
        #expect(!Self.isRunning(descendant), "the interrupted command left its descendant running")
        #expect(control.isRunning, "command cleanup affected an unrelated process")
    }

    @Test func preservesOperationResults() async throws {
        let success = await CommandSignals.run { 42 }
        #expect(try success.result.get() == 42)
        #expect(success.signal == nil)

        let failure = await CommandSignals.run { () -> Int in throw OperationFailure.expected }
        #expect(throws: OperationFailure.self) { try failure.result.get() }
        #expect(failure.signal == nil)
    }

    @Test func callerCancellationAwaitsOperationCleanup() async {
        let state = CancellationState()
        let task = Task {
            await CommandSignals.run {
                state.markStarted()
                defer { state.markFinished() }
                try await Task.sleep(for: .seconds(2))
                return 42
            }
        }
        while !state.started { await Task.yield() }
        task.cancel()
        let outcome = await task.value

        #expect(state.finished, "command cancellation returned before operation cleanup")
        #expect(outcome.signal == nil)
        switch outcome.result {
            case .failure(is CancellationError): break
            default: Issue.record("cancelling the caller did not cancel its command")
        }
    }

    private enum OperationFailure: Error { case expected }

    private static func runInterruptedCommand(in directory: String, signal: Int32, graceful: Bool) async {
        let parentFile = URL(fileURLWithPath: directory).appendingPathComponent("command.pid")
        do { try "\(getpid())".write(to: parentFile, atomically: true, encoding: .utf8) } catch { exit(90) }
        let sender = Task.detached {
            await sendSignalWhenReady(in: directory, signal: signal)
        }
        let outcome = await CommandSignals.run {
            let script = """
                /bin/sh -c 'trap "" TERM; printf "%s\\n" "$$" > "$1"; while :; do :; done' fixture "$2" &
                printf '%s\\n' "$$" > "$1"
                wait
                """
            do {
                _ = try await Bridge.runTool(
                    executable: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", script, "fixture", "\(directory)/tool.pid", "\(directory)/descendant.pid"],
                    timeout: 30)
                return 0
            } catch is CancellationError where graceful {
                return 42
            }
        }
        sender.cancel()
        await sender.value
        guard outcome.signal == signal else { exit(92) }
        guard let child = CommandSignalFixture.readPID(in: directory, named: "tool.pid"), isGone(child),
              let descendant = CommandSignalFixture.readPID(in: directory, named: "descendant.pid"),
              !isRunning(descendant) else { exit(94) }
        if graceful {
            guard !Task.isCancelled, (try? outcome.result.get()) == 42 else { exit(93) }
            // Recording catches cancellation to keep a partial result. Encoding
            // afterwards must still be able to suspend in its uncancelled caller.
            do { try await Task.sleep(for: .milliseconds(10)) } catch { exit(95) }
            exit(0)
        }
        guard case .failure(is CancellationError) = outcome.result else { exit(93) }
        exit(128 + signal)
    }

    private static func sendSignalWhenReady(in directory: String, signal: Int32) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !Task.isCancelled {
            if CommandSignalFixture.readPID(in: directory, named: "tool.pid") != nil,
               CommandSignalFixture.readPID(in: directory, named: "descendant.pid") != nil {
                kill(getpid(), signal)
                return
            }
            guard ContinuousClock.now < deadline else { exit(91) }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func isGone(_ pid: pid_t) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func isRunning(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        // Descendants are reaped by launchd after their command parent exits.
        return info.pbi_status != SZOMB
    }
}

private final class CancellationState: @unchecked Sendable {
    private let lock = NSLock()
    private var didStart = false
    private var didFinish = false

    var started: Bool { lock.withLock { didStart } }
    var finished: Bool { lock.withLock { didFinish } }
    func markStarted() { lock.withLock { didStart = true } }
    func markFinished() { lock.withLock { didFinish = true } }
}

/// The outer test owns this watchdog: the command process's default SIGINT
/// action can kill an in-process watchdog before its abandoned tools are stopped.
private final class CommandSignalFixture: @unchecked Sendable {
    let directory: URL
    private let watchdog: DispatchSourceTimer
    private let lock = NSLock()
    private var finished = false
    private var expired = false

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-command-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + 15, repeating: .milliseconds(50))
        watchdog.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.finished else { return }
                self.expired = true
                self.killProcesses()
            }
        }
        watchdog.resume()
    }

    var watchdogFired: Bool { lock.withLock { expired } }

    static func readPID(in directory: String, named name: String) -> pid_t? {
        let file = URL(fileURLWithPath: directory).appendingPathComponent(name)
        guard let text = try? String(contentsOf: file, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return nil }
        return pid
    }

    private func killProcesses() {
        // Exact published PIDs also keep regression cleanup safe if a tool is
        // accidentally launched into the test runner's process group.
        for name in ["descendant.pid", "tool.pid", "command.pid"] {
            if let pid = Self.readPID(in: directory.path, named: name) { kill(pid, SIGKILL) }
        }
    }

    func cleanup() {
        lock.withLock {
            finished = true
            killProcesses()
        }
        watchdog.cancel()
        try? FileManager.default.removeItem(at: directory)
    }
}
