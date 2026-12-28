import Darwin
import Foundation
import LoupeKit
import LoupeMedia
import LoupeSim
import LoupeXCUI
import SwiftMCP

// See the note on `LoupeMCPServer` below.
// swiftlint:disable file_length

/// Loupe's verbs as MCP tools, so an agent driven through ACP/acpx gets exactly
/// what the CLI has.
///
/// Two deliberate differences from the CLI: images come back **inline** as
/// content blocks rather than as file paths (an agent cannot open a file it was
/// merely told about), and they are downscaled first — a full 5K capture costs
/// roughly 2,500 image tokens, which makes a screenshot-driven loop expensive
/// fast.
///
/// The tools live in this file because `@MCPServer` only discovers `@MCPTool`
/// members declared in the actor's own body; everything else is in
/// `LoupeMCPServer+Support.swift`.
///
/// Which is also why `file_length` and `type_body_length` are off for this file:
/// the usual remedy is to split the type across extensions, and doing that would
/// silently unregister every tool moved out. What is left here is one small helper and the tools'
/// own documentation — and that documentation is load-bearing, since a tool an
/// agent is not told about is a tool it does not use.
@MCPServer(name: "loupe", version: "0.2.0")
// swiftlint:disable:next type_body_length
public actor LoupeMCPServer {

    /// Longest edge, in pixels, of images handed back to the model.
    private let maxEdge: Int

    /// The last comparison per session.
    ///
    /// The numbers alone were not enough: `loupe_after` hands back an inline
    /// image to look at, but posting the proof takes files, and until
    /// `loupe_diff_report` carried their paths there was no way to learn them on
    /// the success path — only in the error text when the two captures matched.
    private var lastReports: [String: DiffReport] = [:]

    public init(maxEdge: Int = 1400) {
        self.maxEdge = maxEdge
    }

    /// Stays here rather than in the support file because it reads `maxEdge`,
    /// which `private` scopes to this file.
    private func image(_ png: Data) throws -> MCPImage {
        MCPImage(data: try ImageOps.fit(png, maxEdge: maxEdge), mimeType: "image/png")
    }

    /// Crop by pixels of the image `image(_:)` would return for `png` — which
    /// `fit` may have shrunk — by cropping the full-resolution pixels they stand for.
    private func returnedPixels(of png: Data, crop: Frame) throws -> Data {
        let full = try ImageOps.decode(png)
        let factor = min(1, Double(maxEdge) / Double(max(full.width, full.height, 1)))
        return try ImageOps.crop(
            png,
            toPixels: CGRect(
                x: crop.x / factor, y: crop.y / factor,
                width: crop.width / factor, height: crop.height / factor)
        ).png
    }

    // MARK: - Tools

    /// List everything you can point Loupe at: running Mac apps with their window
    /// titles, and the simulators on this machine. Call this first if you are not
    /// certain how an app or device is named — guessing target names is the most
    /// common cause of a failed call.
    /// Mac apps and simulators are listed independently: if `simctl` does not
    /// answer, the apps still come back, with `simulatorsError` saying why the
    /// simulators are missing. An app that did not answer Accessibility in time
    /// carries `windowsError`: its empty `windows` means unknown, not none.
    /// - Returns: JSON with `apps`, `simulators`, and whether Accessibility is granted.
    @MCPTool(readOnlyHint: true)
    public func loupe_list_targets() async throws -> String {
        try Self.encode(await Inventory.collect())
    }

    /// Screenshot a target and return the image.
    ///
    /// Targets: `https://example.com` or `web:<url>` for a page in an invisible
    /// web view; `mac:Safari`, `mac:com.apple.Safari`, `mac:pid:123`, `mac:Safari#2`
    /// for a Mac app window, or `mac:/path/to/MyApp.app` for the copy running from
    /// that path when several run; `sim:booted`, `sim:iPhone 17 Pro`, `sim:<udid>` for a
    /// simulator. Mac windows are captured even when occluded, minimized or hidden,
    /// and nothing is brought to the front — the user is never interrupted.
    /// - Parameter target: What to capture.
    /// - Parameter fullPage: Web only — capture the whole scrollable page.
    /// - Parameter settle: Wait for the screen to stop changing first. Default true.
    ///
    /// Regions are `x,y,w,h` with the origin at the **top-left**, x right, y down.
    /// In `points` (the default) they are in the space `loupe_describe` reports
    /// frames in, so an element's frame can be passed back as is:
    ///
    /// - Mac window: **global screen points**, not window-relative. A window at
    ///   screen `200,150` has its top-left at region `200,150`.
    /// - Simulator: device screen points. Web: CSS pixels of the viewport (or the
    ///   page, with `fullPage`).
    ///
    /// Pixels are points × the backing scale (2 on Retina). The image returned here
    /// is also downscaled so its longest edge is at most 1400 px, so its pixels are
    /// often neither. With `regionUnits: "pixels"`, the region is measured on the
    /// image this tool returns **uncropped**: a band 380 px down a returned 1400 px
    /// wide full capture is `region: "0,380,1400,320", regionUnits: "pixels"`,
    /// whatever the window's position or scale. The crop comes back at full
    /// resolution (downscaled only if it is itself over 1400 px).
    /// - Parameter target: What to capture.
    /// - Parameter fullPage: Web only — capture the whole scrollable page.
    /// - Parameter settle: Wait for the screen to stop changing first. Default true.
    /// - Parameter region: Optional crop as `x,y,w,h`, top-left origin, in `regionUnits`.
    /// - Parameter regionUnits: `points` (default; the space `loupe_describe` uses)
    ///   or `pixels` of the image this tool returns uncropped.
    /// - Parameter viewport: Web viewport as `WxH` CSS pixels, default `1280x900`.
    /// - Parameter scale: Web backing scale, default 2.0.
    /// - Parameter profile: Named persistent web profile, so logins survive between calls.
    /// - Parameter display: Simulator only: a positive simctl display ID. Omit for whichever
    ///   display is lit, or an `@session`'s own default. An inactive display can be captured,
    ///   though not described or acted on. An unknown ID fails and lists the available ones.
    @MCPTool(readOnlyHint: true)
    public func loupe_capture(
        target: String,
        fullPage: Bool? = nil,
        settle: Bool? = nil,
        region: String? = nil,
        regionUnits: String? = nil,
        viewport: String? = nil,
        scale: Double? = nil,
        profile: String? = nil,
        display: Int? = nil
    ) async throws -> MCPImage {
        let wanted = captureOptions(fullPage: fullPage, settle: settle, region: region)
        let pixels = try Self.regionUnits(regionUnits) == .pixels
        var whole = wanted
        if pixels { whole.region = nil }
        let shot = try await Loupe.capture(
            try Target.parse(target),
            options: try options(viewport: viewport, scale: scale, profile: profile, display: display),
            capture: whole)
        guard pixels, let crop = wanted.region else { return try image(shot.png) }
        return try image(try returnedPixels(of: shot.png, crop: crop))
    }

    /// Read a target's element tree — one indented line per element, ending in
    /// the `[handle]` that `loupe_act` takes. Use this instead of guessing
    /// coordinates from a screenshot.
    ///
    /// Answers arrive progressively, so the first call is cheap:
    ///
    /// - A line ending `… 14 children not expanded — depth cap reached
    ///   (describe at w0/g0/l0)` means there is more under it. Pass that handle
    ///   as `at` to open just that branch. Nothing is ever dropped silently; if
    ///   a branch is missing, it is named and counted.
    /// - On macOS the menu bar arrives collapsed to one line per menu, because on
    ///   a real app it was 73% of the whole answer. `describe at mb/i3` opens one.
    ///   `press "Quit"` still finds menu items — resolution is unaffected.
    ///
    /// - Parameter target: What to inspect.
    /// - Parameter depth: Maximum tree depth, default 24. Counts levels you can
    ///   *see*: scaffolding a caller never sees no longer spends the budget.
    /// - Parameter at: Start at this handle instead of the top — the drill-in.
    /// - Parameter filter: Only return elements whose label, value or id contains this.
    ///   Filters the output, not the walk — on a big window `depth` is what makes
    ///   this fast, and a filtered full-depth read is the slowest way to ask.
    /// - Parameter includeAll: Include layout-only nodes too. Default false, which keeps the tree small.
    /// - Parameter menus: Expand the whole macOS menu bar. Default false.
    /// - Parameter actions: Show what each element advertises it can do. Off by
    ///   default because most of them are UI chrome repeated on every container.
    ///   Worth turning on when a `press` did nothing and you need to know whether
    ///   the control claims to support it.
    /// - Parameter format: `outline` (default) or `json`. JSON carries frames,
    ///   actions and the raw native roles, which the outline leaves out; it costs
    ///   about four times the bytes to say the same thing.
    /// - Parameter viewport: Web viewport as `WxH`.
    /// - Parameter profile: Named persistent web profile.
    /// - Parameter display: Simulator only: a simctl display ID, as in `loupe_capture`. Refused
    ///   on an inactive display and on a device with several.
    /// - Returns: The indented outline, or a JSON array of element trees.
    @MCPTool(readOnlyHint: true)
    public func loupe_describe(
        target: String,
        depth: Int? = nil,
        at: String? = nil,
        filter: String? = nil,
        includeAll: Bool? = nil,
        menus: Bool? = nil,
        actions: Bool? = nil,
        format: String? = nil,
        viewport: String? = nil,
        profile: String? = nil,
        display: Int? = nil
    ) async throws -> String {
        let parsed = try Target.parse(target)
        let describe = DescribeOptions(
            maxDepth: depth ?? 24, interestingOnly: !(includeAll ?? false), filter: filter,
            // A filter is a search: it has to look everywhere, or it reports
            // "no match" for an element that exists and is one call away.
            scope: ((menus ?? false) || filter != nil) ? .all : .primary, root: at)
        let nodes = try await Loupe.describe(
            parsed, options: try options(viewport: viewport, scale: nil, profile: profile, display: display),
            describe: describe)
        // A field's value can hold an interpolated secret; scrub before it reaches
        // the transcript.
        if (format ?? "outline").lowercased() == "json" {
            return Secrets.redact(try Self.encode(nodes))
        }
        let header = "\(target) — \(Outline.census(nodes))"
        return Secrets.redact(
            Outline.render(nodes, header: header, actions: actions ?? false))
    }

    /// Interact with a target, then return a screenshot of the result.
    ///
    /// The steps you supply run in a sensible order (launch, open, press, set,
    /// click, type, key, scroll) against a **single** session, so "open this page
    /// then click that" is one call. This matters: a web target is a fresh page
    /// load per call, so splitting the click and the screenshot across two calls
    /// would throw away the state the click produced.
    ///
    /// Supply `steps` to preserve an explicit order. If you are about to call this several times
    /// in a row — the same button repeatedly, or press-then-check-then-press —
    /// use `loupe_script` instead: it runs the whole sequence in one call and
    /// returns the values you asked for rather than a screenshot per step.
    ///
    /// Mac apps are driven through the accessibility API — the user's cursor never
    /// moves and the app is never brought forward. Simulator input goes through
    /// the XCUITest bridge.
    /// - Parameter target: What to act on.
    /// - Parameter steps: Ordered `kind:argument` steps, overriding individual action parameters when nonempty.
    ///   Target a simulator element with `scroll:0,300@sidebar`. On macOS `focus:<element>` gives a
    ///   field keyboard focus with `AXFocused`, in the background — the way into a field with no
    ///   `AXPress`, such as a SwiftUI SecureField — and `confirm:<element>` is its Return:
    ///   `["focus:Password", "type:{{APP_PASSWORD}}", "confirm:Password"]`.
    /// - Parameter press: Element id, identifier or label to activate.
    /// - Parameter setValue: `<element>=<text>`, sets a value directly (full Unicode, no keystrokes). For a
    ///   secret, pass `<element>={{ENV_VAR_NAME}}` — the value is read from the environment on this machine, so
    ///   it never enters your context.
    ///   The result reports what the field reads afterwards. That is the field,
    ///   not proof the app committed the value — an app can update the control,
    ///   reformat what you wrote, and still keep its own. SwiftUI keeps a write
    ///   to a field that is not being edited out of its model entirely; `focus:`
    ///   it and type instead. When it matters, check what the app produced (a
    ///   confirmation, a button that enabled), and prefer letting the app fill a
    ///   value over writing it yourself.
    /// - Parameter showMenu: Element id, identifier or label whose context menu to open (macOS),
    ///   with the `AXShowMenu` action — no pointer movement, works in the background. The
    ///   menu's items then resolve by name, so follow it with `press` in the same `steps`:
    ///   `["showmenu:Row 1", "press:Rename"]`. The menu is a window of its own and does not
    ///   appear in the returned screenshot. It is closed when the call ends; use an `@session`
    ///   target to keep it open across calls.
    /// - Parameter click: `x,y` in window points, when there is no element to name.
    ///   Prefix to change space: `screen:1500,900`, `px:240,680`, `n:0.35,0.62`.
    /// - Parameter cursorClick: Same coordinates, but a **real** mouse click.
    ///   AppKit discards a synthetic click sent to a background app before
    ///   `mouseDown:` runs, and plenty of controls either expose no AX action or
    ///   advertise one they do not implement — so when `press` does nothing and
    ///   nothing else explains it, this is the answer. It briefly activates the
    ///   app and moves the pointer, then puts both back, which makes it the one
    ///   action here the user can see happen.
    /// - Parameter cursorRightClick: Same coordinates, but a **real** secondary
    ///   click (macOS), for an element that does not advertise `AXShowMenu` —
    ///   prefer `showMenu` when it does. Same refusal rules and the same visible
    ///   side effects as `cursorClick`.
    /// - Parameter type: Text to type into whatever has focus.
    /// - Parameter key: A key such as `return`, `tab`, `escape`, `down`, or `cmd+s`.
    /// - Parameter scroll: `dx,dy`.
    /// - Parameter open: A URL or deep link to open in the target.
    /// - Parameter launch: An app to launch — bundle id, app name, or `.app` path.
    /// - Parameter display: Simulator only: a simctl display ID, as in `loupe_capture`, for the
    ///   steps and the screenshot alike. Input is refused, with nothing delivered, on an
    ///   inactive display and on a device with several.
    @MCPTool
    public func loupe_act(
        target: String,
        steps: [String]? = nil,
        press: String? = nil,
        setValue: String? = nil,
        showMenu: String? = nil,
        click: String? = nil,
        cursorClick: String? = nil,
        cursorRightClick: String? = nil,
        type: String? = nil,
        key: String? = nil,
        scroll: String? = nil,
        open: String? = nil,
        launch: String? = nil,
        viewport: String? = nil,
        profile: String? = nil,
        display: Int? = nil
    ) async throws -> MCPImage {
        let pending = try ActionRequest(
            press: press, setValue: setValue, showMenu: showMenu, click: click,
            cursorClick: cursorClick, cursorRightClick: cursorRightClick,
            type: type, key: key, scroll: scroll,
            open: open, launch: launch, steps: steps).actions()
        guard !pending.isEmpty else {
            throw LoupeError.failed(
                "no action given — supply at least one of "
                    + "steps/press/setValue/showMenu/click/cursorClick/cursorRightClick/type/key/"
                    + "scroll/open/launch")
        }
        let (_, shot) = try await Loupe.act(
            try Target.parse(target),
            actions: pending,
            options: try options(viewport: viewport, scale: nil, profile: profile, display: display),
            captureAfter: .default)
        guard let shot else { throw LoupeError.failed("actions ran but no screenshot was produced") }
        return try image(shot.png)
    }

    /// Record a simulator, a Mac window or a live session to video while a few
    /// steps run, and get back the file paths — not the video, which is too big
    /// to hand back inline.
    ///
    /// Use this when a still cannot show what happened: a button animating, a
    /// transition, a progress indicator. The video is H.264 MP4, which GitHub and
    /// GitLab play inline when attached; `gif` adds an animated GIF for places
    /// that only take images, with still stretches folded into single frames so
    /// it stays small. A recording shows everything on screen, secrets
    /// included — nothing is redacted, unlike `loupe_describe`.
    ///
    /// The call is bounded: it ends after the steps plus a half-second tail, at
    /// `duration`, or when `until` shows up (30 s at most), and never runs past
    /// 120 s. Give at least one of the three; there is no Ctrl-C here.
    /// - Parameter target: `sim:booted`, `mac:Notes` or `@session`. Web pages cannot be recorded,
    ///   nor can a session opened with a `display`.
    /// - Parameter out: Where to write the video. Relative paths resolve against the
    ///   run's directory; omit for a timestamped file in its evidence directory. A
    ///   `.gif` name asks for the GIF alone.
    /// - Parameter duration: How long to film, e.g. `5s` or `500ms`. Alternative to `until`.
    /// - Parameter until: Film until this element shows up: `A|B`, `!X` as a failure (as in `wait`).
    /// - Parameter region: Keep only `x,y,w,h` in points, top-left origin. Unlike
    ///   `loupe_capture`, a Mac window's region is window-relative here.
    /// - Parameter element: Keep only this element's frame, with 8 pt of padding.
    /// - Parameter steps: Ordered steps as `kind:argument`, the way `loupe --step` spells
    ///   them (`set:Email=a@b.c`, `press:Login`, `await:Dashboard@10`, `click:n:0.5,0.5`,
    ///   `wait:2`). They run exactly in this order and win over the single-step
    ///   parameters below, which run in `loupe_act`'s fixed order.
    /// - Parameter press: Element to activate while filming.
    /// - Parameter setValue: `<element>=<text>`, as in `loupe_act`.
    /// - Parameter click: `x,y` in window points, as in `loupe_act`.
    /// - Parameter type: Text to type into whatever has focus.
    /// - Parameter key: A key such as `return` or `cmd+s`.
    /// - Parameter scroll: `dx,dy`.
    /// - Parameter open: A URL or deep link to open first.
    /// - Parameter launch: An app to launch first.
    /// - Parameter tail: How long to keep filming after the steps, default `500ms`.
    /// - Parameter timeout: Seconds to wait for `until`, default 30.
    /// - Parameter padding: Points added around `element` on every side, default 8.
    /// - Parameter gif: Also write an animated GIF next to the video.
    /// - Parameter fps: GIF: frames sampled per second, default 10.
    /// - Parameter maxSize: Video and GIF: fit inside this box, keeping the shape and never
    ///   scaling up. `WxH` (e.g. `1280x720`) as given, `N` for `NxN`, or `720p`, `1080p`,
    ///   `1440p`, `4k`, which turn for a portrait picture. Default: the video stays native
    ///   (within H.264's limit), the GIF fits `800x800`. Not with `appStore`.
    /// - Parameter threshold: GIF: how different a frame must be (0–1) to count as changed, default 0.002.
    /// - Parameter loop: GIF: play forever (default) or once.
    /// - Parameter appStore: Render an App Store preview instead: the accepted
    ///   resolution for the device class, 30 fps, held to 15 s and cut at 30 s,
    ///   H.264 with a silent stereo track, and a simulator's status bar pinned
    ///   to 9:41 while filming.
    /// - Parameter appStoreDevice: `iphone`, `ipad` or `mac` for `appStore`.
    ///   Default: `mac` for a Mac window, otherwise by the picture's shape.
    /// - Returns: JSON with `videoPath`, `gifPath`, `duration`, `bytes` and `notes`.
    @MCPTool
    public func loupe_record(
        target: String,
        out: String? = nil,
        duration: String? = nil,
        until: String? = nil,
        region: String? = nil,
        element: String? = nil,
        steps: [String]? = nil,
        press: String? = nil,
        setValue: String? = nil,
        click: String? = nil,
        type: String? = nil,
        key: String? = nil,
        scroll: String? = nil,
        open: String? = nil,
        launch: String? = nil,
        tail: String? = nil,
        timeout: Double? = nil,
        padding: Double? = nil,
        gif: Bool? = nil,
        fps: Double? = nil,
        maxSize: String? = nil,
        threshold: Double? = nil,
        loop: Bool? = nil,
        appStore: Bool? = nil,
        appStoreDevice: String? = nil
    ) async throws -> String {
        let parsed = try Target.parse(target)
        let pending: [UIAction]
        if let steps, !steps.isEmpty {
            pending = try steps.map(UIAction.parse(step:))
        } else {
            pending = try ActionRequest(
                press: press, setValue: setValue, click: click, type: type, key: key, scroll: scroll,
                open: open, launch: launch).actions()
        }
        let request = RecordRequest(
            out: out, duration: duration, until: until, region: region, element: element,
            gif: gif ?? false, fps: fps, maxSize: maxSize, appStore: appStore ?? false,
            appStoreDevice: appStoreDevice, tail: tail, timeout: timeout, padding: padding,
            threshold: threshold, loop: loop)
        let stop = try request.stop(hasActions: !pending.isEmpty)
        let kept = try request.crop()
        var files = try request.request(for: parsed)
        if files.family == nil, files.appStore, try Loupe.recordingSurface(of: parsed) == .mac {
            files.family = .mac
        }
        let limit = files.appStore ? AppStorePreview.maxDuration : RecordOptions.hardLimit
        let pin = files.appStore
        let surface = try options(viewport: nil, scale: nil, profile: nil)
        let product = try await RecordingPipeline.produce(files) { raw in
            try await Loupe.record(
                parsed, to: raw, options: surface, record: RecordOptions(maxDuration: limit), region: kept,
                actions: pending, stop: stop, pinStatusBar: pin)
        }
        return try Self.encode(
            RecordingReport(
                videoPath: product.video?.path, gifPath: product.gif?.path, duration: product.duration,
                bytes: product.bytes, notes: product.notes))
    }

    /// Run a whole UI flow written in the XCUITest API, and get back what it
    /// printed plus every expectation that failed, each naming the line it
    /// failed on.
    ///
    /// **Use this whenever you already know the steps.** It is the default for
    /// anything past a single action, not a fallback: a flow that would take a
    /// `loupe_session_open`, five `loupe_act` calls and a `loupe_describe` is one
    /// call here, and it returns the values you asked for instead of a screenshot
    /// you have to read. Reach for a session and separate `loupe_act` calls only
    /// when you truly cannot know the next step until you have seen the last one.
    ///
    /// A script can branch, loop, wait and print, and it runs against one session
    /// so state carries across steps.
    ///
    /// The script is ordinary Swift written against `XCUIApplication`, and it is
    /// the same source a UI test would contain, so a flow proved here pastes
    /// into a real test unchanged:
    ///
    ///     import XCUIAutomation
    ///
    ///     let app = XCUIApplication(target: "mac:MyApp")
    ///     app.buttons["add-task"].tap()
    ///     XCTAssertTrue(app.staticTexts["Saved"].waitForExistence(timeout: 10), "never saved")
    ///     print(app.staticTexts["total"].value)
    ///
    /// A failed expectation records and keeps going, so one run reports every
    /// problem rather than dying at the first. Failures come back rendered with
    /// the source line and a caret, so go to the line named in `issues` rather
    /// than re-deriving which step broke.
    ///
    /// This is an interpreter, not a compiler, and it has no Foundation: there is
    /// no `Thread`, no `usleep`, no `DispatchQueue`. To wait for the screen, use
    /// `waitForExistence(timeout:)` — which polls and returns as soon as the thing
    /// appears — rather than sleeping through a fixed delay. `sleep(seconds)`
    /// exists for the rare case that nothing observable marks the wait.
    /// - Parameter source: The script itself. Supply this or `path`.
    /// - Parameter path: A script file on disk to run instead of `source`.
    /// - Parameter target: What a bare `XCUIApplication()` refers to, e.g. `mac:MyApp`.
    /// - Parameter viewport: Web viewport as `WxH` CSS pixels, default `1280x900`.
    /// - Parameter profile: Named persistent web profile, so logins survive between runs.
    /// - Parameter display: Simulator only: a simctl display ID, as in `loupe_capture`, for
    ///   every app the script opens.
    /// - Parameter screenshots: Directory for screenshots the script attaches.
    /// - Parameter timeout: Seconds before the run is abandoned. Default 120.
    /// - Returns: JSON with `status` (passed/skipped/failed), `output`, `issues`,
    ///   `attachments`, `duration`, and a `nativeWork` lifecycle snapshot. JSON
    ///   does not carry the in-process completion subscription.
    @MCPTool
    public func loupe_script(
        source: String? = nil,
        path: String? = nil,
        target: String? = nil,
        viewport: String? = nil,
        profile: String? = nil,
        display: Int? = nil,
        screenshots: String? = nil,
        timeout: Double? = nil
    ) async throws -> String {
        let script = try Self.scriptSource(source: source, path: path)
        let report = await LoupeScript.run(
            ScriptRequest(
                source: script.text,
                fileName: script.name,
                defaultTarget: try target.map { try Target.parse($0) },
                options: try options(viewport: viewport, scale: nil, profile: profile, display: display),
                attachmentDirectory: Self.directory(screenshots)),
            // A flow that waits on a screen which never appears would otherwise
            // hang the caller indefinitely, and an agent has no console to
            // interrupt from.
            timeout: timeout ?? 120)
        return try Self.encode(report)
    }

    /// Evaluate JavaScript against a web target and return its result as text.
    /// Separate from `loupe_act` because here the returned value is the point.
    /// - Parameter target: A web target.
    /// - Parameter javascript: The expression to evaluate.
    @MCPTool
    public func loupe_eval(
        target: String, javascript: String, viewport: String? = nil, profile: String? = nil
    ) async throws -> String {
        let (results, _) = try await Loupe.act(
            try Target.parse(target),
            actions: [.evaluate(javascript)],
            options: try options(viewport: viewport, scale: nil, profile: profile))
        return Secrets.redact(results.first?.payload ?? results.first?.message ?? "")
    }

    /// Record the "before" state of a fix and return what was captured.
    ///
    /// Do this **before** changing any code — that is the entire point, and it
    /// cannot be reconstructed afterwards. The session is stored on disk, so
    /// `loupe_after` can run in a later turn, after a rebuild, or even in a
    /// different agent session.
    /// - Parameter session: A name for this comparison, e.g. the issue number.
    /// - Parameter target: What to capture.
    /// - Parameter open: Optionally navigate/deep-link here first.
    /// - Parameter press: Optionally activate this element first, to reach the affected screen.
    /// - Parameter display: Simulator only: a simctl display ID, as in `loupe_capture`. An
    ///   `loupe_after` that names no target reuses it.
    @MCPTool
    public func loupe_before(
        session: String,
        target: String,
        open: String? = nil,
        press: String? = nil,
        fullPage: Bool? = nil,
        region: String? = nil,
        viewport: String? = nil,
        profile: String? = nil,
        display: Int? = nil
    ) async throws -> MCPImage {
        let (shot, _) = try await Loupe.before(
            session: session,
            target: try Target.parse(target),
            options: try options(viewport: viewport, scale: nil, profile: profile, display: display),
            capture: captureOptions(fullPage: fullPage, settle: true, region: region),
            actions: try ActionRequest(press: press, open: open).actions())
        return try image(shot.png)
    }

    /// Record the "after" state and return the side-by-side proof image, with the
    /// regions that changed boxed in red.
    ///
    /// The image comes back inline so you can check the proof yourself. To post
    /// it, you need files: `loupe_diff_report` gives `beforePath` and `afterPath`,
    /// the two plain screenshots. Attach those two — a reader wants to see what it
    /// looked like and what it looks like now, and the side-by-side composite at
    /// `compositePath` is there if a boxed diff genuinely helps. Posting the proof
    /// is the point; a reviewer should not have to take "it looks right now" on
    /// trust.
    ///
    /// Throws if the two captures are identical: that almost always means the fix
    /// is not in the running build (stale process, forgotten rebuild) rather than
    /// a fix that happens to be invisible. Call `loupe_diff_report` for the
    /// numbers on their own.
    /// - Parameter session: The name used for `loupe_before`.
    /// - Parameter target: Omit to reuse the target recorded with `before`.
    /// - Parameter open: Optionally navigate/deep-link here first.
    /// - Parameter press: Optionally activate this element first.
    /// - Parameter display: Simulator only: a simctl display ID, as in `loupe_capture`. Omit
    ///   along with `target` to reuse the one recorded with `before`.
    @MCPTool
    public func loupe_after(
        session: String,
        target: String? = nil,
        open: String? = nil,
        press: String? = nil,
        fullPage: Bool? = nil,
        region: String? = nil,
        viewport: String? = nil,
        profile: String? = nil,
        display: Int? = nil
    ) async throws -> MCPImage {
        let outcome = try await Loupe.after(
            session: session,
            target: try target.map { try Target.parse($0) },
            options: try options(viewport: viewport, scale: nil, profile: profile, display: display),
            capture: captureOptions(fullPage: fullPage, settle: true, region: region),
            actions: try ActionRequest(press: press, open: open).actions())
        guard outcome.report.isDifferent else {
            throw LoupeError.failed(
                "the 'after' capture is pixel-identical to the 'before' one. The fix is almost "
                    + "certainly not in what you just captured — rebuild and relaunch the app, or check "
                    + "you reached the same screen. The image pair is at \(outcome.path.path) if you want to look.")
        }
        self.lastReports[session] = outcome.report
        return try image(outcome.composite)
    }

    /// The numbers behind a comparison, plus the files: `beforePath` and
    /// `afterPath` are the two plain screenshots to attach, and `compositePath` is
    /// the side-by-side with changed regions boxed. How much changed, the largest per-channel
    /// difference, and the bounding boxes of the changed regions in target points.
    /// - Parameter session: The comparison to report on.
    @MCPTool(readOnlyHint: true)
    public func loupe_diff_report(session: String) async throws -> String {
        guard let report = lastReports[session] else {
            throw LoupeError.failed(
                "no diff recorded for session '\(session)' in this process — run loupe_after first")
        }
        let store = ComparisonStore()
        return try Self.encode(
            ComparisonReport(
                report: report,
                beforePath: store.beforeURL(session).path,
                afterPath: store.afterURL(session).path,
                compositePath: store.compareURL(session).path))
    }

    /// Compare two PNG files that already exist and return the side-by-side image.
    /// - Parameter beforePath: Path to the earlier image.
    /// - Parameter afterPath: Path to the later image.
    @MCPTool(readOnlyHint: true)
    public func loupe_compare(beforePath: String, afterPath: String) async throws -> MCPImage {
        let beforeImage = try Data(contentsOf: LoupeCallContext.resolve(beforePath))
        let afterImage = try Data(contentsOf: LoupeCallContext.resolve(afterPath))
        let report = try ImageOps.diff(before: beforeImage, after: afterImage)
        let composite = try ImageOps.sideBySide(
            before: beforeImage, after: afterImage, report: report, caption: report.summary)
        return try image(composite)
    }

    /// Open a target and keep it alive across calls, addressable afterwards as
    /// `@name`.
    ///
    /// **Only web targets need this.** A Mac app or a simulator already outlives
    /// your calls — `loupe_act` on `mac:Safari` then `loupe_describe` on
    /// `mac:Safari` works with no session at all, because the app itself holds the
    /// state. A web page has no such owner: without a session every call reloads
    /// it, so a login, a scroll position or a half-filled form is gone by the next
    /// call. Open a session whenever you need to look, decide, act and look again
    /// on the web.
    ///
    /// **Only when you genuinely have to decide between the steps.** If you
    /// already know the sequence — press this five times, then read that —
    /// `loupe_script` runs the whole flow in one call against one session and
    /// hands back what it printed. A session plus a chain of `loupe_act` calls
    /// does the same work in as many round trips as there are steps, and returns
    /// a screenshot every time whether you needed one or not.
    ///
    /// The session exits on its own after 15 idle minutes. Close it when done.
    /// - Parameter target: What to hold open, e.g. a URL.
    /// - Parameter name: What to call it. Later calls use `@name` as their target.
    /// - Parameter viewport: Web viewport as `WxH`.
    /// - Parameter profile: Named persistent web profile, so cookies outlive even the session.
    /// - Parameter display: Simulator only: the simctl display ID later calls use unless they
    ///   name another. Such a session cannot be recorded.
    @MCPTool
    public func loupe_session_open(
        target: String, name: String, viewport: String? = nil, profile: String? = nil, display: Int? = nil
    ) async throws -> String {
        try await openSession(target: target, name: name, viewport: viewport, profile: profile, display: display)
    }

    /// List the live sessions you can address as `@name`.
    @MCPTool(readOnlyHint: true)
    public func loupe_session_list() async throws -> String {
        let sessions = LiveSession.list()
        guard !sessions.isEmpty else { return "No open sessions." }
        return try Self.encode(sessions)
    }

    /// Close a live session and free its process.
    /// - Parameter name: The session name, with or without the leading `@`.
    @MCPTool
    public func loupe_session_close(name: String) async throws -> String {
        let clean = name.hasPrefix("@") ? String(name.dropFirst()) : name
        let descriptor = try LiveSession.load(clean)
        kill(descriptor.pid, SIGTERM)
        LiveSession.remove(clean)
        return "Closed @\(clean)."
    }

    /// Freeze a simulator's status bar (clock, battery, signal) so it cannot
    /// cause a false difference between a before and after screenshot. Worth
    /// doing before any simulator comparison — a ticking clock changes pixels on
    /// its own.
    /// - Parameter device: Simulator target, default `booted`.
    /// - Parameter time: Time to display, default `9:41`.
    /// - Parameter clear: Remove the override instead of setting it.
    @MCPTool
    public func loupe_sim_status_bar(
        device: String? = nil, time: String? = nil, clear: Bool? = nil
    ) async throws -> String {
        let driver = SimDriver(deviceLocator: device ?? "booted")
        try await driver.prepare()
        if clear == true {
            return try await driver.clearStatusBar().message
        }
        return try await driver.setStatusBar(
            time: time ?? "9:41", batteryLevel: 100, wifiBars: 3, cellularBars: 4).message
    }

    /// Switch a simulator between light and dark appearance.
    /// - Parameter mode: `light` or `dark`.
    /// - Parameter device: Simulator target, default `booted`.
    @MCPTool
    public func loupe_sim_appearance(mode: String, device: String? = nil) async throws -> String {
        let driver = SimDriver(deviceLocator: device ?? "booted")
        try await driver.prepare()
        return try await driver.setAppearance(mode).message
    }

    /// Check which surfaces are usable and what permission is missing if one is
    /// not. Call this when a capture fails in a way that looks like a
    /// permissions problem — an empty tree or a black image usually is one.
    ///
    /// Each check carries `ok`, a `remedy`, and — where a permission is what is
    /// missing — a `grant`. Act on `grant` and hand it to
    /// `loupe_request_access`; the remedy prose is written for someone sitting
    /// at a terminal, and following it is not something you can do.
    ///
    /// `attributedTo` names the app macOS charges the Mac grants to — the
    /// terminal or agent app this server runs under, not Loupe — which is the
    /// row the user has to enable. A granted Screen Recording check can still
    /// be followed by ScreenCaptureKit's own monthly reminder alert for that
    /// app; it does not block a capture, and its `note` says so.
    /// - Returns: JSON with `surfaces`, `allGood`, `attributedTo`, and
    ///   human-readable `lines`.
    @MCPTool(readOnlyHint: true)
    public func loupe_doctor() async throws -> String {
        try Self.encode(await Diagnostics.run())
    }

    /// Ask macOS for a permission Loupe is missing, instead of telling the user
    /// to go and get it.
    ///
    /// Reach for this when `loupe_doctor` reports a missing grant. What comes
    /// back is what the ask achieved, which is not always a grant:
    ///
    /// - The system shows each prompt **once per binary**. If it has already
    ///   recorded an answer — including one a rebuild invalidated — no dialog
    ///   appears at all, and the only way through is the user visiting
    ///   `settingsURL`. No public API detects that case: the system APIs report
    ///   authorization, not whether they drew a dialog. So a result that is not
    ///   granted means either "a dialog is waiting" or "there will never be
    ///   one" — do not retry in a loop; surface `settingsURL` to the user.
    /// - `grantedNow` is read straight after asking, so it is usually still
    ///   false: there is a dialog for the user to answer first. It reports
    ///   state, not success.
    /// - Screen Recording is read once when a process starts, so even after the
    ///   user agrees this server stays blind until it is restarted. A capture
    ///   failing right after a grant is expected, not a second fault.
    /// - Over an SSH login the grant follows that login. `note` then says a
    ///   LaunchAgent in the GUI session, or a host app that already holds the
    ///   grant, is what works. Granting this binary or restarting it does not
    ///   clear the check.
    /// - Parameter grant: `accessibility` or `screenRecording`. Omit for both.
    /// - Returns: JSON per grant: `grantedBefore`, `grantedNow`, `settingsURL`,
    ///   and a `note` saying what to do next.
    @MCPTool
    public func loupe_request_access(grant: String? = nil) async throws -> String {
        let wanted: [Diagnostics.Grant]
        if let grant {
            guard let parsed = Diagnostics.Grant(rawValue: grant) else {
                throw LoupeError.failed(
                    "unknown grant '\(grant)' — use "
                        + Diagnostics.Grant.allCases.map(\.rawValue).joined(separator: " or "))
            }
            wanted = [parsed]
        } else {
            wanted = Diagnostics.Grant.allCases
        }
        return try Self.encode(await Diagnostics.requestAccess(wanted))
    }
}
