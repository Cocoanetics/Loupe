import Foundation
import LoupeCore

// The protocol a live session speaks. Deliberately its own layer: the client
// and the server both encode against these types and nothing else, so the one
// thing that must stay in step — the shape on the wire — is in one place.
//
// Nothing here is a compatibility surface. Both ends are the same binary: a
// client that finds a session started by an older build is free to fail, and a
// session idles itself out within the quarter hour anyway. Rename fields as
// clarity demands.
extension LiveSession {

    /// One request per connection. Screenshots dwarf the connection setup, and a
    /// request/response socket needs no framing, no multiplexing and no
    /// half-open state to get wrong.
    struct Request: Codable {
        var token: String
        var verb: String
        var capture: CaptureWire?
        var describe: DescribeWire?
        var action: ActionWire?
        var record: RecordWire?
        /// Simulator display for this request alone. Absent means the session's default.
        var display: Int?
        /// `act` with several steps, and `capture` for the picture after them, all
        /// answered under one display selection.
        var actions: [ActionWire]?
    }

    struct Response: Codable {
        var succeeded: Bool
        var error: String?
        var capture: CaptureResultWire?
        var nodes: [UINode]?
        var action: ActionResultWire?
        var info: String?
        var recording: RecordingResultWire?
        var actions: [ActionResultWire]?
    }

    /// `record-start`: where to film and for how long at most.
    struct RecordWire: Codable {
        var url: String
        var maxDuration: Double
        var frame: Frame?
        var element: String?
        var padding: Double?
        var pinStatusBar: Bool?

        init(url: URL, options: RecordOptions) {
            self.url = url.path
            maxDuration = options.maxDuration
            pinStatusBar = options.pinStatusBar
            switch options.region {
                case .frame(let frame): self.frame = frame
                case .element(let needle, let padding):
                    element = needle
                    self.padding = padding
                case nil: break
            }
        }

        var options: RecordOptions {
            var options = RecordOptions(maxDuration: maxDuration)
            options.pinStatusBar = pinStatusBar ?? false
            if let frame {
                options.region = .frame(frame)
            } else if let element {
                options.region = .element(element, padding: padding ?? 0)
            }
            return options
        }
    }

    /// `record-stop`: the file and, when the session could not crop at the
    /// source, the region the caller should crop to.
    struct RecordingResultWire: Codable {
        var url: String
        var duration: Double
        var bytes: Int
        var notes: [String]
        var region: Frame?
        var scale: Double?

        init(_ result: RecordingResult) {
            url = result.url.path
            duration = result.duration
            bytes = result.bytes
            notes = result.notes
            region = result.region
            scale = result.scale
        }

        var result: RecordingResult {
            var result = RecordingResult(
                url: URL(fileURLWithPath: url), duration: duration, bytes: bytes, notes: notes)
            result.region = region
            result.scale = scale
            return result
        }
    }

    struct CaptureWire: Codable {
        var region: Frame?
        // Optional so an older peer's payload still decodes; absent means points.
        var regionUnits: RegionUnits?
        var fullPage: Bool
        var settle: Bool
        var settleTimeout: Double

        init(_ options: CaptureOptions) {
            region = options.region
            regionUnits = options.regionUnits
            fullPage = options.fullPage
            settle = options.settle
            settleTimeout = options.settleTimeout
        }
        var options: CaptureOptions {
            CaptureOptions(
                region: region, regionUnits: regionUnits ?? .points, fullPage: fullPage,
                settle: settle, settleTimeout: settleTimeout)
        }
    }

    struct DescribeWire: Codable {
        var maxDepth: Int
        var interestingOnly: Bool
        var filter: String?
        // Optional so an older peer's payload still decodes; absent means the
        // pre-disclosure defaults. Miss these two and a session-driven describe
        // silently degrades to the full tree — no error anywhere, just the old
        // 20k-token answer back, in the mode long agent loops actually use.
        var scope: DescribeOptions.Scope?
        var root: String?

