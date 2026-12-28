import Foundation
import LoupeCore
import LoupeKit
import SwiftMCP
import Testing

@testable import LoupeMCP
@testable import LoupeSim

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

    /// A host offering `loupe_capture` with these parameters, and the calls it gets.
    private func client(offering parameters: [String]) -> (client: LoupeHostClient, calls: Locked<[String]>) {
        let calls = Locked<[String]>([])
        let properties = Dictionary(uniqueKeysWithValues: parameters.map { ($0, JSONValue.object([:])) })
        let host = LoupeHost(url: URL(string: "http://127.0.0.1:9/mcp")!, toolPrefix: "ui_")
        let client = LoupeHostClient(host: host, transport: { message in
            guard case .request(let request) = message else { throw LoupeError.failed("not a request") }
            calls.withLock { $0.append(request.method) }
            // The tool is on the second page.
            guard request.method == "tools/list" else { return .response(id: request.id, result: ["content": []]) }
            guard request.params?.dictionaryValue?["cursor"] != nil else {
                return .response(id: request.id, result: ["tools": [], "nextCursor": "more"])
            }
            return .response(id: request.id, result: ["tools": .array([.object([
                "name": "ui_loupe_capture", "inputSchema": .object(["properties": .object(properties)])
            ])])])
        })
        return (client, calls)
    }

    @Test func anOlderHostIsRefusedBeforeTheCall() async throws {
        let target = try LoupeKit.Target.parse("sim:booted")
        let selected = LoupeHost.targetArguments(target, .init(display: 99))
        let old = client(offering: ["target"])
        let message = await failure { _ = try await old.client.call("loupe_capture", selected) }
        #expect(message?.contains("cannot select a display") == true)
        #expect(old.calls.value == ["tools/list", "tools/list"], "the call itself must not be sent")
        _ = try await old.client.call("loupe_capture", LoupeHost.targetArguments(target, .default))
        #expect(old.calls.value.last == "tools/call", "without a display an older host works as before")
        #expect(old.calls.value.count == 3)
    }

    @Test func aCurrentHostIsAskedOnce() async throws {
        let target = try LoupeKit.Target.parse("sim:booted")
        let selected = LoupeHost.targetArguments(target, .init(display: 3))
        let current = client(offering: ["target", "display"])
        for _ in 0..<2 { _ = try await current.client.call("loupe_capture", selected) }
        #expect(current.calls.value == ["tools/list", "tools/list", "tools/call", "tools/call"])
    }
}
