import Foundation
import Logging
import LoupeKit
import SwiftMCP

/// A host that holds Loupe's grants and drives the UI on the CLI's behalf.
///
/// Set `LOUPE_HOST` to the host's MCP URL and `loupe <verb>` and `loupe mcp`
/// forward there instead of driving the UI in this process. Unset, nothing
/// changes. Only HTTP(S) endpoints are understood; anything else is rejected
/// rather than silently ignored, because a typo would otherwise fall back to
/// driving the UI locally, which is exactly what the variable is set to avoid.
public struct LoupeHost: Sendable {
    public let url: URL
    /// What the host put in front of Loupe's tool names (`LOUPE_HOST_PREFIX`).
    public let toolPrefix: String
    /// Bearer token the host requires, if any. Never printed or logged.
    private let token: String?

    public init(url: URL, toolPrefix: String = "", token: String? = nil) {
        self.url = url
        self.toolPrefix = toolPrefix
        self.token = token
    }

    /// Headers sent with every relayed request.
    public var headers: [String: String] {
        token.map { ["Authorization": "Bearer \($0)"] } ?? [:]
    }

    /// Whether the host is this machine, where plain HTTP does not cross a network.
    public var isLoopback: Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "::1" || host == "127.0.0.1"
            || host.hasPrefix("127.") && host.split(separator: ".").count == 4
    }

    /// Secrets may travel to a loopback host or over HTTPS, never in clear text
    /// across a network.
    public var allowsSecrets: Bool {
        url.scheme?.lowercased() == "https" || isLoopback
    }

    /// Whether any argument asks for `{{ENV}}` expansion, i.e. will carry a secret.
    public static func carriesSecrets(_ arguments: [String]) -> Bool {
        arguments.contains { $0.contains("{{") }
    }

    /// What a hosted `doctor` prints for the host's `loupe_doctor` answer, and
    /// whether the report says every surface is usable. With `json` the host's
    /// own JSON is passed through, the same shape as the local `--json`.
    public static func doctorOutput(_ text: String, json: Bool) -> (lines: [String], allGood: Bool?) {
        guard let data = text.data(using: .utf8),
            let report = try? JSONDecoder().decode(Diagnostics.Report.self, from: data)
        else { return ([text], nil) }
        return (json ? [text] : report.lines, report.allGood)
    }

    /// The host named by the environment, `nil` when running standalone.
    public static func configured(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> LoupeHost? {
        guard let raw = environment["LOUPE_HOST"]?.trimmingCharacters(in: .whitespaces),
            !raw.isEmpty
        else { return nil }
        guard let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased()),
            url.host != nil
        else {
            throw LoupeError.failed(
                "LOUPE_HOST must be the host's MCP URL (http:// or https://), got '\(raw)'")
        }
        let host = LoupeHost(
            url: url, toolPrefix: environment["LOUPE_HOST_PREFIX"] ?? "",
            token: try token(environment))
        if host.token != nil, !host.allowsSecrets {
            throw LoupeError.failed(
                "refusing to send the LOUPE_HOST token to \(url.absoluteString): a bearer token "
                    + "may only go to a loopback host or an https:// one")
        }
        return host
    }
}

extension LoupeHost {
    /// What every forwarded call says about its target. An omitted display stays
    /// omitted, so the host picks the lit one or its session's default.
    public static func targetArguments(_ target: Target, _ options: Loupe.Options) -> JSONDictionary {
        var out: JSONDictionary = [
            "target": .string(target.description),
            "viewport": .string("\(Int(options.viewport.width))x\(Int(options.viewport.height))")
        ]
        if let profile = options.profile { out["profile"] = .string(profile) }
        if let display = options.display { out["display"] = .integer(display) }
        return out
    }

