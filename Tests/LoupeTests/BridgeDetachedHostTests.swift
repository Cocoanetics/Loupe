import Darwin
import Foundation
import Testing

@testable import LoupeSim

@Suite("Detached bridge host cleanup")
struct BridgeDetachedHostTests {
    @Test func publishedChildPIDIsReadAtDeadline() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-child-ready-\(UUID())")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("1234\n".utf8).write(to: file)

        // A delayed wakeup must still observe readiness already published by
        // the child, even if the poller's deadline has elapsed in the meantime.
        #expect(try await Self.childPID(at: file, timeout: 0) == 1234)
    }

    @Test func terminatesOwnedSessionIncludingChildProcessGroups() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-detached-host-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let childFile = directory.appendingPathComponent("child.pid")
        let script = """
            trap '' TERM
            set -m
            /bin/sh -c 'trap "" TERM; printf "%s\\n" "$$" > "$1"; while :; do /bin/sleep 1; done' child "$1" &
            while :; do /bin/sleep 1; done
            """
        var hosts: [Bridge.DetachedHost] = []
        var failure: Error?
        do {
            let host = try Bridge.DetachedHost.launch(["/bin/sh", "-c", script, "host", childFile.path])
            hosts.append(host)
            let control = try Bridge.DetachedHost.launch([
                "/bin/sh", "-c", "trap '' TERM; while :; do /bin/sleep 1; done"
            ])
            hosts.append(control)
            let child = try #require(
                try await Self.childPID(at: childFile),
                "fixture child did not publish its PID; host running: \(Self.isRunning(host.pid))")
            #expect(getsid(host.pid) == host.pid)
            #expect(getsid(child) == host.pid)
            #expect(getpgid(child) != host.pid)
            #expect(getsid(control.pid) == control.pid)
            #expect(Self.isRunning(host.pid))
            #expect(Self.isRunning(child))

            await host.terminate()

            #expect(!Self.isRunning(host.pid))
            #expect(!Self.isRunning(child))
            #expect(Self.isRunning(control.pid))
        } catch {
            failure = error
        }
        // Assertions and failed readiness must leave no fixture running.
        for host in hosts { await host.terminate() }
        if let failure { throw failure }
    }

    /// pkill matches whole command lines, so a shell with the right arguments stands in for xcodebuild.
    /// One started by an older Loupe has inherited an ignored SIGTERM, and `trap ''` ignores it the same way.
    @Test(arguments: ["", "trap '' TERM; "])
    func stopsOnlyTheXcodebuildOfTheDevice(setup: String) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("loupe-stop-xcodebuild-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let devices = [UUID().uuidString, UUID().uuidString]
        let script = setup + #"printf '%s\n' "$$" > "$2"; /bin/sleep 30; :"#
        let hosts = try devices.map {
            try Bridge.DetachedHost.launch([
                "/bin/sh", "-c", script, "xcodebuild test-without-building", $0,
                directory.appendingPathComponent($0).path
            ])
        }
        // nohup and sh replace themselves when they start, and pkill can't read a command line at that moment.
        for (device, host) in zip(devices, hosts) {
            #expect(try await Self.childPID(at: directory.appendingPathComponent(device)) == host.pid)
        }
        await Bridge.stopXcodebuild(for: devices[0])
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while Self.isRunning(hosts[0].pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!Self.isRunning(hosts[0].pid))
        #expect(Self.isRunning(hosts[1].pid))
        for host in hosts { await host.terminate() }
    }

    private static func childPID(at file: URL, timeout: TimeInterval = 30) async throws -> pid_t? {
        // Parallel CI can delay both subprocess startup and this task's wakeup.
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeout))
        while true {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 {
                return pid
            }
            guard ContinuousClock.now < deadline else { return nil }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func isRunning(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != SZOMB
    }
}
