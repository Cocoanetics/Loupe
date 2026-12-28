import Foundation
import LoupeCore
import Testing

@testable import LoupeKit
@testable import LoupeSim

/// The recorded two-panel device behind a facade call or a session, with every
/// screenshot command observable. In "closed" display 1 is lit and 3 is not.
struct DisplayHarness {
    let fixture: SimScreenshotFixture
    /// What each driver was asked for.
    let requested = Locked<[Int?]>([])
    let drivers = Locked<[SimDriver]>([])

    init(_ recording: String = "closed") throws {
        fixture = try SimScreenshotFixture(recordings: [recording], images: [
            1: SimDisplayRecordings.png(), 3: SimDisplayRecordings.png(width: 2007, height: 2853)
        ])
    }

    /// The `--display` of every screenshot so far, nil for one without.
    var displays: [Int?] {
        fixture.state.value.commands.map { args in
            args.first { $0.hasPrefix("--display=") }.flatMap { Int($0.dropFirst("--display=".count)) }
        }
    }

    func driver(selection: SimulatorDisplaySelection = .automatic, pause: Bool = false) -> SimDriver {
        var captureIO = fixture.captureIO
        if pause {
            let run = captureIO.run
            captureIO.run = { args, budget in
                try await Task.sleep(for: .milliseconds(5))
                return try await run(args, budget)
            }
        }
        let driver = SimDriver(displaySelection: selection, captureIO: captureIO)
        driver.ready.value = .init(
            device: SimDisplayRecordings.device, scale: 3,
            scaleVerification: .init(verified: true, source: "fixture", reason: "fixture"),
            profilePixels: nil, notes: [])
        return driver
    }

    /// Options whose factory hands out an automatic driver, so an explicit display
    /// in a command can only have come from the invocation.
    func options(display: Int? = nil) -> Loupe.Options {
        var options = Loupe.Options(display: display)
        options.driverFactory = { _, options in
            requested.withLock { $0.append(options.display) }
            let made = driver()
            drivers.withLock { $0.append(made) }
            return made
        }
        return options
    }
}

/// The message `body` fails with, or nil when it does not.
func failure(_ body: () async throws -> Void) async -> String? {
    do {
        try await body()
        return nil
    } catch {
        return error.localizedDescription
    }
}
