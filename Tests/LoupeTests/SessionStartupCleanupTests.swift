import Darwin
import Foundation
import Testing

@testable import LoupeKit

@Suite struct SessionStartupCleanupTests {
    @Test func startupReturnsSavedDescriptorAndKeepsChildRunning() async throws {
        let name = "startup-test-\(UUID().uuidString)"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            LiveSession.remove(name)
        }
        let saved = LiveSession.Descriptor(
            name: name, target: "web:https://example.test", port: 4321, token: "startup-token",
            pid: child.processIdentifier, startedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try LiveSession.save(saved)
        let returned = try await LiveSession.waitForStartup(
            child, name: name, logURL: FileManager.default.temporaryDirectory, timeout: 2)
        #expect(returned.name == saved.name)
        #expect(returned.target == saved.target)
        #expect(returned.port == saved.port)
        #expect(returned.token == saved.token)
        #expect(returned.pid == saved.pid)
        #expect(returned.startedAt == saved.startedAt)
        #expect(child.isRunning)
        #expect(try LiveSession.load(name).pid == saved.pid)
        #expect(LiveSession.list().contains { $0.name == name && $0.startedAt == saved.startedAt })
    }

    @Test(arguments: [false, true])
    func cancellationAllowsCleanupThenEscalates(_ ignoresTermination: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ready = folder.appendingPathComponent("ready")
        let cleaned = folder.appendingPathComponent("cleaned")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        let trap = ignoresTermination ? "trap '' TERM" : #"trap 'sleep 0.1; printf cleaned > "$2"; exit 0' TERM"#
        child.arguments = ["-c", "\(trap)\nprintf ready > \"$1\"\nwhile :; do sleep 0.05; done",
                           "startup-fixture", ready.path, cleaned.path]
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !FileManager.default.fileExists(atPath: ready.path), ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: ready.path))
        let release = WorkLatch()
        let call = Task {
            await release.wait()
            return try await LiveSession.waitForStartup(
                child, name: "startup-test-\(UUID().uuidString)", logURL: ready)
        }
        // The grace period must survive cancellation that precedes cleanup.
        call.cancel()
        await release.open()
        do {
            _ = try await call.value
            Issue.record("expected cancellation")
        } catch is CancellationError { }
        #expect(!child.isRunning)
        if ignoresTermination {
            #expect(child.terminationReason == .uncaughtSignal)
            #expect(child.terminationStatus == SIGKILL)
        } else {
            #expect(child.terminationReason == .exit)
            #expect(child.terminationStatus == 0)
            #expect(try String(contentsOf: cleaned, encoding: .utf8) == "cleaned")
        }
    }

    /// `Process.waitUntilExit()` waits forever for a child that has ended, if another thread
    /// started it and the waiting one once started a child at the same address. Opening one
    /// session after another gets there within a few dozen children.
    @Test func stoppingAChildAlwaysReturns() async throws {
        for _ in 0..<100 {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            try child.run()
            defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
            do {
                _ = try await Deadline.run(seconds: 20, "stopping the child") {
                    try await LiveSession.waitForStartup(
                        child, name: "startup-test-\(UUID().uuidString)",
                        logURL: FileManager.default.temporaryDirectory, timeout: 0)
                }
                Issue.record("expected a startup timeout")
            } catch LoupeError.timeout { }
            #expect(!child.isRunning)
        }
    }

    @Test func startupNeitherAcceptsNorRemovesAnotherChildsDescriptor() async throws {
        let name = "startup-test-\(UUID().uuidString)"
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer {
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            LiveSession.remove(name)
        }
        try LiveSession.save(.init(
            name: name, target: "web:https://example.test", port: 1, token: "other", pid: getpid()))
        do {
            _ = try await LiveSession.waitForStartup(
                child, name: name, logURL: FileManager.default.temporaryDirectory, timeout: 0.01)
            Issue.record("must not accept another child's descriptor")
        } catch LoupeError.timeout { }
        #expect(try LiveSession.load(name).pid == getpid())
        #expect(!child.isRunning)
    }
}
