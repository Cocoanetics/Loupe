import Darwin
import Foundation
import LoupeCore
import LoupeWeb

/// Runs inside the session's own process: owns the real driver and answers
/// requests until it is closed or goes idle.
public final class LiveSessionServer: @unchecked Sendable {
    let name: String
    let target: Target
    private let options: Loupe.Options
    private let idleTimeout: TimeInterval
    private let token = UUID().uuidString

    private var driver: (any UIDriver)?
    var shouldStop = false

    /// The recording held between `record start` and `record stop`, if any.
    let recorder = SessionRecorder()

    /// Tracks liveness for the idle watchdog. An actor rather than a lock:
    /// NSLock is unavailable from async contexts under Swift 6, and this is
    /// touched from the connection handler and the watchdog task.
    private actor Clock {
        private var lastUsed = Date()
        func touch() { lastUsed = Date() }
        func idleSeconds() -> TimeInterval { Date().timeIntervalSince(lastUsed) }
    }
    private let clock = Clock()

    /// A bound listening socket and the port the kernel picked for it.
    private struct Listener {
        var socketFD: Int32
        var port: UInt16
    }

    public init(
        name: String, target: Target, options: Loupe.Options = .default,
        idleTimeout: TimeInterval = 900
    ) {
        self.name = name
        self.target = target
        self.options = options
        self.idleTimeout = idleTimeout
    }

    /// Binds, publishes the descriptor, and serves until closed. Never returns
    /// normally except on shutdown.
    public func run() async throws {
        FileHandle.standardError.write(Data("Serving session '\(name)'\n".utf8))
        let driver = try await MainActor.run { try Loupe.driver(for: target, options: options) }
        FileHandle.standardError.write(Data("Preparing session driver (including initial navigation)\n".utf8))
        try await driver.prepare()
        if let web = driver as? WebDriver, await web.pageStateReadTimedOut {
            let note = "Page-state read exceeded the navigation budget; using the requested URL. "
                + "WebKit may still be unresponsive\n"
            FileHandle.standardError.write(Data(note.utf8))
        }
        self.driver = driver

        let listener = try bindLoopback()
        defer {
            close(listener.socketFD)
            LiveSession.remove(name)
        }
        try publish(port: listener.port)
        let connections = Self.acceptedConnections(on: listener.socketFD)

        let watchdog = startIdleWatchdog()
        defer { watchdog?.cancel() }

        for await clientFD in connections.stream {
            await handle(clientFD)
            if shouldStop { break }
        }
        // Let the accept thread finish before its descriptor can be reused by
        // another socket. Closing a listener does not reliably release accept.
        connections.stop()
        _ = await Self.waitForAcceptThread(connections.exited)
        // A recording nobody stopped must still end properly, or the file is
        // unplayable and a simctl child is left filming. Cancellation follows
        // this same cleanup path instead of exiting before children are gone.
        await recorder.abandon()
        await driver.shutdown()
    }

