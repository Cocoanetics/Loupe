import Darwin
import Foundation
import LoupeCore

extension Bridge {
    /// Owns the child PID until readiness finishes. Even an exited host is left
    /// unreaped during that wait, so its PID/session cannot belong to another run.
    final class DetachedHost: Sendable {
        let pid: pid_t
        private let ownsChild: Bool

        /// Unowned handles allow lifecycle tests to substitute a fake launcher.
        init(pid: pid_t, ownsChild: Bool = false) {
            self.pid = pid
            self.ownsChild = ownsChild
        }

        deinit {
            guard ownsChild else { return }
            let child = pid
            // On success the shared bridge stays alive. Reaping never signals it,
            // and must not keep the caller waiting for the long-lived test to end.
            DispatchQueue.global(qos: .utility).async {
                var status: Int32 = 0
                while waitpid(child, &status, 0) == -1 && errno == EINTR {}
            }
        }

        static func launch(_ command: [String]) throws -> DetachedHost {
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            // A child inherits the signals its parent ignores and its thread blocks. SIGTERM is one
            // of them: commands ignore it, and threads of Swift's pool block it. Without it, a later
            // command could not stop this host.
            var mask = sigset_t()
            sigemptyset(&mask)
            try check(posix_spawnattr_setsigmask(&attributes, &mask))
            var defaults = sigset_t()
            sigfillset(&defaults)
            try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
            try check(posix_spawnattr_setflags(
                &attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
                    | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))

            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
                try check(posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0))
            }

            let arguments = (["/usr/bin/nohup"] + command).map { strdup($0) } + [nil]
            let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer {
                arguments.forEach { free($0) }
                environment.forEach { free($0) }
            }
            var child: pid_t = 0
            let result = arguments.withUnsafeBufferPointer { arguments in
                environment.withUnsafeBufferPointer { environment in
                    posix_spawn(&child, "/usr/bin/nohup", &actions, &attributes,
                                arguments.baseAddress!, environment.baseAddress!)
                }
            }
            try check(result)
            return DetachedHost(pid: child, ownsChild: true)
        }

        func terminate() async {
            guard ownsChild else { return }
            // Cancellation must not skip the grace period or SIGKILL escalation.
            // Blocking process work runs outside the cooperative executor.
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    var processes = self.ownedProcesses()
                    processes.forEach { $0.signal(SIGTERM) }
                    kill(-self.pid, SIGTERM)
                    Thread.sleep(forTimeInterval: 0.6)
                    // Session membership survives reparenting and child process
                    // groups. Remember descendants too, in case one used setsid.
                    let deadline = Date().addingTimeInterval(1)
                    repeat {
                        processes = self.ownedProcesses(remembering: processes)
                        processes.forEach { $0.signal(SIGKILL) }
                        kill(-self.pid, SIGKILL)
                        Thread.sleep(forTimeInterval: 0.02)
                        // Rescan even after the captured processes exit: a child
                        // may have forked into another group during escalation.
                        processes = self.ownedProcesses(remembering: processes)
                    } while processes.contains(where: { $0.isRunning }) && Date() < deadline
                    continuation.resume()
                }
            }
        }

        private static func check(_ status: Int32) throws {
            guard status == 0 else {
                throw LoupeError.failed(
                    "could not start the detached bridge host: \(String(cString: strerror(status)))")
            }
        }

        private func ownedProcesses(remembering previous: [HostProcess] = []) -> [HostProcess] {
            // libproc sizes this in processes, not bytes. Leave room for arrivals
            // between the sizing call and the snapshot.
            var pids = [pid_t](repeating: 0, count: max(0, Int(proc_listallpids(nil, 0))) + 64)
            let count = pids.withUnsafeMutableBytes { buffer in
                proc_listallpids(buffer.baseAddress, Int32(buffer.count))
            }
            let snapshot = pids.prefix(max(0, Int(count))).compactMap { HostProcess.read($0) }
            var owned = Dictionary(uniqueKeysWithValues: previous.map { ($0.pid, $0) })
            var parents: Set<pid_t> = [pid]
            for process in previous where process.isRunning { parents.insert(process.pid) }
            // Children may create their own groups/sessions, so also walk the
            // ancestry before terminating any parent and losing that connection.
            var changed = true
            while changed {
                changed = false
                for process in snapshot where !parents.contains(process.pid) {
                    if parents.contains(process.parent) || getsid(process.pid) == pid {
                        parents.insert(process.pid)
                        owned[process.pid] = process
                        changed = true
                    }
                }
            }
            if let host = HostProcess.read(pid) { owned[pid] = host }
            return Array(owned.values)
        }
    }
}

/// Start time guards against a descendant PID being reused during the grace period.
private struct HostProcess {
    let pid: pid_t
    let parent: pid_t
    let started: UInt64
    let microseconds: UInt64
    let status: UInt32

    static func read(_ pid: pid_t) -> HostProcess? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return HostProcess(pid: pid, parent: pid_t(info.pbi_ppid), started: info.pbi_start_tvsec,
                           microseconds: info.pbi_start_tvusec, status: info.pbi_status)
    }

    private var current: HostProcess? {
        guard let current = Self.read(pid), current.started == started, current.microseconds == microseconds else {
            return nil
        }
        return current
    }

    var isRunning: Bool {
        guard let current else { return false }
        return current.status != SZOMB
    }

    func signal(_ signal: Int32) {
        if current != nil { kill(pid, signal) }
    }
}
