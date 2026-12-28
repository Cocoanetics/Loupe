import Darwin
import Foundation
import Testing

@testable import LoupeKit

@Suite("Session server cancellation")
struct SessionServerCancellationTests {
    @Test func cancellingConnectionsReleasesAcceptThread() async throws {
        let listener = try SessionSocketListener()
        defer { close(listener.descriptor) }
        let connections = LiveSessionServer.acceptedConnections(on: listener.descriptor)
        let consumer = Task.detached {
            for await client in connections.stream { close(client) }
        }

        consumer.cancel()
        await consumer.value
        let stopped = await LiveSessionServer.waitForAcceptThread(connections.exited, timeout: .now() + 5)
        if !stopped {
            // Explicit stop releases the poll worker even if the stream's
            // cancellation callback regresses, before closing its descriptor.
            connections.stop()
            _ = await LiveSessionServer.waitForAcceptThread(connections.exited)
        }

        #expect(stopped, "cancelling the stream left its accept thread blocked")
    }

    @Test func cancellingAnEmptyRequestReleasesRead() async throws {
        let sockets = try SessionSocketPair()
        let watchdog = SocketShutdownWatchdog(descriptors: sockets.descriptors)
        defer {
            watchdog.stop()
            sockets.close()
        }
        let worker = SessionSocketWorker()
        let reader = await worker.startRead(from: sockets.first)
        let started = await Self.waitForTimeout(on: sockets.first, option: SO_RCVTIMEO)

        reader.cancel()
        let data = await reader.value

        #expect(started)
        #expect(data == nil)
        #expect(!watchdog.fired, "cancelling the request required a forced socket shutdown")
    }

    @Test func requestKeepsPartialDataAcrossReceiveTimeouts() async throws {
        let sockets = try SessionSocketPair()
        let watchdog = SocketShutdownWatchdog(descriptors: sockets.descriptors)
        defer {
            watchdog.stop()
            sockets.close()
        }
        let worker = SessionSocketWorker()
        let reader = await worker.startRead(from: sockets.first)
        let first = Data("partial ".utf8)
        let last = Data("request\n".utf8)

        #expect(Self.write(first, to: sockets.second) == first.count)
        // The socket's receive timeout is 100 ms. Keep the line open through
        // several timeouts before sending the rest of the same request.
        try? await Task.sleep(for: .milliseconds(350))
        #expect(Self.write(last, to: sockets.second) == last.count)
        let data = await reader.value

        #expect(data == Data("partial request\n".utf8))
        #expect(!watchdog.fired)
    }