    /// Listen on an ephemeral loopback port. Loopback because nothing about this
    /// belongs on a network; ephemeral because a fixed port would collide with
    /// the second session and with whatever else the user is running.
    private func bindLoopback() throws -> Listener {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw LoupeError.failed("could not create listening socket") }
        var yes: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0  // ephemeral
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(socketFD, 8) == 0 else {
            throw LoupeError.failed("could not listen on loopback")
        }

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &actual) {
            _ = $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(socketFD, $0, &length)
            }
        }
        return Listener(socketFD: socketFD, port: UInt16(bigEndian: actual.sin_port))
    }

    /// Write the descriptor that makes this session findable, and say so on
    /// stderr — the caller usually backgrounded us and has nothing else to go on.
    private func publish(port: UInt16) throws {
        try LiveSession.save(
            LiveSession.Descriptor(
                name: name, target: target.description, port: port, token: token,
                pid: ProcessInfo.processInfo.processIdentifier, display: options.display,
                selectsDisplay: true))
        FileHandle.standardError.write(
            Data("loupe: session '\(name)' listening on 127.0.0.1:\(port)\n".utf8))
    }

    private func startIdleWatchdog() -> Task<Void, Never>? {
        guard idleTimeout > 0 else { return nil }
        let clock = self.clock
        let name = self.name
        let timeout = self.idleTimeout
        return Task.detached {
            while true {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                let idle = await clock.idleSeconds()
                guard idle > timeout else { continue }
                // Exiting is the cleanup: the descriptor goes with it, and a stale
                // web view is exactly what we do not want lingering on someone's Mac.
                FileHandle.standardError.write(
                    Data("loupe: session '\(name)' idle for \(Int(idle))s — exiting\n".utf8))
                LiveSession.remove(name)
                exit(0)
            }
        }
    }

    private func handle(_ clientFD: Int32) async {
        defer { close(clientFD) }
        guard let data = Self.readRequest(from: clientFD) else { return }

        var response = LiveSession.Response(succeeded: false)
        do {
            let request = try JSONDecoder().decode(LiveSession.Request.self, from: data)
            guard request.token == token else {
                response.error = "bad token"
                try? reply(response, to: clientFD)
                return
            }
            await clock.touch()
            guard let driver else { throw LoupeError.failed("session has no driver") }
            response = try await respond(to: request, on: driver)
        } catch {
            response = LiveSession.Response(
                succeeded: false, error: (error as? LoupeError)?.errorDescription ?? "\(error)")
        }
        try? reply(response, to: clientFD)
    }

    static func readRequest(from clientFD: Int32) -> Data? {
        // A connected client may not have sent its request yet. Wake the read
        // periodically so cancellation can still stop the session promptly.
        var receiveTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
        guard setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout,
                         socklen_t(MemoryLayout<timeval>.size)) == 0 else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            guard !Task.isCancelled else { return nil }
            let bytesRead = read(clientFD, &buffer, buffer.count)
            if bytesRead < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            if bytesRead <= 0 { break }
            data.append(contentsOf: buffer[0..<bytesRead])
            if data.last == 0x0A { break }
        }
        return Task.isCancelled || data.isEmpty ? nil : data
    }

    private func reply(_ response: LiveSession.Response, to clientFD: Int32) throws {
        let data = try JSONEncoder().encode(response)
        try Self.writeResponse(data, to: clientFD)
    }

    static func writeResponse(_ data: Data, to clientFD: Int32) throws {
        // A client that stops reading must not keep shutdown waiting in write.
        var sendTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
        guard setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout,
                         socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw LoupeError.failed("could not set response timeout")
        }
        // A cancelled client is gone before its answer. That fails this one write;
        // the default signal would end the session's whole process.
        var noSignal: Int32 = 1
        guard setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw LoupeError.failed("could not suppress SIGPIPE on the response")
        }
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                try Task.checkCancellation()
                let written = Darwin.write(
                    clientFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                if written < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                try Task.checkCancellation()
                guard written > 0 else { throw LoupeError.failed("write failed") }
                sent += written
            }
        }
    }
}

extension LiveSessionServer {
    struct Connections: Sendable {
        let stream: AsyncStream<Int32>
        let exited: DispatchSemaphore
        let stop: @Sendable () -> Void
    }

    private final class AcceptCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false

        var requested: Bool { lock.withLock { stopped } }
        func request() { lock.withLock { stopped = true } }
    }

    /// Poll on a dedicated thread so the main actor stays free for WebKit.
    /// Nonblocking accept and a bounded poll keep cancellation independent of
    /// whether shutdown releases an accept call on the listening socket.
    static func acceptedConnections(on listenFD: Int32) -> Connections {
        let exited = DispatchSemaphore(value: 0)
        let cancellation = AcceptCancellation()
        let stop: @Sendable () -> Void = { cancellation.request() }
        let stream = AsyncStream<Int32> { continuation in
            continuation.onTermination = { _ in stop() }
            let thread = Thread {
                defer {
                    continuation.finish()
                    exited.signal()
                }
                let flags = fcntl(listenFD, F_GETFL)
                guard flags >= 0, fcntl(listenFD, F_SETFL, flags | O_NONBLOCK) == 0 else { return }
                while !cancellation.requested {
                    var socket = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&socket, 1, 100)
                    if cancellation.requested { return }
                    if ready <= 0 {
                        guard ready == 0 || errno == EINTR else { return }
                        continue
                    }
                    guard socket.revents & Int16(POLLIN) != 0 else { return }
                    let clientFD = accept(listenFD, nil, nil)
                    if clientFD < 0 {
                        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                        return
                    }
                    // Some platforms inherit the listener's nonblocking flag;
                    // request reads use a receive timeout instead of spinning.
                    let clientFlags = fcntl(clientFD, F_GETFL)
                    guard !cancellation.requested, clientFlags >= 0,
                          fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK) == 0 else {
                        close(clientFD)
                        continue
                    }
                    if case .terminated = continuation.yield(clientFD) {
                        close(clientFD)
                        return
                    }
                }
            }
            thread.stackSize = 512 * 1024
            thread.start()
        }
        return Connections(stream: stream, exited: exited, stop: stop)
    }

    static func waitForAcceptThread(
        _ exited: DispatchSemaphore, timeout: DispatchTime = .distantFuture
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: exited.wait(timeout: timeout) == .success)
            }
        }
    }
}
