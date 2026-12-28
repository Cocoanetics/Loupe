import ArgumentParser
import Foundation
import LoupeKit
import Testing

@testable import loupe

@Suite("--display on the command line")
struct DisplayOptionCLITests {
    private func parse<Command>(_ arguments: [String], as type: Command.Type = Command.self) throws -> Command {
        try #require(try LoupeCommand.parseAsRoot(arguments) as? Command)
    }

    private func store(_ current: CurrentTarget) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("current-\(UUID()).json")
        try CurrentTarget.save(current, to: url)
        return url
    }

    private static let commands: [[String]] = [
        ["capture", "sim:booted"], ["describe", "sim:booted"], ["act", "sim:booted", "--press", "Save"],
        ["before", "s", "sim:booted"], ["after", "s"], ["at", "sim:booted", "1,2"],
        ["sim", "geometry", "--device", "booted"], ["script", "flow.swift"],
        ["session", "open", "sim:booted", "--as", "phone"], ["session", "serve", "sim:booted", "--as", "phone"],
        ["use", "sim:booted"], ["press", "Save"], ["set", "Name", "x"], ["type", "x"], ["key", "return"],
        ["open", "app://x"], ["reveal", "Save"], ["wait", "Save"], ["tap", "1,2"]
    ]

    /// One test rather than one per command: building the command tree is slow in a debug
    /// build, and doing it on every thread at once starves the timed tests alongside.
    @Test func everyTargetedCommandTakesAPositiveID() async {
        for command in Self.commands {
            #expect(throws: Never.self, "\(command)") {
                _ = try LoupeCommand.parseAsRoot(command + ["--display", "3"])
            }
            #expect(throws: (any Error).self, "\(command)") {
                _ = try LoupeCommand.parseAsRoot(command + ["--display", "0"])
            }
            await Task.yield()
        }
    }

    @Test func onlyPositiveIntegersAreIDs() throws {
        #expect(try DisplayOption.parse(["--display", "3"]).id == 3)
        #expect(try DisplayOption.parse([]).id == nil)
        for invalid in [["--display", "0"], ["--display=-1"], ["--display", "abc"], ["--display", "1.5"]] {
            do {
                _ = try DisplayOption.parse(invalid)
                Issue.record("accepted \(invalid)")
            } catch {
                #expect(DisplayOption.message(for: error).contains("positive integer simctl display ID"))
            }
        }
        #expect(throws: (any Error).self) { try DisplayOption.parse(["--display", "-1"]) }
        #expect(throws: (any Error).self) { try DisplayOption.parse(["--display"]) }
    }

    @Test func parsedIDReachesTheOptions() throws {
        let capture = try parse(["capture", "sim:booted", "--display", "3"], as: loupe.Capture.self)
        #expect(capture.target.options().display == 3)
        let plain = try parse(["capture", "sim:booted"], as: loupe.Capture.self)
        #expect(plain.target.options().display == nil)
        let press = try parse(["press", "sim:booted", "Save", "--display", "3"], as: loupe.PressCommand.self)
        #expect(try press.resolved().options.display == 3)
        let after = try parse(["after", "s", "--display", "3"], as: loupe.After.self)
        #expect(after.display.id == 3)
        let geometry = try parse(
            ["sim", "geometry", "--device", "booted", "--display", "3"], as: loupe.Sim.Geometry.self)
        #expect(geometry.display.id == 3)
    }

    @Test func sessionArgumentsCarryTheDisplayToTheServer() throws {
        let target = try LoupeKit.Target.parse("sim:booted")
        let arguments = LiveSession.serveArguments(for: target, name: "phone", scale: 2, display: 3)
        let serve = try parse(arguments, as: loupe.Session.Serve.self)
        #expect(serve.options.display == 3)
        let plain = LiveSession.serveArguments(for: target, name: "phone")
        #expect(plain == ["session", "serve", "sim:booted", "--as", "phone"])
        #expect(try parse(plain, as: loupe.Session.Serve.self).options.display == nil)
    }

    @Test func helpExplainsTheOption() {
        for help in [
            LoupeCommand.helpMessage(for: loupe.Capture.self), LoupeCommand.helpMessage(for: loupe.PressCommand.self),
            LoupeCommand.helpMessage(for: loupe.Session.Open.self)
        ] {
            #expect(help.contains("--display <id>"))
            #expect(help.contains("inactive"))
        }
    }

    @Test func rememberedDisplayAppliesOnlyWithTheRememberedTarget() throws {
        let url = try store(CurrentTarget(target: "sim:booted", display: 3))
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CurrentTarget.load(from: url)?.display == 3)
        for (arguments, expected) in [
            (["capture"], 3), (["capture", "--display", "1"], 1), (["capture", "sim:other"], nil),
            (["capture", "--session", "phone"], nil)
        ] as [([String], Int?)] {
            let capture = try parse(arguments, as: loupe.Capture.self)
            #expect(capture.target.options(from: url).display == expected, "\(arguments)")
        }
        for (arguments, expected) in [
            (["press", "Save"], 3), (["press", "Save", "--display", "1"], 1),
            (["press", "sim:other", "Save"], nil), (["press", "Save", "--session", "phone"], nil)
        ] as [([String], Int?)] {
            let press = try parse(arguments, as: loupe.PressCommand.self)
            #expect(try press.resolved(from: url).options.display == expected, "\(arguments)")
        }
    }

    @Test func targetsRememberedBeforeDisplaysStillLoad() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("current-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"target":"sim:booted","setAt":"2026-01-01T00:00:00Z"}"#.utf8).write(to: url)
        let current = try #require(CurrentTarget.load(from: url))
        #expect(current.target == "sim:booted" && current.display == nil)
    }

    @Test(arguments: [
        ["record", "sim:booted", "--display", "3"], ["record", "@phone", "start", "--display", "3"],
        ["record", "@phone", "stop", "--display", "3"]
    ])
    func recordingRefusesADisplay(_ arguments: [String]) {
        do {
            _ = try LoupeCommand.parseAsRoot(arguments)
            Issue.record("accepted \(arguments)")
        } catch {
            #expect(LoupeCommand.message(for: error).contains("recording cannot select simulator display 3"))
        }
    }

    @Test func useRefusesADisplayItsTargetCannotHave() {
        for (arguments, reason) in [
            (["use", "mac:Finder", "--display", "3"], "is not a simulator"),
            (["use", "--display", "3"], "name one")
        ] {
            do {
                _ = try LoupeCommand.parseAsRoot(arguments)
                Issue.record("accepted \(arguments)")
            } catch {
                #expect(LoupeCommand.message(for: error).contains(reason))
            }
        }
    }

    @Test func openingASessionRefusesADisplayBeforeSpawning() async throws {
        let name = "display-\(UUID())"
        let request = SessionLauncher.Request(
            target: try LoupeKit.Target.parse("mac:Finder"), name: name, display: 3, remember: false)
        do {
            try await SessionLauncher.open(request)
            Issue.record("opened a session")
        } catch {
            #expect(error.localizedDescription.contains("mac:Finder is not a simulator"))
        }
        let log = LiveSession.registryRoot.appendingPathComponent("\(name).log")
        #expect(!FileManager.default.fileExists(atPath: log.path))
    }
}
