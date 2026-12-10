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
