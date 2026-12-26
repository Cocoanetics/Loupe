import CoreGraphics
import Foundation
import LoupeCore

/// The numeric simctl screen ID domain, not a UIKit or XCUI array index.
enum SimulatorDisplaySelection: Sendable {
    case automatic
    case id(Int)
}

/// Live display state from devicectl JSON v5. Never cached as active state.
struct SimulatorDisplay: Decodable, Equatable, Sendable {
    let displayId: Int
    let uniqueId: String
    let active: Bool
    let nativeSize: [Double]
    let pointScale: Double
    let currentOrientation: String
}

struct SimulatorDisplayInventory: Sendable {
    let displays: [SimulatorDisplay]

    init(data: Data) throws {
        do {
            let payload = try JSONDecoder().decode(SimulatorDisplayPayload.self, from: data)
            let entries = payload.result.displays
            guard payload.info.outcome == "success", payload.info.jsonVersion == 5, !entries.isEmpty,
                  Set(entries.map(\.displayId)).count == entries.count,
                  Set(entries.map(\.uniqueId)).count == entries.count,
                  entries.allSatisfy({ entry in
                      entry.displayId > 0 && UUID(uuidString: entry.uniqueId) != nil
                          && entry.nativeSize.count == 2
                          && entry.nativeSize.allSatisfy { $0.isFinite && $0 > 0 && $0.rounded() == $0 }
                          && entry.pointScale.isFinite && entry.pointScale > 0
                          && ["rot0", "rot90", "rot180", "rot270"].contains(entry.currentOrientation)
                  }) else {
                throw LoupeError.failed("unsupported or malformed display inventory")
            }
            displays = entries
        } catch {
            throw LoupeError.failed("could not read devicectl display inventory: \(error.localizedDescription)")
        }
    }

    func selected(_ selection: SimulatorDisplaySelection, device: String) throws -> SimulatorDisplay {
        let available = displays.map(\.displayId).sorted().map(String.init).joined(separator: ", ")
        switch selection {
            case .id(let identifier):
                guard let display = displays.first(where: { $0.displayId == identifier }) else {
                    throw LoupeError.failed(
                        "simulator \(device) has no display \(identifier); available IDs: \(available)")
                }
                return display
            case .automatic:
                let active = displays.filter(\.active)
                guard active.count == 1, let display = active.first else {
                    throw LoupeError.failed(
                        "simulator \(device) reports \(active.count) active displays; available IDs: \(available)")
                }
                return display
        }
    }
}

extension Simctl {
    /// Proven against a run-owned iPhone Duo on Xcode 27.2. Human output is kept
    /// separate; JSON goes to a unique file because stdout support varies by Xcode.
    static func displayInventory(_ udid: String, timeout: Double = 20) async throws -> SimulatorDisplayInventory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("loupe-displays-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let args = displayQueryArguments(udid, output: url, timeout: timeout)
        let output = try await ToolProcess.run(executable: URL(fileURLWithPath: "/usr/bin/xcrun"),
                                               arguments: args, timeout: min(20, timeout))
        try Task.checkCancellation()
        guard output.status == 0 else {
            throw LoupeError.failed("devicectl display query failed (exit \(output.status)): "
                                    + (String(data: output.err, encoding: .utf8) ?? "non-UTF8 diagnostics"))
        }
        return try SimulatorDisplayInventory(data: Data(contentsOf: url))
    }

    static func displayQueryArguments(_ udid: String, output: URL, timeout: Double) -> [String] {
        // devicectl accepts integer seconds only. ToolProcess still enforces the
        // exact (possibly fractional) remaining readiness budget independently.
        let seconds = Int(max(1, min(15, timeout).rounded(.up)))
        return ["devicectl", "device", "info", "displays", "--device", udid,
                "--timeout", String(seconds), "--json-output", output.path]
    }

    struct ScreenshotFailure: LocalizedError {
        let kind: SimulatorScreenshotFailureKind
        let message: String
        var errorDescription: String? { message }

        init(args: [String], output: Output) {
            message = Simctl.failureMessage(args: args, output: output)
            let diagnostic = output.diagnostics
            if output.status == 22,
               diagnostic.contains("(domain=NSPOSIXErrorDomain, code=22)"),
               diagnostic.range(of: #"Cannot choose between [0-9]+ displays\. Specify one with --display:"#,
                                options: .regularExpression) != nil {
                kind = .ambiguous
            } else if diagnostic.split(separator: "\n").contains("Screen capture service not available.") {
                // Exact startup diagnostic shipped by simctl, not a generic error substring.
                kind = .transient
            } else if diagnostic.contains("(domain=NSPOSIXErrorDomain, code=22)") {
                kind = .permanent
            } else {
                kind = .unknown
            }
        }
    }
}

/// Per-driver seam: no global overrides that can leak into concurrent captures.
struct SimulatorCaptureIO: Sendable {
    var run: @Sendable ([String], Double) async throws -> Simctl.Output
    var inventory: @Sendable (String, Double) async throws -> SimulatorDisplayInventory
    var now: @Sendable () -> Date
    var sleep: @Sendable (Double) async throws -> Void

    static let live = SimulatorCaptureIO(
        run: { try await Simctl.run($0, timeout: $1) },
        inventory: { try await Simctl.displayInventory($0, timeout: $1) },
        now: { Date() },
        sleep: { try await Task.sleep(for: .seconds($0)) })
}

private struct SimulatorDisplayPayload: Decodable {
    struct Info: Decodable { let outcome: String; let jsonVersion: Int }
    struct Result: Decodable { let displays: [SimulatorDisplay] }
    let info: Info
    let result: Result
}

enum SimulatorScreenshotFailureKind { case ambiguous, transient, permanent, unknown }
