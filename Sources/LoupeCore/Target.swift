import Foundation

/// Which surface a target lives on.
public enum Surface: String, Codable, Sendable, CaseIterable {
    case web
    case mac
    case sim
    /// A driver held open in its own process, addressed as `@name`.
    case live
}

/// A parsed target reference.
///
/// The string form is deliberately URI-ish and uniform across surfaces, so one
/// `--target` flag serves the whole tool and an agent only has to learn one
/// shape:
///
/// ```
/// web:https://example.com        an offscreen web view at a URL
/// https://example.com            (bare URLs imply web:)
/// mac:Safari                     frontmost window of an app, by name or bundle id
/// mac:Safari#2                   that app's window at index 2
/// mac:Safari@48211               that app's window by stable window id (also `#id=48211`)
/// mac:pid:4711                   by process id
/// mac:~/Build/Debug/MyApp.app    by path: the copy running from there, no other
/// sim:booted                     the booted simulator
/// sim:iPhone 17 Pro              by device name
/// sim:6805ED2E-71F6-…            by udid
/// ```
public struct Target: Codable, Hashable, Sendable, CustomStringConvertible {
    public var surface: Surface
    /// Everything after the scheme: a URL, app name/bundle id/path, udid, …
    public var locator: String
    /// Window index for `mac:` targets (`#2`), nil meaning "frontmost".
    public var windowIndex: Int?
    /// Window title substring for `mac:` targets (`#Health Dashboard`).
    ///
    /// Worth preferring over an index: indices are not stable. A transient panel
    /// — a password-autofill popup, a sheet — becomes window #0 and silently
    /// shifts everything, and accessibility only lists windows on the current
    /// Space, so a window can leave the list entirely.
    public var windowTitle: String?
    /// Stable window id for `mac:` targets (`@48211`, or `#id=48211`): the
    /// CGWindowID, which — unlike an index — does not change when other windows
    /// open, close or show a sheet, until the window itself closes.
    public var windowID: Int?

    public init(
        surface: Surface, locator: String, windowIndex: Int? = nil, windowTitle: String? = nil,
        windowID: Int? = nil
    ) {
        self.surface = surface
        self.locator = locator
        self.windowIndex = windowIndex
        self.windowTitle = windowTitle
        self.windowID = windowID
    }

    public var description: String {
        if surface == .live { return "@\(locator)" }
        var text = "\(surface.rawValue):\(locator)"
        if let windowID {
            text += "@\(windowID)"
        } else if let windowIndex {
            text += "#\(windowIndex)"
        } else if let windowTitle {
            text += "#\(windowTitle)"
        }
        return text
    }

    /// Where a relative path to an app starts. Nil is this process's current
    /// directory; a host answering calls for others sets the caller's.
    @TaskLocal public static var workingDirectory: URL?

    /// Read a target. The path to an app comes out absolute: a target is stored,
    /// and sent to other processes, and must keep naming the same copy there.
    public static func parse(_ raw: String) throws -> Target {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LoupeError.targetNotFound("empty target")
        }

        // `@name` addresses a live session (see LiveSession).
        if trimmed.hasPrefix("@") {
            let name = String(trimmed.dropFirst())
            guard !name.isEmpty else { throw LoupeError.targetNotFound("@ with no session name") }
            return Target(surface: .live, locator: name)
        }

        // Bare URLs and file paths to HTML are web targets.
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            || trimmed.hasPrefix("file://") {
            return Target(surface: .web, locator: trimmed)
        }

        guard let colon = trimmed.firstIndex(of: ":"),
            let surface = Surface(rawValue: String(trimmed[trimmed.startIndex..<colon]).lowercased())
        else {
            throw LoupeError.targetNotFound(
                "\(trimmed) — expected web:, mac: or sim: (or a bare http(s) URL)")
        }

        var locator = String(trimmed[trimmed.index(after: colon)...])
        var selector = WindowSelector()
        if surface == .mac { selector = WindowSelector.extract(from: &locator) }

