import Foundation
import LoupeKit
import SwiftMCP
import Testing

@testable import LoupeMCP

@Suite("Display selection over MCP")
struct DisplayToolTests {
    private static let tools = [
        "loupe_capture", "loupe_describe", "loupe_act", "loupe_before", "loupe_after", "loupe_script",
        "loupe_session_open"
    ]

    /// Enough of a call for each tool to get as far as looking at its target.
    private func arguments(for tool: String, display: JSONValue) -> JSONDictionary {
        var out: JSONDictionary = ["target": .string("mac:Nope"), "display": display]
        switch tool {
            case "loupe_act": out["press"] = .string("Save")
            case "loupe_before", "loupe_after": out["session"] = .string("display-\(UUID())")
            case "loupe_session_open": out["name"] = .string("display-\(UUID())")
            case "loupe_script": out["source"] = .string("import XCUIAutomation\nXCUIApplication().screenshot()")
            default: break
        }
        return out
    }

    @Test func metadataOffersTheDisplayWhereItWorks() async throws {
        let metadata = await LoupeTools(prefix: "ui_").mcpToolMetadata
        let offering = metadata.filter { $0.parameters.contains { $0.name == "display" } }
        #expect(offering.map(\.name).sorted() == Self.tools.map { "ui_" + $0 }.sorted())
        for tool in offering {
            let parameter = try #require(tool.parameters.first { $0.name == "display" })
            #expect(!parameter.isRequired)
            #expect(parameter.description?.contains("simctl display ID") == true, "\(tool.name)")
        }
    }

    @Test(arguments: tools)
    func prefixedCallsHandTheDisplayToTheTarget(_ tool: String) async {
        let tools = LoupeTools(prefix: "ui_")
        var answer = ""
        do {
            // A script reports its failure instead of throwing it.
            let result = try await tools.callTool("ui_" + tool, arguments: arguments(for: tool, display: .integer(3)))
            answer = "\(result)"
        } catch {
            answer = error.localizedDescription
        }
        #expect(answer.contains("display 3 selects a simulator display, but mac:Nope is not a simulator"), "\(answer)")
    }

    @Test(arguments: tools)
    func prefixedCallsRefuseWhatIsNotAnID(_ tool: String) async {
        let tools = LoupeTools(prefix: "ui_")
        for display in [0, -1] {
            let message = await failure {
                _ = try await tools.callTool(
                    "ui_" + tool, arguments: arguments(for: tool, display: .integer(display)))
            }
            #expect(message?.contains("positive integer simctl display ID") == true, "\(message ?? "accepted")")
        }
        let fraction = await failure {
            _ = try await tools.callTool("ui_" + tool, arguments: arguments(for: tool, display: .double(1.5)))
        }
        #expect(fraction != nil)
    }

    @Test func recordingASessionOpenedOnADisplayIsRefused() async throws {
        let name = "display-\(UUID())"
        try LiveSession.save(.init(
            name: name, target: "sim:booted", port: 1, token: "t",
            pid: ProcessInfo.processInfo.processIdentifier, display: 3))
        defer { LiveSession.remove(name) }
        let message = await failure {
            _ = try await LoupeTools(prefix: "ui_").callTool("ui_loupe_record", arguments: [
                "target": .string("@\(name)"), "duration": .string("1s"), "region": .string("0,0,10,10")
            ])
        }
        #expect(message?.contains("recording cannot select simulator display 3") == true)
    }

    @Test func forwardedCallsKeepTheDisplay() throws {
        let target = try LoupeKit.Target.parse("sim:booted")
        let explicit = LoupeHost.targetArguments(target, .init(display: 3))
        #expect(explicit["display"] == .integer(3))
        #expect(explicit["target"] == .string("sim:booted"))
        #expect(LoupeHost.targetArguments(target, .default)["display"] == nil)
    }
}
