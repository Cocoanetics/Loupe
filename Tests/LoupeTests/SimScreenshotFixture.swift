import CoreGraphics
import Foundation
import LoupeCore
import Testing

@testable import LoupeSim

enum SimDisplayRecordings {
    static func data(_ name: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("Fixtures/SimulatorDisplays/\(name).json"))
    }

    static func inventory(_ name: String) throws -> SimulatorDisplayInventory {
        try SimulatorDisplayInventory(data: data(name))
    }

    static let ambiguous = Simctl.Output(status: 22, out: "", err: """
    An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=22):
    Cannot choose between 2 displays. Specify one with --display:
        --display=3  LCD-1 (primary-1) 2007x2853
        --display=1  LCD (primary) 1398x2034
    Invalid argument
    """)

    static let transient = Simctl.Output(status: 1, out: "", err: "Screen capture service not available.")
    static let device = SimulatorDevice(udid: "fixture", name: "Fixture", state: "Booted",
                                        runtime: "iOS", runtimeIdentifier: "fixture")

    static func png(width: Int = 1398, height: Int = 2034) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        return try ImageOps.encode(image)
    }
}

/// The same driver exercises the real file handoff and classification boundary.
final class SimScreenshotFixture: Sendable {
    struct State {
        var commands: [[String]] = []
        var budgets: [Double] = []
        var queries = 0
        var sleeps: [Double] = []
        var elapsed = 0.0
    }
    let state = Locked(State())
    let captureIO: SimulatorCaptureIO

    init(recordings: [String] = ["closed"], failures: [Simctl.Output] = [],
         images: [Int: Data]) throws {
        let inventories = try recordings.map(SimDisplayRecordings.inventory)
        let state = self.state
        captureIO = SimulatorCaptureIO(run: { args, budget in
            let index = state.withLock { value in
                value.commands.append(args)
                value.budgets.append(budget)
                return value.commands.count - 1
            }
            if index < failures.count { return failures[index] }
            let id = args.first(where: { $0.hasPrefix("--display=") })
                .flatMap { Int($0.dropFirst("--display=".count)) } ?? 1
            let png = try #require(images[id])
            let path = try #require(args.last)
            try png.write(to: URL(fileURLWithPath: path))
            return Simctl.Output(status: 0, out: "", err: "Wrote screenshot")
        }, inventory: { _, _ in
            let index = state.withLock { value in
                defer { value.queries += 1 }
                return min(value.queries, inventories.count - 1)
            }
            return inventories[index]
        }, now: {
            Date(timeIntervalSince1970: state.value.elapsed)
        }, sleep: { seconds in
            state.withLock { value in
                value.sleeps.append(seconds)
                value.elapsed += seconds
            }
        })
    }

    func driver(selection: SimulatorDisplaySelection = .automatic) -> SimDriver {
        SimDriver(displaySelection: selection, captureIO: captureIO)
    }
}