        locator = locator.trimmingCharacters(in: .whitespaces)
        guard !locator.isEmpty else {
            throw LoupeError.targetNotFound("\(trimmed) — missing locator after \(surface.rawValue):")
        }
        if surface == .mac { locator = absoluteLocator(locator) }
        return Target(surface: surface, locator: locator, windowIndex: selector.index, windowTitle: selector.title,
            windowID: selector.id)
    }

    /// Whether `raw` reads as a target rather than an element: a `web:`, `mac:`
    /// or `sim:` scheme, a bare URL, or `@session`. Lets a verb take its target
    /// positionally, as in `loupe press mac:Mail#0 Save`.
    public static func isTarget(_ raw: String) -> Bool {
        (try? parse(raw)) != nil
    }

    // MARK: - Naming one copy of a Mac app

    /// `locator` with the path to an app made absolute, and anything else as it is.
    public static func absoluteLocator(_ locator: String) -> String {
        // A step may have a space after its colon, as in `launch: build/MyApp.app`.
        let trimmed = locator.trimmingCharacters(in: .whitespacesAndNewlines)
        return Target(surface: .mac, locator: trimmed).bundleURL?.path ?? locator
    }

    /// The process id of a `mac:pid:N` target.
    public var processIdentifier: Int32? {
        guard surface == .mac, locator.lowercased().hasPrefix("pid:") else { return nil }
        return Int32(locator.dropFirst(4).trimmingCharacters(in: .whitespaces))
    }

    /// The app bundle a `mac:` target names by path; nil when it names its app
    /// some other way.
    ///
    /// `com.example.app` can be a bundle id and `MyApp.app` a bundle in the
    /// current directory, so without a slash only a bundle that is there counts.
    public var bundleURL: URL? {
        guard surface == .mac else { return nil }
        // Also drops trailing slashes, which shell completion adds.
        let path = (locator as NSString).expandingTildeInPath
        // As a directory, or the last folder of the base would be replaced.
        let base = Self.workingDirectory.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        let url = URL(fileURLWithPath: path, relativeTo: base).absoluteURL
        let isBundle = path.hasSuffix(".app")
            && (path.contains("/") || FileManager.default.fileExists(atPath: url.path))
        guard path.hasPrefix("/") || isBundle else { return nil }
        return url
    }

    /// What to call this target in a file name: for a path the app alone, not
    /// every folder above it.
    public var shortName: String { bundleURL?.lastPathComponent ?? locator }

    /// Whether this names one running copy of a Mac app, by path or process id.
    /// Copies share their name and bundle id, so those can mean any of them.
    public var namesOneCopy: Bool { processIdentifier != nil || bundleURL != nil }

    /// The `#…` / `@id` suffix of a `mac:` locator.
    private struct WindowSelector {
        var index: Int?
        var title: String?
        var id: Int?

        /// Strip the selector off `locator`. A `#` number is an index, `#id=N`
        /// or `@N` a stable window id, anything else after `#` a title
        /// substring. Guards against eating a URL fragment.
        static func extract(from locator: inout String) -> WindowSelector {
            var result = WindowSelector()
            let hash = endOfPath(in: locator).map { locator[$0...].firstIndex(of: "#") }
                ?? locator.lastIndex(of: "#")
            if let hash {
                let text = String(locator[locator.index(after: hash)...])
                guard !text.isEmpty else { return result }
                if text.hasPrefix("id="), let id = Int(text.dropFirst(3)) {
                    result.id = id
                } else if let index = Int(text) {
                    result.index = index
                } else {
                    result.title = text
                }
                locator = String(locator[locator.startIndex..<hash])
            } else if let at = locator.lastIndex(of: "@"),
                let id = Int(locator[locator.index(after: at)...]) {
                result.id = id
                locator = String(locator[locator.startIndex..<at])
            }
            return result
        }

        /// Where the path to an app ends, nil when there is none. A selector can
        /// only follow it: a `#` further up belongs to a folder, such as `C#`.
        private static func endOfPath(in locator: String) -> String.Index? {
            locator.range(of: #"^[^#]*/.*?\.app/?(?=[#@]|$)"#, options: .regularExpression)?.upperBound
        }
    }
}
