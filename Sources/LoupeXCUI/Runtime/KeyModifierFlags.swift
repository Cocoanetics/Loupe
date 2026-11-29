import Foundation
import LoupeKit
import SwiftScriptInterpreter

/// The supported XCUI modifier subset, independent of Apple's test runner.
struct KeyModifierFlags: OptionSet, Sendable {
    let rawValue: UInt8

    static let command = Self(rawValue: 1 << 0)
    static let shift = Self(rawValue: 1 << 1)
    static let option = Self(rawValue: 1 << 2)
    static let control = Self(rawValue: 1 << 3)
    static let function = Self(rawValue: 1 << 4)
    private static let supported: Self = [.command, .shift, .option, .control, .function]

    static let typeName = "XCUIElement.KeyModifierFlags"
    static let typeNames = [typeName, "XCUIKeyModifierFlags"]
    static let members: [(String, Self)] = [
        ("command", .command), ("shift", .shift), ("option", .option),
        ("alternate", .option), ("control", .control), ("function", .function)
    ]

    static func named(_ name: String) throws -> Self {
        if name == "capsLock" || name == "alphaShift" {
            throw invalid("unsupported flag '\(name)' — Caps Lock is not supported")
        }
        guard let flags = members.first(where: { $0.0 == name })?.1 else {
            throw invalid("unknown flag '\(name)' — use command, shift, option/alternate, control or function")
        }
        return flags
    }

    /// Only the outer argument may be an array or a legacy modifier string.
    static func parse(_ value: Value) throws -> Self {
        switch value {
            case .string(let text):
                if text.isEmpty { return [] }
                return try text.components(separatedBy: "+").reduce(Self()) { flags, token in
                    try flags.union(legacyToken(token))
                }
            case .array(let values):
                return try values.reduce(Self()) { try $0.union(flag($1)) }
            default:
                return try flag(value)
        }
    }

    private static func flag(_ value: Value) throws -> Self {
        switch value {
            case .opaque(let type, let carrier as Self) where typeNames.contains(type):
                guard carrier.rawValue & ~supported.rawValue == 0 else {
                    throw invalid("unknown carrier bits \(carrier.rawValue)")
                }
                return carrier
            case .enumValue(let type, let name, let payload)
                where type.isEmpty || typeNames.contains(type):
                guard payload.isEmpty else { throw invalid("flag '\(name)' cannot have a payload") }
                return try named(name)
            default:
                throw invalid("expected a key modifier flag, got \(Boxing.describe(value))")
        }
    }

    private static func legacyToken(_ token: String) throws -> Self {
        switch token.trimmingCharacters(in: .whitespaces).lowercased() {
            case "cmd", "command", "meta", "⌘": return .command
            case "shift", "⇧": return .shift
            case "alt", "opt", "option", "⌥": return .option
            case "ctrl", "control", "⌃": return .control
            case "fn", "function": return .function
            case "capslock", "alphashift":
                throw invalid("unsupported flag '\(token)' — Caps Lock is not supported")
            default:
                throw invalid("unknown modifier token '\(token)'")
        }
    }

    /// Stable ordering also deduplicates aliases and repeated array entries.
    static func key(_ key: String, modifiers: Value, target: Target) throws -> String {
        let flags = try parse(modifiers)
        if !flags.isEmpty {
            switch try modifierSurface(for: target) {
                case .sim:
                    throw invalid("modifier flags are unsupported on sim: targets — use an unmodified key")
                case .web where flags.contains(.function):
                    throw invalid("function is unsupported on web: targets")
                default: break
            }
        }
        let tokens: [(Self, String)] = [
            (.command, "cmd"), (.shift, "shift"), (.option, "option"), (.control, "ctrl"), (.function, "fn")
        ]
        return (tokens.filter { flags.contains($0.0) }.map(\.1) + [key]).joined(separator: "+")
    }

    /// A live session forwards to another target; inspect its descriptor before
    /// acquiring a driver so it cannot bypass that surface's modifier limits.
    private static func modifierSurface(for target: Target) throws -> Surface {
        do {
            var resolved = target
            var visited: Set<String> = []
            while resolved.surface == .live {
                guard visited.insert(resolved.locator).inserted else {
                    throw invalid("cyclic live session target")
                }
                resolved = try Target.parse(LiveSession.load(resolved.locator).target)
            }
            return resolved.surface
        } catch { throw Boxing.runtimeError(error) }
    }

    private static func invalid(_ message: String) -> RuntimeError {
        .invalid("typeKey(_:modifierFlags:): \(message)")
    }
}
