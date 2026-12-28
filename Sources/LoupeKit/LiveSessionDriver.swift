import Darwin
import Foundation
import LoupeCore

/// A ``UIDriver`` that forwards every verb to a live session's process.
///
/// Because it is just another driver, `capture`, `describe`, `act`, `before` and
/// `after` all work against `@name` with no changes anywhere above this type.
public final class LiveSessionDriver: UIDriver, @unchecked Sendable {
    private let descriptor: LiveSession.Descriptor
    /// Overrides the session's display for this driver's requests, and only those.
    let display: Int?

    public convenience init(name: String) throws {
        try self.init(name: name, display: nil)
    }

    public init(name: String, display: Int?) throws {
        try Loupe.validateDisplay(display)
        self.descriptor = try LiveSession.load(name)
        self.display = display
    }

    public var targetDescription: String { "@\(descriptor.name) → \(descriptor.target)" }

    public func prepare() async throws {
        // The session prepared its driver when it opened; a ping just proves the
        // process is still answering rather than merely still running.
        _ = try await send(LiveSession.Request(token: descriptor.token, verb: "ping"))
    }

    public func capture(_ options: CaptureOptions) async throws -> Capture {
        try image(in: try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "capture", capture: LiveSession.CaptureWire(options),
                display: display)))
    }

    /// One request for a picture and the tree that belongs to it.
    func capture(_ options: CaptureOptions, describing describe: DescribeOptions) async throws
        -> (capture: Capture, roots: [UINode]) {
        let response = try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "capture", capture: LiveSession.CaptureWire(options),
                describe: LiveSession.DescribeWire(describe), display: display))
        guard let nodes = response.nodes else {
            throw LoupeError.failed("live session returned no element tree with its image")
        }
        return (try image(in: response), nodes)
    }

    /// The picture in a response. One of another display than was asked for comes
    /// from a session too old to know the field, which drops it without a word.
    private func image(in response: LiveSession.Response) throws -> Capture {
        guard let wire = response.capture else {
            throw LoupeError.failed("live session returned no image")
        }
        if let display, wire.simulatorContext?.displayID != display {
            throw LoupeError.failed(
                "live session '\(descriptor.name)' did not capture display \(display) — close and reopen it")
        }
        return wire.capture
    }

    public func describe(_ options: DescribeOptions) async throws -> [UINode] {
        let response = try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "describe",
                describe: LiveSession.DescribeWire(options), display: display))
        return response.nodes ?? []
    }

    public func perform(_ action: UIAction) async throws -> ActionResult {
        let response = try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "act", action: LiveSession.ActionWire(action),
                display: display))
        guard let wire = response.action else {
            throw LoupeError.failed("live session returned no action result")
        }
        return wire.result
    }

    /// Every action and the picture after them as one request, so the session runs
    /// them under one display selection with nothing in between.
    func act(_ actions: [UIAction], captureAfter: CaptureOptions?) async throws
        -> (results: [ActionResult], capture: Capture?) {
        let response = try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "act",
                capture: captureAfter.map { LiveSession.CaptureWire($0) },
                display: display, actions: actions.map { LiveSession.ActionWire($0) }))
        guard let results = response.actions, results.count == actions.count else {
            throw LoupeError.failed("live session returned no action results")
        }
        return (results.map(\.result), try captureAfter.map { _ in try image(in: response) })
    }

    /// Does nothing on purpose: the session outlives this command, which is the
    /// entire point. Close it explicitly with `loupe session close`.
    public func shutdown() async {}

    /// Ends the recording the session holds and returns what it filmed.
    public func stopRecording() async throws -> RecordingResult {
        // Ctrl-C is how a recording ends, so this runs in a task already cancelled.
        let response = try await send(
            LiveSession.Request(token: descriptor.token, verb: "record-stop"), cancellable: false)
        guard let wire = response.recording else {
            throw LoupeError.failed("live session returned no recording")
        }
        return wire.result
    }

    /// - Parameter cancellable: False for a request whose answer the caller needs even
    ///   when cancelled, because the session holds something only it can release.
    private func send(_ request: LiveSession.Request, cancellable: Bool = true) async throws
        -> LiveSession.Response {
        let socketFD = try connectToSession()
        defer { close(socketFD) }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try payload.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let written = write(socketFD, raw.baseAddress!.advanced(by: sent), raw.count - sent)
                guard written > 0 else { throw LoupeError.failed("write to live session failed") }
                sent += written
            }
        }
        // Signal end-of-request so the server can stop reading without needing a
        // length prefix.
        Darwin.shutdown(socketFD, SHUT_WR)

        // A compound request can wait on the screen for a while, so the read wakes
        // up to notice a cancelled caller and to give its thread back.
        var receiveTimeout = timeval(tv_sec: 0, tv_usec: 100_000)
        guard setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout,
                         socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw LoupeError.failed("could not set the live session's receive timeout")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            if cancellable { try Task.checkCancellation() }
            let bytesRead = read(socketFD, &buffer, buffer.count)
            if bytesRead < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                await Task.yield()
                continue
            }
            if bytesRead <= 0 { break }
            data.append(contentsOf: buffer[0..<bytesRead])
        }
        guard !data.isEmpty else {
            throw LoupeError.failed("live session closed the connection without replying")
        }
        let response = try JSONDecoder().decode(LiveSession.Response.self, from: data)
        if !response.succeeded { throw LoupeError.failed(response.error ?? "live session error") }
        return response
    }

    /// A connected socket to the session's loopback listener.
    ///
    /// A refused connection means the descriptor outlived the process that wrote
    /// it — a pid can be recycled, so `isAlive` is not proof — and a descriptor
    /// nobody can reach is worse than none, so it is dropped here.
    private func connectToSession() throws -> Int32 {
        let socketFD = socket(AF_INET, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw LoupeError.failed("could not create socket") }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = descriptor.port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(socketFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(socketFD)
            LiveSession.remove(descriptor.name)
            throw LoupeError.failed(
                "live session '\(descriptor.name)' is not answering on port \(descriptor.port); "
                    + "it has been forgotten. Reopen it.")
        }
        return socketFD
    }
}

/// Recording through a session: the session's own process films, so a recording
/// can span commands (`record start` … `act` … `record stop`), and a one-shot
/// `loupe record @name` works too. The region travels to the session, which
/// crops at the source when its driver can and otherwise resolves it there and
/// hands it back in the result for the caller to crop.
extension LiveSessionDriver: RecordingDriver {
    public var cropsRegionAtSource: Bool { true }

    public func startRecording(to url: URL, options: RecordOptions) async throws -> any RecordingHandle {
        // Abandoning this would leave the session filming with nobody to stop it. The
        // caller gets its handle, notices the cancellation next, and stops properly.
        _ = try await send(
            LiveSession.Request(
                token: descriptor.token, verb: "record-start",
                record: LiveSession.RecordWire(url: url, options: options), display: display),
            cancellable: false)
        return Handle(driver: self)
    }

    private struct Handle: RecordingHandle {
        let driver: LiveSessionDriver
        func stop() async throws -> RecordingResult { try await driver.stopRecording() }
    }
}
