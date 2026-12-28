import ArgumentParser
import Foundation
import LoupeKit

// MARK: - list

struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List targets you can point Loupe at: running apps, their windows, and simulators.")

    @Option(help: "Only apps whose name or bundle id contains this.")
    var app: String?

    @Option(
        help: ArgumentHelp(
            "Only windows whose title matches: a glob like 'CRATEFLOW*', or a plain substring.",
            valueName: "pattern"))
    var title: String?

    @Flag(help: "Emit JSON.")
    var json = false

    func run() async throws {
        if let client = try HostRoute.client() { return try await runOnHost(client) }
        try render(try await Inventory.collect())
    }

    /// Print the inventory after the `--app` and `--title` filters, so a
    /// forwarded listing reads exactly like a local one.
    func render(_ unfiltered: Inventory) throws {
        let inventory = unfiltered.filtered(app: app, title: title.map(TitlePattern.init))
        if json {
            print(try Out.json(inventory))
            return
        }
        print("Mac apps:")
        for app in inventory.apps {
            let windows = app.windows.isEmpty ? "" : "  (\(app.windows.count) window(s))"
            print("  mac:\(app.name)\(windows)   \(app.bundleID ?? "")")
            if let error = app.windowsError { print("    (\(error))") }
            for (position, title) in app.windows.enumerated() where !title.isEmpty {
                let index = app.windowIndices?[position] ?? position
                let id = position < app.windowIDs.count && app.windowIDs[position] != 0
                    ? " [id \(app.windowIDs[position])]" : ""
                print("    mac:\(app.name)#\(index)\(id)  \(title)")
            }
        }
        // A filter is about windows; simulators and the web hint would only be noise.
        if app != nil || title != nil { return }
        print("\nSimulators:")
        for device in inventory.simulators {
            let mark = device.state == "Booted" ? "●" : "○"
            print("  \(mark) sim:\(device.name)   \(device.runtime)   \(device.udid)")
        }
        if let error = inventory.simulatorsError {
            print("  (could not list them: \(error))")
        } else if inventory.simulators.isEmpty {
            print("  (none available)")
        }
        print("\nWeb: any URL, e.g. `loupe capture https://example.com`")
    }
}

// MARK: - at

/// The `loupe at` command. Named `AtCommand` because a two-letter type name
/// reads as an abbreviation; the command itself is still spelled `at`.
struct AtCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "at",
        abstract: "Say what element is at a point, without touching it.",
        discussion: """
            For checking your aim before committing. An agent reading a screenshot can
            confirm the point it measured lands on the control it meant, which is a far
            cheaper question than an unintended click.

            The coordinate takes the same spaces as `click`: bare numbers are window
            points, or prefix with `px:`, `n:` or `screen:`.
            """)

    @Argument(help: "Target to inspect.")
    var target: String

    @Argument(help: "Point, e.g. 120,340 or n:0.5,0.33.")
    var point: String

    @Flag(help: "Emit JSON.")
    var json = false

    @OptionGroup var display: DisplayOption

    func run() async throws {
        var space = CoordinateSpace.windowPoints
        var coordinates = point
        if let colon = point.firstIndex(of: ":"),
            let named = CoordinateSpace.parse(String(point[point.startIndex..<colon])) {
            space = named
            coordinates = String(point[point.index(after: colon)...])
        }
        let numbers = coordinates.split(separator: ",").compactMap {
            Double($0.trimmingCharacters(in: .whitespaces))
        }
        guard numbers.count == 2 else {
            throw ValidationError("point needs two numbers, e.g. 120,340 or n:0.5,0.33")
        }

        let node = try await Loupe.elementAt(
            try Target.parse(target), x: numbers[0], y: numbers[1], space: space,
            options: Loupe.Options(display: display.id))
        guard let node else {
            print("nothing at that point")
            throw ExitCode(1)
        }
        if json {
            print(try Out.json(node))
        } else {
            printNode(node)
        }
    }

    private func printNode(_ node: UINode) {
        var line = node.role
        if let label = node.label, !label.isEmpty { line += " \"\(label)\"" }
        if let identifier = node.identifier, !identifier.isEmpty { line += " #\(identifier)" }
        if !node.enabled { line += " (disabled)" }
        print(line)
        print("  handle: \(node.id)")
        print("  actions: \(node.actions.isEmpty ? "none" : node.actions.joined(separator: ", "))")
        if let frame = node.frame {
            print(
                String(
                    format: "  frame: x=%.0f y=%.0f w=%.0f h=%.0f", frame.x, frame.y, frame.width,
                    frame.height))
        }
    }
}

// MARK: - doctor

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check the permissions and tools each surface needs.",
        discussion: """
            With --request, asks macOS for whatever is missing instead of only \
            naming it. The system shows each prompt once per binary, so a client \
            that was already answered for — or whose grant a rebuild invalidated \
            — gets no dialog; that is reported, along with where to grant it by \
            hand. Screen Recording reaches a running process only after a restart. \
            Over SSH the grant follows the login, so the note names a LaunchAgent \
            in the GUI session or a granted host app instead of this binary.
            """)

    @Flag(help: "Ask the system for any missing permission, rather than only reporting it.")
    var request = false

    @Flag(help: "Emit the report as JSON.")
    var json = false

    func run() async throws {
        if let client = try HostRoute.client() { return try await runOnHost(client) }
        let requested = request ? await Diagnostics.requestAccess() : nil

        var report = await Diagnostics.run()
        report.requested = requested
        if json {
            // Everything goes in the one object. Printing the request lines as
            // prose first would leave stdout unparseable for anyone piping this
            // to jq, which is the only reason --json exists.
            let data = try JSONEncoder().encode(report)
            print(String(bytes: data, encoding: .utf8) ?? "")
        } else {
            for result in requested ?? [] {
                print("\(result.grant.rawValue): \(result.note)")
            }
            if requested != nil { print("") }
            for line in report.lines { print(line) }
        }
        if !report.allGood {
            if !json { print("\nSome surfaces are unavailable. Fix the items marked ✗ above.") }
            throw ExitCode(1)
        }
    }
}
