import Foundation
import LoupeCore
import Testing

@testable import LoupeKit

@Suite("Interrupting a recording made through a session")
struct SessionRecordingInterruptTests {
    /// Ctrl-C while filming, and while the session is still starting to film.
    @Test(arguments: [false, true])
    func theRecordingIsStoppedAndHandedOver(_ whileStarting: Bool) async throws {
        let recorder = SlowRecorder()
        let name = "interrupt-\(UUID())"
        var options = Loupe.Options()
        options.driverFactory = { _, _ in recorder }
        let server = LiveSessionServer(
            name: name, target: Target(surface: .mac, locator: "Fixture"), options: options, idleTimeout: 0)
        let serving = Task { try await server.run() }
        defer { LiveSession.remove(name) }
        try #require(await eventually {
            FileManager.default.fileExists(atPath: LiveSession.descriptorURL(name).path)
        })

        let url = URL(fileURLWithPath: "/tmp/interrupt-\(UUID()).mov")
        let recording = Task {
            try await Loupe.record(Target(surface: .live, locator: name), to: url, stop: .cancelled)
        }
        let reached = await eventually {
            whileStarting ? recorder.events.contains("starting") : recorder.events.contains("filming")
        }
        #expect(reached)
        recording.cancel()
        let result = try await recording.value
        #expect(result.url == url)
        #expect(result.notes == ["finalized"])
        #expect(recorder.events == ["starting", "filming", "stopped"])
        #expect(await !server.recorder.isRecording)
        serving.cancel()
        try? await serving.value
    }

    private func eventually(_ condition: @Sendable () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}

/// Takes longer to start and to finalize than the client's receive timeout, so a
/// cancelled client has every chance to give up in between.
private final class SlowRecorder: RecordingDriver, @unchecked Sendable {
    let targetDescription = "mac:Fixture"
    private let lock = NSLock()
    private var log: [String] = []

    var events: [String] { lock.withLock { log } }
    private func note(_ event: String) { lock.withLock { log.append(event) } }

    func capture(_ options: CaptureOptions) async throws -> Capture { throw LoupeError.unsupported("fake") }
    func describe(_ options: DescribeOptions) async throws -> [UINode] { [] }
    func perform(_ action: UIAction) async throws -> ActionResult { ActionResult(message: "ok") }

    func startRecording(to url: URL, options: RecordOptions) async throws -> any RecordingHandle {
        note("starting")
        try await Task.sleep(for: .milliseconds(300))
        note("filming")
        return Handle(owner: self, url: url)
    }

    private struct Handle: RecordingHandle {
        let owner: SlowRecorder
        let url: URL

        func stop() async throws -> RecordingResult {
            try await Task.sleep(for: .milliseconds(300))
            owner.note("stopped")
            return RecordingResult(url: url, duration: 1, bytes: 1, notes: ["finalized"])
        }
    }
}