    /// The `loupe_act` arguments that say what one step says, or nil for a step
    /// `loupe_act` has no spelling for.
    ///
    /// Lives here rather than in the CLI so the mapping can be checked against
    /// ``ActionRequest``, which reads the same arguments back on the host.
    public static func actArguments(_ action: UIAction) -> JSONDictionary? {
        switch action {
            case .press(let node): return ["press": .string(node)]
            case .setValue(let node, let value): return ["setValue": .string("\(node)=\(value)")]
            case .showMenu(let node): return ["showMenu": .string(node)]
            case .type(let text): return ["type": .string(text)]
            case .key(let key): return ["key": .string(key)]
            case .navigate(let url): return ["open": .string(url)]
            case .launch(let app): return ["launch": .string(app)]
            case .typeInto, .scroll, .click, .cursorRightClick: return pointerArguments(action)
            // No argument of their own: `steps` carries them, and a host too old
            // to parse the step refuses it rather than running something else.
            case .doubleTap, .longPress, .cursorDoubleClick, .focus, .confirm:
                return ["steps": .array([.string(action.step)])]
            default: return nil
        }
    }

    /// Input steps: aimed at a point, or carried whole as a step when no single
    /// argument can say what they say.
    private static func pointerArguments(_ action: UIAction) -> JSONDictionary {
        switch action {
            case .scroll(let dx, let dy, nil): return ["scroll": .string("\(dx),\(dy)")]
            case .click(let x, let y, let space, let viaCursor):
                return [(viaCursor ? "cursorClick" : "click"): .string("\(space.stepPrefix)\(x),\(y)")]
            case .cursorRightClick(let x, let y, let space):
                return ["cursorRightClick": .string("\(space.stepPrefix)\(x),\(y)")]
            default: return ["steps": .array([.string(action.step)])]
        }
    }

    /// `LOUPE_HOST_TOKEN`, else the contents of the file `LOUPE_HOST_TOKEN_FILE`
    /// names. Error text names the file, never the token.
    static func token(_ environment: [String: String]) throws -> String? {
        let direct = environment["LOUPE_HOST_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct, !direct.isEmpty { return direct }
        guard let path = environment["LOUPE_HOST_TOKEN_FILE"], !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            throw LoupeError.failed("cannot read LOUPE_HOST_TOKEN_FILE at \(url.path)")
        }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}

/// What a forwarded tool call came back with.
public struct LoupeHostReply: Sendable {
    public let text: String
    public let images: [Data]
}

/// A connection to a ``LoupeHost``.
public actor LoupeHostClient {
    private let host: LoupeHost
    private let proxy: MCPServerProxy
    private var connected = false
    /// Stands in for the connection in tests.
    private let transport: Transport?
    /// Parameters of each tool the host offers, by its name there.
    private var offered: [String: Set<String>]?

    typealias Transport = @Sendable (JSONRPCMessage) async throws -> JSONRPCMessage

    public init(host: LoupeHost) {
        self.init(host: host, transport: nil)
    }

    init(host: LoupeHost, transport: Transport?) {
        self.host = host
        self.transport = transport
        self.proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: host.url, headers: host.headers)))
    }

    private func ensureConnected() async throws {
        guard !connected else { return }
        try await proxy.connect(clientName: "loupe", clientVersion: LoupeVersion.current)
        connected = true
    }

    /// Send a JSON-RPC request through untouched, which is how `loupe mcp` relays.
    func forward(_ message: JSONRPCMessage) async throws -> JSONRPCMessage {
        if let transport { return try await transport(message) }
        try await ensureConnected()
        return try await proxy.send(message)
    }

    /// Call one of Loupe's tools on the host by its bare `loupe_*` name.
    public func call(_ tool: String, _ arguments: JSONDictionary = [:]) async throws -> LoupeHostReply {
        if arguments["display"] != nil { try await requireDisplaySupport(tool) }
        let result = try await request(
            "tools/call", ["name": .string(host.toolPrefix + tool), "arguments": .object(arguments)], for: tool)
        let (joined, images) = Self.content(of: result)
        if result["isError"]?.boolValue == true {
            throw LoupeError.failed(joined.isEmpty ? "\(tool) failed on the host" : joined)
        }
        return LoupeHostReply(text: joined, images: images)
    }

    /// An older host ignores a parameter it does not know, so it would look at or act on
    /// another display and report success. Asked once per connection, and only when a
    /// display was requested.
    private func requireDisplaySupport(_ tool: String) async throws {
        let tools: [String: Set<String>]
        if let offered { tools = offered } else { tools = try await listTools() }
        offered = tools
        guard tools[host.toolPrefix + tool]?.contains("display") == true else {
            throw LoupeError.failed(
                "the host at \(host.url.absoluteString) cannot select a display: its \(tool) has no such "
                    + "parameter — update Loupe there, or omit --display")
        }
    }

    private func listTools() async throws -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        var cursor: String?
        repeat {
            let page = try await request(
                "tools/list", cursor.map { ["cursor": .string($0)] } ?? [:], for: "tools/list")
            for entry in page["tools"]?.arrayValue ?? [] {
                guard let tool = entry.dictionaryValue, let name = tool["name"]?.stringValue else { continue }
                let schema = tool["inputSchema"]?.dictionaryValue
                out[name] = Set((schema?["properties"]?.dictionaryValue ?? [:]).keys)
            }
            let next = page["nextCursor"]?.stringValue
            // A host repeating its cursor must not keep this going forever.
            cursor = next == cursor ? nil : next
        } while cursor != nil
        return out
    }

    private func request(_ method: String, _ params: JSONDictionary, for what: String) async throws
        -> JSONDictionary {
        let response = try await forward(
            .request(id: .string(UUID().uuidString), method: method, params: .object(params)))
        switch response {
            case .response(let data):
                guard let dictionary = data.result?.dictionaryValue else {
                    throw LoupeError.failed("host sent an unreadable answer to \(what)")
                }
                return dictionary
            case .errorResponse(let failure):
                throw LoupeError.failed("host refused \(what): \(failure.error.message)")
            default:
                throw LoupeError.failed("host sent an unexpected answer to \(what)")
        }
    }

    /// The text and images of a tool result's content blocks.
    private static func content(of result: JSONDictionary) -> (text: String, images: [Data]) {
        var text: [String] = []
        var images: [Data] = []
        for block in result["content"]?.arrayValue ?? [] {
            guard let item = block.dictionaryValue else { continue }
            switch item["type"]?.stringValue {
                case "text":
                    if let value = item["text"]?.stringValue { text.append(value) }
                case "image":
                    if let value = item["data"]?.stringValue, let data = Data(base64Encoded: value) {
                        images.append(data)
                    }
                default: break
            }
        }
        return (text.joined(separator: "\n"), images)
    }

    public func disconnect() async {
        if connected { await proxy.disconnect() }
        connected = false
    }
}