    @Test func cancellingABlockedResponseReleasesWrite() async throws {
        let sockets = try SessionSocketPair()
        let watchdog = SocketShutdownWatchdog(descriptors: sockets.descriptors)
        defer {
            watchdog.stop()
            sockets.close()
        }
        var bufferSize: Int32 = 1024
        #expect(setsockopt(sockets.first, SOL_SOCKET, SO_SNDBUF, &bufferSize,
                          socklen_t(MemoryLayout<Int32>.size)) == 0)
        let worker = SessionSocketWorker()
        let writer = await worker.startWrite(Data(repeating: 65, count: 1_048_576), to: sockets.first)
        let started = await Self.offPool {
            var peer = pollfd(fd: sockets.second, events: Int16(POLLIN), revents: 0)
            return poll(&peer, 1, 1000) == 1
        }

        writer.cancel()
        switch await writer.result {
            case .failure(is CancellationError): break
            default: Issue.record("a cancelled response did not throw CancellationError")
        }

        #expect(started, "the writer did not fill its socket before cancellation")
        #expect(!watchdog.fired, "cancelling the response required a forced socket shutdown")
    }

    @Test func aDisconnectedClientFailsItsResponseWithoutASignal() async throws {
        let sockets = try SessionSocketPair()
        defer { close(sockets.first) }
        // As accepted in production, where nothing has suppressed the signal yet.
        var option: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        #expect(setsockopt(sockets.first, SOL_SOCKET, SO_NOSIGPIPE, &option, size) == 0)
        try LiveSessionServer.writeResponse(Data("ok".utf8), to: sockets.first)
        #expect(getsockopt(sockets.first, SOL_SOCKET, SO_NOSIGPIPE, &option, &size) == 0)
        // Required, not expected: without it the write below kills the test process.
        try #require(option != 0)
        close(sockets.second)
        #expect(throws: LoupeError.self) {
            try LiveSessionServer.writeResponse(Data("ok".utf8), to: sockets.first)
        }
    }

    private static func waitForTimeout(on descriptor: Int32, option: Int32) async -> Bool {
        await offPool {
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while ContinuousClock.now < deadline {
                var timeout = timeval()
                var size = socklen_t(MemoryLayout<timeval>.size)
                if getsockopt(descriptor, SOL_SOCKET, option, &timeout, &size) == 0,
                   timeout.tv_sec != 0 || timeout.tv_usec != 0 { return true }
                usleep(10_000)
            }
            return false
        }
    }

    private static func offPool<Value: Sendable>(
        _ operation: @escaping @Sendable () -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: operation()) }
        }
    }

    private static func write(_ data: Data, to descriptor: Int32) -> Int {
        data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
    }
}

/// Blocking socket calls must retain a real Task cancellation context without
/// occupying Swift's cooperative workers. A separate serial executor also lets
/// the test await readiness while the operation is still inside read or write.
private actor SessionSocketWorker {
    nonisolated let executor = SessionSocketExecutor()
    nonisolated var unownedExecutor: UnownedSerialExecutor { executor.asUnownedSerialExecutor() }

    func startRead(from descriptor: Int32) -> Task<Data?, Never> {
        Task { read(from: descriptor) }
    }

    func startWrite(_ data: Data, to descriptor: Int32) -> Task<Void, any Error> {
        Task { try write(data, to: descriptor) }
    }

    private func read(from descriptor: Int32) -> Data? {
        LiveSessionServer.readRequest(from: descriptor)
    }

    private func write(_ data: Data, to descriptor: Int32) throws {
        try LiveSessionServer.writeResponse(data, to: descriptor)
    }
}

private final class SessionSocketExecutor: SerialExecutor {
    private let queue = DispatchQueue(label: "LoupeTests.SessionSocketWorker")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedSerialExecutor()
        queue.async { job.runSynchronously(on: executor) }
    }
}

private struct SessionSocketPair: Sendable {
    let first: Int32
    let second: Int32
    var descriptors: [Int32] { [first, second] }

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        first = descriptors[0]
        second = descriptors[1]
        // Watchdog shutdown is cleanup, never a signal to the test process.
        var yes: Int32 = 1
        for descriptor in descriptors {
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        }
    }

    func close() {
        Darwin.close(first)
        Darwin.close(second)
    }
}

private struct SessionSocketListener {
    let descriptor: Int32

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(descriptor, 1) == 0 else {
            Darwin.close(descriptor)
            throw POSIXError(.EIO)
        }
        self.descriptor = descriptor
    }
}

/// A separate thread can release a regressed blocking read/write. Its intervention
/// fails the test, and it only shuts down descriptors while the fixture owns them.
private final class SocketShutdownWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private let timer: DispatchSourceTimer
    private let descriptors: [Int32]
    private var stopped = false
    private var expired = false

    init(descriptors: [Int32]) {
        self.descriptors = descriptors
        timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 15)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard !self.stopped else { return }
                self.expired = true
                for descriptor in self.descriptors { shutdown(descriptor, SHUT_RDWR) }
            }
        }
        timer.resume()
    }

    var fired: Bool { lock.withLock { expired } }

    func stop() {
        lock.withLock { stopped = true }
        timer.cancel()
    }
}