        init(_ options: DescribeOptions) {
            maxDepth = options.maxDepth
            interestingOnly = options.interestingOnly
            filter = options.filter
            scope = options.scope
            root = options.root
        }
        var options: DescribeOptions {
            DescribeOptions(
                maxDepth: maxDepth, interestingOnly: interestingOnly, filter: filter,
                scope: scope ?? .all, root: root)
        }
    }

    struct CaptureResultWire: Codable {
        var pngBase64: String
        var width: Double
        var height: Double
        var scale: Double
        var target: String
        var notes: [String]
        var crop: CaptureCrop?
        // Optional so an older peer's payload still decodes. Absent stays absent:
        // a context nobody measured must never authorize input.
        var simulatorContext: SimulatorCaptureContext?

        init(_ shot: Capture) {
            pngBase64 = shot.png.base64EncodedString()
            width = shot.pointSize.width
            height = shot.pointSize.height
            scale = shot.scale
            target = shot.target
            notes = shot.notes
            crop = shot.crop
            simulatorContext = shot.simulatorContext
        }
        var capture: Capture {
            Capture(
                png: Data(base64Encoded: pngBase64) ?? Data(),
                pointSize: CGSize(width: width, height: height),
                scale: scale, target: target, notes: notes, crop: crop,
                simulatorContext: simulatorContext)
        }
    }

    struct ActionResultWire: Codable {
        var succeeded: Bool
        var message: String
        var payload: String?

        init(_ result: ActionResult) {
            succeeded = result.ok
            message = result.message
            payload = result.payload
        }
        var result: ActionResult {
            ActionResult(ok: succeeded, message: message, payload: payload)
        }
    }

    /// `UIAction` carries associated values, so it travels as a tagged record
    /// rather than relying on synthesized enum coding, which would bake the case
    /// layout into the wire format.
    struct ActionWire: Codable {
        var kind: String
        var node: String?
        var text: String?
        var x: Double?
        var y: Double?
        /// Seconds: a wait's timeout, or how long a `longPress` holds.
        var timeout: Double?
        /// Opaque native-object token for `typeInto`. Absent for every other verb
        /// and for a path-only type. Not an element value.
        var nativeIdentity: String?

        init(_ action: UIAction) {
            nativeIdentity = nil
            switch action {
                // showMenu and cursorRightClick get kinds of their own rather than
                // flags on press/cursorclick: an older server decodes an unknown
                // kind to nil and refuses it, where a flag it did not know would be
                // dropped and run a press or a left click instead. focus and
                // confirm likewise, so neither can arrive as a press.
                case .press(let target), .scrollTo(let target), .showMenu(let target),
                    .doubleTap(let target), .focus(let target), .confirm(let target):
                    kind = Self.nodeVerbName(for: action)
                    node = target
                case .longPress(let target, let seconds):
                    kind = "longPress"
                    node = target
                    timeout = seconds
                case .setValue(let target, let value):
                    kind = "setValue"
                    node = target
                    text = value
                case .typeInto(let target, let value, let identity):
                    // A distinct kind makes older servers fail closed instead
                    // of ignoring the expected focus and typing elsewhere.
                    // The token has to travel with it: a server that kept only
                    // the path would accept a replacement field at that path.
                    kind = "typeInto"
                    node = target
                    text = value
                    nativeIdentity = identity
                case .click(let pointX, let pointY, let space, _),
                    .cursorRightClick(let pointX, let pointY, let space),
                    .cursorDoubleClick(let pointX, let pointY, let space):
                    kind = Self.pointerVerbName(for: action)
                    x = pointX
                    y = pointY
                    text = space.rawValue
                case .scroll(let deltaX, let deltaY, let target):
                    kind = "scroll"
                    x = deltaX
                    y = deltaY
                    node = target
                case .settle(let seconds):
                    kind = "settle"
                    timeout = seconds
                case .waitFor(let nodes, let failures, let gone, let seconds):
                    kind = gone ? "gone" : "await"
                    node = nodes.joined(separator: "|")
                    text = failures.joined(separator: "|")
                    timeout = seconds
                // Six verbs, one shape: the whole payload is a single string and
                // only the name differs, so they share a branch rather than six
                // near-identical ones.
                case .type(let payload), .key(let payload), .navigate(let payload),
                    .evaluate(let payload), .launch(let payload), .terminate(let payload):
                    kind = Self.textVerbName(for: action)
                    text = payload
            }
        }