/// `loupe mcp` with a host: this process serves stdio and passes the tool
/// traffic to the host, so an agent's client sees the host's tools unchanged.
public final class LoupeRelayServer: MCPServer, Sendable {
    private let client: LoupeHostClient

    public init(host: LoupeHost) {
        self.client = LoupeHostClient(host: host)
    }

    public func handleMessage(_ message: JSONRPCMessage) async -> JSONRPCMessage? {
        guard case .request(let request) = message else { return nil }
        switch request.method {
            case "initialize":
                let asked = request.params?.dictionaryValue?["protocolVersion"]?.stringValue
                return .response(
                    id: request.id,
                    result: [
                        "protocolVersion": .string(asked ?? "2025-06-18"),
                        "capabilities": ["tools": [:]],
                        "serverInfo": ["name": "loupe", "version": .string(LoupeVersion.current)]
                    ])
            case "ping":
                return .response(id: request.id, result: [:])
            case "tools/list", "tools/call":
                do {
                    return try await client.forward(message)
                } catch {
                    return .errorResponse(
                        id: request.id,
                        error: .init(code: -32603, message: "host unreachable: \(error.localizedDescription)"))
                }
            default:
                return .errorResponse(
                    id: request.id, error: .init(code: -32601, message: "Method not found: \(request.method)"))
        }
    }

    public func handleRootsListChanged() async {}

    public func shutdown() async { await client.disconnect() }

    public static func serveOverStdio(host: LoupeHost) async throws {
        var logger = Logger(label: "dev.cocoanetics.loupe.mcp")
        logger.logLevel = .warning
        try await LoupeRelayServer(host: host).serve(over: [StdioTransport()], logger: logger)
    }
}
