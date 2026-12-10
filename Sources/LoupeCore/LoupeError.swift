import Foundation

public enum LoupeError: LocalizedError, Sendable {
    case unsupported(String)
    case targetNotFound(String)
    case nodeNotFound(String)
    case permissionDenied(String, remedy: String)
    case timeout(String)
    case failed(String)

    public var errorDescription: String? {
        switch self {
            case .unsupported(let what):
                return "Not supported on this target: \(what)"
            case .targetNotFound(let what):
                return "No such target: \(what)"
            case .nodeNotFound(let what):
                return "No element matching: \(what)"
            case .permissionDenied(let what, let remedy):
                return "Permission denied: \(what)\n  Fix: \(remedy)"
            case .timeout(let what):
                return "Timed out: \(what)"
            case .failed(let what):
                return what
        }
    }
}

extension LoupeError {
    /// "Nothing matches that exactly", with the elements that contain it.
    ///
    /// Shared so every way of resolving a name words its near misses the same.
    /// `note` adds a line before the advice, e.g. that the search stopped early
    /// and a miss is therefore not certain.
    public static func nearMisses(_ needle: String, candidates: [UINode], note: String? = nil) -> LoupeError {
        let noted = note.map { "\n  \($0)" } ?? ""
        guard !candidates.isEmpty else { return .nodeNotFound(needle + noted) }
        return .nodeNotFound(
            "\(needle) — nothing matches that exactly. \(candidates.count) element(s) contain "
                + "it:\n    " + listing(candidates) + noted
                + "\n  Name one exactly, or use its handle.")
    }

    /// More than one element matches a name equally well.
    ///
    /// An error rather than the first of them: pressing one of two identical
    /// "Delete" buttons is a guess, and a guess reads exactly like success.
    public static func ambiguous(_ needle: String, matches: [UINode], reason: String) -> LoupeError {
        .failed(
            "'\(needle)' is ambiguous — \(reason):\n    " + listing(matches)
                + "\n  Use the handle of the one you mean.")
    }

    /// One line per node, at most six, in the order given.
    private static func listing(_ nodes: [UINode]) -> String {
        let lines = nodes.prefix(6).map { node -> String in
            let name = node.label ?? node.value ?? node.id
            let identifier = node.identifier.map { " #\($0)" } ?? ""
            return "\(node.role) \"\(name)\"\(identifier) → \(node.id)"
        }
        return lines.joined(separator: "\n    ") + (nodes.count > 6 ? "\n    …" : "")
    }
}