        /// The wire name of a verb that names one element.
        private static func nodeVerbName(for action: UIAction) -> String {
            switch action {
                case .press: return "press"
                case .scrollTo: return "scrollto"
                case .showMenu: return "showMenu"
                case .doubleTap: return "doubleTap"
                case .focus: return "focus"
                case .confirm: return "confirm"
                default: return ""
            }
        }

        /// The wire name of a verb aimed at a point.
        private static func pointerVerbName(for action: UIAction) -> String {
            switch action {
                case .click(_, _, _, let viaCursor): return viaCursor ? "cursorclick" : "click"
                case .cursorRightClick: return "cursorRightClick"
                case .cursorDoubleClick: return "cursorDoubleClick"
                default: return ""
            }
        }

        /// The wire name of a verb whose entire payload is one string.
        ///
        /// Exhaustiveness still lives in `init(_:)` above — that is the switch the
        /// compiler makes you extend when a ``UIAction`` case is added — so this
        /// one can afford a default. An unnamed verb decodes back to nil on the
        /// far side, which surfaces as "unrecognized action" rather than a
        /// silently wrong one.
        private static func textVerbName(for action: UIAction) -> String {
            switch action {
                case .type: return "type"
                case .key: return "key"
                case .navigate: return "navigate"
                case .evaluate: return "evaluate"
                case .launch: return "launch"
                case .terminate: return "terminate"
                default: return ""
            }
        }

        var action: UIAction? {
            switch kind {
                case "press": return node.map { .press(node: $0) }
                case "scrollto": return node.map { .scrollTo(node: $0) }
                case "setValue":
                    guard let node, let text else { return nil }
                    return .setValue(node: node, value: text)
                case "typeInto":
                    guard let node, let text else { return nil }
                    return .typeInto(node: node, text: text, nativeIdentity: nativeIdentity)
                case "click", "cursorclick":
                    guard let x, let y else { return nil }
                    return .click(
                        x: x, y: y,
                        space: text.flatMap { CoordinateSpace(rawValue: $0) } ?? .windowPoints,
                        viaCursor: kind == "cursorclick")
                case "showMenu": return node.map { .showMenu(node: $0) }
                case "cursorRightClick":
                    guard let x, let y else { return nil }
                    return .cursorRightClick(
                        x: x, y: y,
                        space: text.flatMap { CoordinateSpace(rawValue: $0) } ?? .windowPoints)
                case "cursorDoubleClick":
                    guard let x, let y else { return nil }
                    return .cursorDoubleClick(
                        x: x, y: y,
                        space: text.flatMap { CoordinateSpace(rawValue: $0) } ?? .windowPoints)
                case "doubleTap": return node.map { .doubleTap(node: $0) }
                case "focus": return node.map { .focus(node: $0) }
                case "confirm": return node.map { .confirm(node: $0) }
                case "longPress":
                    guard let node, let timeout else { return nil }
                    return .longPress(node: node, duration: timeout)
                case "type": return text.map { .type($0) }
                case "key": return text.map { .key($0) }
                case "scroll":
                    guard let x, let y else { return nil }
                    return .scroll(dx: x, dy: y, node: node)
                case "navigate": return text.map { .navigate($0) }
                case "evaluate": return text.map { .evaluate($0) }
                case "launch": return text.map { .launch($0) }
                case "terminate": return text.map { .terminate($0) }
                case "settle": return .settle(timeout: timeout ?? 3)
                case "await", "gone":
                    let nodes = (node ?? "").split(separator: "|").map(String.init)
                    let failures = (text ?? "").split(separator: "|").map(String.init)
                    guard !nodes.isEmpty || !failures.isEmpty else { return nil }
                    return .waitFor(
                        nodes: nodes, failIf: failures, gone: kind == "gone", timeout: timeout ?? 10)
                default: return nil
            }
        }
    }
}
