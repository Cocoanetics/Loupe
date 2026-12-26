# Native iPad window audits

This is a finite, compiled XCTest workflow. It owns window setup, app inputs,
full-display captures and restoration in one session on a dedicated simulator.
Loupe's SwiftScript XCUI facade currently implements neither `XCUIDevice` nor
`XCUICoordinate` window setup. There is no generic exact width/height setter.

Apple documents [Windowed Apps user operations](https://support.apple.com/en-ie/125309)
for iPadOS 26 and later, including dragging a lower corner to resize. The native
example uses public XCUI queries, taps and
[coordinate drag gestures](https://developer.apple.com/documentation/xcuiautomation/xcuicoordinate/press(forduration:thendragto:)).
`UIWindowScene.GeometryPreferences.iOS` expresses orientation preferences;
app-owned `sizeRestrictions` expresses limits, not a cross-process exact-size
request. A dispatched gesture establishes no support until real window bounds
and responsive UI assertions pass.

## Preconditions and execution

Use a disposable, dedicated iPad simulator with the target and Settings initially
full screen and a known portrait or landscape device orientation. The recipe
accepts Full Screen Apps or Windowed Apps as the original multitasking mode. It
rejects Stage Manager, unknown orientation and pre-existing partial layouts;
arbitrary prior arrangements cannot be reconstructed. No private preferences,
private APIs, host mouse/keyboard, Simulator menu commands or AppleScript are used.
Legacy Split View and Stage Manager are outside this support claim.

Do not run any Loupe command against the device during this session: that can
start `BridgeServer/testServe` and compete for XCTest ownership. Use an explicit
UDID throughout, not `booted`, particularly on a shared host. Other devices can
keep their own bridges. Native tests finish before Loupe commands resume; neither
`activate()` nor XCTest teardown guarantees a window-state handoff.

Build/install the fixture using the existing example project (generate it with
`xcodegen generate` in `Examples/TaskDemo` only if absent). All build output stays
outside the checkout. Substitute a dedicated simulator UDID and a fresh result
bundle name on every invocation:

```sh
AUDIT_UDID='<dedicated-iPad-UDID>'
AUDIT_BUILD='/absolute/path/to/audit-output'
if test -f Scripts/ci-prechecks.sh; then ./Scripts/ci-prechecks.sh; fi
xcodebuild build -project Examples/TaskDemo/TaskDemo.xcodeproj -scheme TaskDemo \
  -destination "platform=iOS Simulator,id=$AUDIT_UDID" \
  -derivedDataPath "$AUDIT_BUILD/DerivedData"
xcrun simctl install "$AUDIT_UDID" \
  "$AUDIT_BUILD/DerivedData/Build/Products/Debug-iphonesimulator/TaskDemo.app"
# Fresh boots can report an unknown device orientation. Explicit fixture preparation
# establishes portrait only in that case, and leaves an already-known orientation alone.
xcodebuild test -project Bridge/LoupeBridge.xcodeproj -scheme LoupeBridge \
  -destination "platform=iOS Simulator,id=$AUDIT_UDID" \
  -derivedDataPath "$AUDIT_BUILD/DerivedData" \
  -only-testing:LoupeBridgeUITests/HeadlessIPadAuditTests/testEstablishPortraitBaseline \
  -resultBundlePath "$AUDIT_BUILD/orientation-baseline.xcresult"
xcodebuild test -project Bridge/LoupeBridge.xcodeproj -scheme LoupeBridge \
  -destination "platform=iOS Simulator,id=$AUDIT_UDID" \
  -derivedDataPath "$AUDIT_BUILD/DerivedData" \
  -only-testing:LoupeBridgeUITests/HeadlessIPadAuditTests/testResponsiveAudit \
  -resultBundlePath "$AUDIT_BUILD/responsive-audit.xcresult"
```

Run this command in the foreground. Never select the whole scheme: `testServe`
is intentionally long-lived. Separately select
`HeadlessIPadAuditTests/testRefusedNarrowSizing` for the fixture's app-owned
700-point minimum-width case, and `testNarrowCriterion`, `testRefusalRequiresObservedMinimum` and
`testScreenshotExtentIncludesImageOrientation` for deterministic guards. A
missing runtime, inaccessible control, full-screen-only app or refused narrow
width is an explicit unsupported/unverified error, never a passing narrow audit.
The refusal case passes only after the window demonstrably shrinks to within
one point above the app-reported minimum. An unchanged window or a partial
resize is unverified; no refusal outcome is emitted until this guard passes.
An observed refusal does not count as a successful narrow audit.
The preparation case is not an audit: it deliberately establishes a known
orientation on the dedicated fixture rather than claiming to reconstruct an
unknown one. The responsive audit independently checks that orientation and the
full-screen initial arrangement. No narrow-window state crosses sessions.

Select `HeadlessIPadAuditTests/testResponsiveAuditFromWindowedMode` separately to
exercise restoration from Windowed Apps. In the same finite session it saves the
dedicated simulator's original full-screen baseline, enables Windowed Apps and
explicitly zooms both apps full screen, then runs the responsive audit. XCTest's
last-in-first-out teardown first verifies the audit restored Windowed Apps
(`restored` capture), then restores the outer saved baseline (`baseline-restored`
capture). Both cleanup stages run after audit failure; a failing stage fails the
test independently. This establishes a known baseline, not an arbitrary layout.

```sh
xcodebuild test -project Bridge/LoupeBridge.xcodeproj -scheme LoupeBridge \
  -destination "platform=iOS Simulator,id=$AUDIT_UDID" \
  -derivedDataPath "$AUDIT_BUILD/DerivedData" \
  -only-testing:LoupeBridgeUITests/HeadlessIPadAuditTests/testResponsiveAuditFromWindowedMode \
  -resultBundlePath "$AUDIT_BUILD/windowed-restoration.xcresult"
```

## What the session checks

The positive case captures portrait and both physical landscape directions,
then attempts the measured lower-right-corner gesture in landscape-left. It
reads the actual XCUI window repeatedly until stable, requires width <=600 points
and a nonzero origin, and checks TaskDemo's compact size class and collapsed
detail. It establishes Settings beside TaskDemo, moves the target to each side,
changes and restores the target filter, and checks visible neighbor switches and
bounds before/after those inputs. In the repository the input closure routes
through the production geometry-token/screen-point action handler. The standalone
example below uses native coordinates with the live anchor subtracted once.
The zero anchor's origin comes from its element's oriented `frame`; on this
runtime `XCUICoordinate.screenPoint` can instead use fixed portrait coordinates
in landscape. Mixing those spaces can open the app switcher, whose thumbnail
frame must never count as a resized app scene. The audit also compares target
scene dimensions with the XCUI window before accepting narrow captures.

TaskDemo's `-loupe-audit` argument exposes a transparent accessibility diagnostic
element; normal launches have no probe or sizing changes. It supplies the target
scene's actual interface orientation, scene bounds, size class and build fields.
`-loupe-audit-minimum` additionally requests an app-owned minimum width. An audited
app can provide an equivalent accessibility diagnostic. Do not infer interface
orientation from device orientation, aspect ratio or the runner's scene.
Physical and interface landscape direction names are opposite.

Each capture retains a full `XCUIScreen` screenshot and JSON metadata with the
device model, runtime build, test SDK/Xcode build, locale, requested/actual device
orientation, app/window screen-point frames, target-supplied scene diagnostics,
oriented screenshot pixel size and backing scale. Window/app bounds are compared
before and after capture to catch transitions. XCUI can return portrait CGImage
storage with a landscape UIImage orientation: use `image.size * image.scale` for
the displayed pixel extent, not raw `cgImage.width/height` alone. No screenshot is
cropped to manufacture a narrow result.

Teardown explicitly expands both audit windows using the public Window Controls
and Zoom accessibility controls, restores the saved device orientation and
multitasking mode, and verifies full-screen bounds. Changing modes alone can
preserve remembered narrow sizes. Cleanup errors have their own attachment and
failure, even if the audit already failed. This is a best-effort verified cleanup
for the supported initial state; an interrupted runner or unavailable system
control must be reported as a cleanup failure, not hidden as a pass.

Export evidence after the native session ends:

```sh
xcrun xcresulttool get test-results summary --path "$AUDIT_BUILD/responsive-audit.xcresult"
xcrun xcresulttool export attachments --path "$AUDIT_BUILD/responsive-audit.xcresult" \
  --output-path "$AUDIT_BUILD/responsive-audit-attachments"
xcodebuild -version
xcrun simctl list runtimes
shasum -a 256 "$AUDIT_BUILD/DerivedData/Build/Products/Debug-iphonesimulator/TaskDemo.app/TaskDemo"
```

Keep the result bundle, attachment manifest, app executable digest and host
observer log together. TaskDemo's generated project does not set marketing/build
versions, so those diagnostic fields may be `unset`; the executable digest and
source revision identify that fixture build without changing project settings.

## Host headlessness

Use the observer below around the same foreground `xcodebuild test` command. It
subscribes to public `NSWorkspace` launch, activation and termination events and
samples the frontmost application every 100 ms from before startup until process
exit. Any foreground change, Simulator activation, or Simulator launch in closed
mode fails the observation. Preserve the full JSONL log, not just its final row.
The observer never activates another application or sends host input.
Closed/background modes refuse to run when Simulator.app is missing (exit 66)
or the initial state is wrong (exit 65). `observe` mode can retain ambient host
evidence on a DeviceHub host, but is explicitly not either headlessness case.

Run four independent finite audits: freshly booted/cold and repeat/warm with
Simulator.app initially closed, then cold and warm with Simulator.app already
running in the background. Each audit must pass its own setup and restoration.
To prepare the background case on a host with Simulator.app installed, launch it
without activation (`open -g -a Simulator`) before starting the observer. Do not
change the user's foreground application to satisfy the precondition. If the
application is missing or already foreground, report that case as unverified.
An observer failure or skipped setup cannot be counted as headlessness proof.

Save the observer source below outside the checkout as `ObserveAudit.swift`,
compile it with `swiftc ObserveAudit.swift -o ObserveAudit`, then run
`./ObserveAudit --self-test` to check delayed-event classification before the
audit commands below. These synthetic regressions do not prove host headlessness.
Notification identities are checked independently of sampled state: a transient
activation or closed-mode launch remains a violation after focus returns or the
app terminates.

```sh
./ObserveAudit closed "$AUDIT_BUILD/host-closed-cold.jsonl" /usr/bin/xcodebuild test \
  -project Bridge/LoupeBridge.xcodeproj -scheme LoupeBridge \
  -destination "platform=iOS Simulator,id=$AUDIT_UDID" \
  -derivedDataPath "$AUDIT_BUILD/DerivedData" \
  -only-testing:LoupeBridgeUITests/HeadlessIPadAuditTests/testResponsiveAudit \
  -resultBundlePath "$AUDIT_BUILD/closed-cold.xcresult"
# Repeat with fresh log/result names, then background instead of closed.
```

```swift
import AppKit
import Foundation

let simulatorID = "com.apple.iphonesimulator"
func violated(mode: String, kind: String, appID: String?, initialFront: String?, frontID: String?,
              simulatorRunning: Bool, simulatorActive: Bool) -> Bool {
    let forbiddenActivation = kind == NSWorkspace.didActivateApplicationNotification.rawValue
        && (appID == simulatorID || appID != initialFront)
    let forbiddenLaunch = mode == "closed" && kind == NSWorkspace.didLaunchApplicationNotification.rawValue
        && appID == simulatorID
    return forbiddenActivation || forbiddenLaunch || frontID != initialFront || simulatorActive
        || (mode == "closed" && simulatorRunning)
}

// Usage: ObserveAudit closed|background|observe log.jsonl /usr/bin/xcodebuild test ...
let args = CommandLine.arguments
if args.count == 2 && args[1] == "--self-test" {
    let baseline = "audit.original-frontmost"
    // Event identity survives delayed callbacks; all snapshots below have
    // already returned to the original foreground app with Simulator inactive.
    let cases: [(String, String, String?, Bool, Bool)] = [
        ("background", NSWorkspace.didActivateApplicationNotification.rawValue, simulatorID, true, true),
        ("closed", NSWorkspace.didActivateApplicationNotification.rawValue, simulatorID, false, true),
        ("closed", NSWorkspace.didLaunchApplicationNotification.rawValue, simulatorID, false, true),
        ("background", NSWorkspace.didActivateApplicationNotification.rawValue, "audit.other-app", true, true),
        ("background", NSWorkspace.didLaunchApplicationNotification.rawValue, simulatorID, true, false),
        ("background", NSWorkspace.didActivateApplicationNotification.rawValue, baseline, true, false),
        ("closed", NSWorkspace.didTerminateApplicationNotification.rawValue, simulatorID, false, false),
        ("closed", "sample", nil, true, true),
        ("closed", "sample", nil, false, false)
    ]
    for (mode, kind, appID, running, expected) in cases {
        guard violated(mode: mode, kind: kind, appID: appID, initialFront: baseline, frontID: baseline,
                       simulatorRunning: running, simulatorActive: false) == expected else {
            print("FAIL: \(mode) \(kind) \(appID ?? "none")")
            exit(1)
        }
    }
    guard violated(mode: "background", kind: "sample", appID: nil, initialFront: baseline, frontID: baseline,
                   simulatorRunning: true, simulatorActive: true),
          violated(mode: "background", kind: "sample", appID: nil, initialFront: baseline, frontID: "audit.other-app",
                   simulatorRunning: true, simulatorActive: false) else { exit(1) }
    print("PASS: \(cases.count + 2) host observer classification regressions")
    exit(0)
}
guard args.count >= 4, ["closed", "background", "observe"].contains(args[1]) else { exit(64) }
let mode = args[1]
FileManager.default.createFile(atPath: args[2], contents: nil)
let log = try FileHandle(forWritingTo: URL(fileURLWithPath: args[2]))
let workspace = NSWorkspace.shared
let initialFront = workspace.frontmostApplication?.bundleIdentifier
var violations = 0
func record(_ kind: String, _ app: NSRunningApplication? = nil) {
    let front = workspace.frontmostApplication
    let simulators = workspace.runningApplications.filter { $0.bundleIdentifier == simulatorID }
    if violated(mode: mode, kind: kind, appID: app?.bundleIdentifier, initialFront: initialFront,
                frontID: front?.bundleIdentifier, simulatorRunning: !simulators.isEmpty,
                simulatorActive: simulators.contains(where: \.isActive)) { violations += 1 }
    let row: [String: Any] = ["time": Date().timeIntervalSince1970, "event": kind, "mode": mode,
        "app": app?.bundleIdentifier ?? "unknown", "pid": app?.processIdentifier ?? 0,
        "frontmost": front?.bundleIdentifier ?? "unknown", "frontPID": front?.processIdentifier ?? 0,
        "simulatorPIDs": simulators.map(\.processIdentifier), "violations": violations,
        "simulatorInstalled": workspace.urlForApplication(withBundleIdentifier: simulatorID) != nil,
        "deviceHubPIDs": workspace.runningApplications.filter { $0.bundleIdentifier == "com.apple.dt.Devices" }.map(\.processIdentifier)]
    let data = try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
    log.write(data)
    log.write(Data([10]))
}
let simulators = workspace.runningApplications.filter { $0.bundleIdentifier == simulatorID }
guard mode == "observe" || workspace.urlForApplication(withBundleIdentifier: simulatorID) != nil else {
    record("unverified-no-simulator-application")
    exit(66)
}
guard mode == "observe" || (mode == "closed" ? simulators.isEmpty :
    (!simulators.isEmpty && simulators.allSatisfy { !$0.isActive })) else {
    record("invalid-initial-state")
    exit(65)
}
let center = workspace.notificationCenter
let tokens = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didActivateApplicationNotification,
              NSWorkspace.didTerminateApplicationNotification].map { name in
    center.addObserver(forName: name, object: nil, queue: .main) { notification in
        record(name.rawValue, notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
    }
}
record("before-startup")
let process = Process()
process.executableURL = URL(fileURLWithPath: args[3])
process.arguments = Array(args.dropFirst(4))
try process.run()
while process.isRunning {
    RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    record("sample")
}
process.waitUntilExit()
record("after-exit")
tokens.forEach(center.removeObserver)
try log.close()
exit(process.terminationStatus == 0 && violations == 0 ? 0 : 1)
```

## Reusable native XCTest source

The complete helper below can be copied into an app's existing UI-test target
with this test wrapper; no new project or runner settings are required. Replace
the target identifier and responsive assertions for a different fixture, and
provide its scene diagnostics. Control identifiers and gesture coordinates are
an empirical recipe for the combinations in the evidence table, not a promise
for every runtime or locale.

```swift
import XCTest
import UIKit

final class HeadlessIPadAuditTests: XCTestCase {
    @MainActor
    func testEstablishPortraitBaseline() throws {
        let prior = XCUIDevice.shared.orientation
        if prior == .unknown { XCUIDevice.shared.orientation = .portrait }
        XCTAssertTrue([UIDeviceOrientation.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight]
            .contains(XCUIDevice.shared.orientation), "baseline must be a known settable orientation")
        let metadata = XCTAttachment(string: "prior=\(prior.rawValue); baseline=\(XCUIDevice.shared.orientation.rawValue); "
                                     + "fixture preparation only; no narrow audit or restoration claim")
        metadata.name = "dedicated-orientation-baseline"
        metadata.lifetime = .keepAlways
        add(metadata)
    }

    @MainActor
    func testResponsiveAudit() throws {
        executionTimeAllowance = 600
        try responsiveAudit()
    }

    @MainActor
    func testResponsiveAuditFromWindowedMode() throws {
        executionTimeAllowance = 900
        let baseline = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try baseline.restore("baseline-restored") }
        try baseline.prepareWindowedBaseline()
        try responsiveAudit()
    }

    @MainActor
    private func responsiveAudit() throws {
        let audit = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try audit.restore() }
        try audit.run()
    }

    @MainActor
    func testRefusedNarrowSizing() throws {
        executionTimeAllowance = 300
        let audit = NativeIPadAudit(test: self)
        addTeardownBlock { @MainActor in try audit.restore() }
        try audit.runRefusal()
    }
}

/// Complete native recipe, also reproduced in Docs/simulator-audits.md.
/// Only the optional input closure above depends on Loupe's compiled bridge.
@MainActor
private final class NativeIPadAudit {
    let targetID = "com.cocoanetics.loupe.examples.taskdemo"
    private let test: XCTestCase
    private let app = XCUIApplication(bundleIdentifier: "com.cocoanetics.loupe.examples.taskdemo")
    private let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private let modePrefix = "com.apple.settings.multitaskingAndGestures."
    private var originalOrientation: UIDeviceOrientation?
    private var originalMode: String?
    private var originalFrame: CGRect?
    private var originalInterfaceOrientation: String?
    private var changedMode = false
    private var requested = "unchanged"

    init(test: XCTestCase) { self.test = test }

    struct Unverified: Error, CustomStringConvertible {
        let description: String
    }

    func require(_ condition: Bool, _ message: String) throws {
        if !condition {
            attach("unsupported", string: "requested=\(requested); actual=\(name(XCUIDevice.shared.orientation)); \(message)")
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "unsupported-full-display"
            screenshot.lifetime = .keepAlways
            test.add(screenshot)
            throw Unverified(description: "UNVERIFIED/UNSUPPORTED: " + message)
        }
    }

    nonisolated static func isNarrow(_ frame: CGRect, comparedTo full: CGRect) -> Bool {
        !frame.isEmpty && !frame.isInfinite && !frame.isNull
            && [frame.minX, frame.minY, frame.width, frame.height].allSatisfy(\.isFinite) && frame.width <= 600
            && frame.width < full.width - 1 && (frame.minX > 0 || frame.minY > 0)
    }

    func run(input: ((XCUIElement) throws -> Void)? = nil) throws {
        try prepare()
        for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft, .landscapeRight] {
            try rotate(orientation)
            let info = try scene()
            // Device and interface landscape names are opposite (physical vs content rotation).
            let expected = orientation == .landscapeLeft ? "landscape-right" :
                orientation == .landscapeRight ? "landscape-left" : "portrait"
            try require(info["interfaceOrientation"] as? String == expected, "target refused \(expected) rotation")
            try capture("full-\(requested)")
        }
        // The verified corner recipe uses physical landscape-left. Both landscape
        // directions above are independently captured; they are not inferred.
        try rotate(.landscapeLeft)
        let full = try stable(app)
        try require(app.staticTexts.matching(identifier: "empty-detail").firstMatch.isHittable,
                    "fixture must start with two-column detail")
        try resize(app)
        try require(Self.isNarrow(try stable(app), comparedTo: full), "target refused actual width <=600pt")
        try require((try scene()["sceneWidth"] as? Double ?? .infinity) <= 600,
                    "narrow XCUI bounds must represent the real target scene, not an app-switcher thumbnail")

        // Settings stays visible as a neighbor; no second runner or window handoff.
        settings.activate()
        try resize(settings)
        try require(try stable(settings).width <= 600, "Settings refused narrow neighbor sizing")
        for side in ["left", "right"] {
            let display = displayFrame()
            let settingsFrame = try stable(settings)
            try move(settings, x: side == "left" ? display.width - settingsFrame.width - 70 : 70, y: 100)
            app.activate()
            let targetFrame = try stable(app)
            try require(targetFrame.width <= 600, "target activation lost narrow size")
            try move(app, x: side == "left" ? 70 : display.width - targetFrame.width - 70, y: 100)
            let frame = try stable(app)
            let neighbor = try stable(settings)
            try require(Self.isNarrow(frame, comparedTo: full), "narrow arrangement lost: \(frame)")
            try require(frame.minX > 0 && frame.minY > 0, "requires nonzero x and y origins")
            try require(side == "left" ? frame.midX < display.midX : frame.midX > display.midX,
                        "window did not move to requested side")
            try require(!frame.intersects(neighbor), "neighbor must be visible without overlap")
            let sentinels = settings.switches.allElementsBoundByIndex.filter { $0.isHittable }
            try require(!sentinels.isEmpty, "no visible neighboring Settings switches")
            let prior = sentinels.map { $0.value as? String ?? "unknown" }
            try require(prior.allSatisfy { ["0", "1"].contains($0) }, "neighbor switch values unavailable")
            try require(try scene()["horizontalSizeClass"] as? String == "compact", "fixture did not adapt")
            try require(!app.staticTexts.matching(identifier: "empty-detail").firstMatch.isHittable, "detail did not collapse")
            try capture("narrow-\(side)-before")
            let tap = input ?? { element in
                let rect = element.frame
                self.coordinate(self.app, CGPoint(x: rect.midX, y: rect.midY)).tap()
            }
            try require(app.buttons["Done"].isHittable, "responsive filter must be actionable")
            try tap(app.buttons["Done"])
            try require(!app.buttons["task-1"].exists && app.buttons["task-4"].exists,
                        "target filter did not change")
            try tap(app.buttons["All"])
            try require(app.buttons["task-1"].waitForExistence(timeout: 5), "target filter did not restore")
            try require(sentinels.map { $0.value as? String ?? "unknown" } == prior, "neighbor switches changed")
            try require(sentinels.allSatisfy(\.isHittable), "neighbor switches lost visibility")
            try require(try stable(settings) == neighbor, "neighbor bounds changed during target inputs")
            try capture("narrow-\(side)-after", extra: ["neighborFrame": rect(neighbor),
                                                       "neighborSwitchesBefore": prior,
                                                       "neighborSwitchesAfter": sentinels.map { $0.value as? String ?? "unknown" }])
        }
    }

    // A no-op or a merely partial resize is unverified, not proof that the app
    // enforced its restriction. Require a reduction to the reported minimum.
    nonisolated static func isMinimumWidthRefusal(_ frame: CGRect, comparedTo full: CGRect,
                                                 minimumWidth: CGFloat) -> Bool {
        [frame, full].allSatisfy { rect in
            !rect.isEmpty && !rect.isInfinite && !rect.isNull
                && [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite)
        } && minimumWidth.isFinite && minimumWidth >= 700
            && frame.width < full.width - 1
            && frame.width >= minimumWidth && frame.width <= minimumWidth + 1
    }

    func runRefusal() throws {
        try prepare()
        try rotate(.landscapeLeft)
        app.terminate()
        app.launchArguments = ["-loupe-audit", "-loupe-audit-minimum"]
        app.launch()
        let full = try stable(app)
        let info = try scene()
        let minimum = CGFloat(info["minimumWidth"] as? Double ?? 0)
        try require(info["resizingSupported"] as? Bool == true && minimum.isFinite && minimum >= 700,
                    "runtime does not expose app-owned minimum sizing")
        try resize(app)
        let actual = try stable(app)
        try require(Self.isMinimumWidthRefusal(actual, comparedTo: full, minimumWidth: minimum),
                    "resize did not reach reported minimum \(minimum)pt from \(full) to \(actual); refusal is unverified")
        try capture("refused-narrow", extra: ["outcome": "unsupported-narrow-sizing", "before": rect(full),
                                             "observedMinimumWidth": minimum])
    }

    private func prepare() throws {
        try require(UIDevice.current.userInterfaceIdiom == .pad, "requires dedicated iPad simulator")
        let orientation = XCUIDevice.shared.orientation
        try require([.portrait, .portraitUpsideDown, .landscapeLeft, .landscapeRight].contains(orientation),
                    "initial device orientation must be known")
        originalOrientation = orientation
        app.launchArguments = ["-loupe-audit"]
        app.launch()
        let initial = try stable(app)
        try require(initial == displayFrame(), "requires full-screen initial target; actual \(initial), display \(displayFrame())")
        originalFrame = initial
        originalInterfaceOrientation = try scene()["interfaceOrientation"] as? String
        try openModes()
        let modes = ["fullScreenApps", "windowedApps", "stageManager"].filter { settings.buttons[modePrefix + $0].isSelected }
        try require(modes.count == 1 && modes[0] != "stageManager", "unknown mode or Stage Manager is outside this recipe")
        originalMode = modes[0]
        try require(try stable(settings) == displayFrame(), "Settings must also start full screen")
        // Mark before the tap so cleanup also runs if verification fails after a mutation.
        changedMode = true
        try setMode("windowedApps")
        app.activate()
        try capture("initial", extra: ["originalMode": modes[0]])
    }

    func prepareWindowedBaseline() throws {
        try prepare()
        try fullScreen(app, id: targetID)
        try fullScreen(settings, id: "com.apple.Preferences")
        app.activate()
        try capture("windowed-baseline", extra: ["baselineMode": "windowedApps"])
    }

    func restore(_ label: String = "restored") throws {
        guard changedMode, let originalMode, let originalOrientation else { return }
        do {
            // Mode changes preserve remembered sizes. Explicitly zoom both known
            // audit windows before restoring the saved mode, then verify again.
            try fullScreen(app, id: targetID)
            try fullScreen(settings, id: "com.apple.Preferences")
            try openModes()
            try setMode("fullScreenApps")
            XCUIDevice.shared.orientation = originalOrientation
            requested = name(originalOrientation)
            _ = try stable(settings)
            try setMode(originalMode)
            try require(try stable(settings) == displayFrame(), "Settings full-screen restoration failed")
            app.terminate()
            app.launchArguments = ["-loupe-audit"]
            app.launch()
            try require(XCUIDevice.shared.orientation == originalOrientation, "device orientation restoration failed")
            try require(try stable(app) == originalFrame, "target full-screen restoration failed")
            try require(try scene()["interfaceOrientation"] as? String == originalInterfaceOrientation,
                        "target interface orientation restoration failed")
            try capture(label, extra: ["restoredMode": originalMode, "cleanup": "passed"])
        } catch {
            attach("cleanup-failure", string: "\(error)\n\(settings.debugDescription)\n\(app.debugDescription)")
            XCTFail("CLEANUP FAILURE (separate from audit outcome): \(error)")
            throw error
        }
    }

    private func openModes() throws {
        settings.activate()
        let choice = settings.buttons[modePrefix + "windowedApps"]
        if !choice.exists {
            let row = settings.buttons["com.apple.settings.multitaskingAndGestures"]
            try require(row.waitForExistence(timeout: 10) && row.isHittable, "Multitasking & Gestures is inaccessible")
            row.tap()
        }
        try require(choice.waitForExistence(timeout: 5), "Windowed Apps control unavailable")
    }

    private func fullScreen(_ target: XCUIApplication, id: String) throws {
        target.activate()
        if try stable(target) == displayFrame() { return }
        let zoom = springboard.otherElements["window-controls:" + id].buttons["Zoom-button"]
        if !zoom.exists {
            let controls = springboard.buttons["window-controls:" + id]
            try require(controls.waitForExistence(timeout: 5) && controls.isHittable, "window controls unavailable for \(id)")
            controls.tap()
        }
        try require(zoom.waitForExistence(timeout: 5) && zoom.isHittable, "public Zoom control unavailable for \(id)")
        zoom.tap()
        try require(try stable(target) == displayFrame(), "public Zoom did not restore full screen for \(id)")
    }

    private func setMode(_ mode: String) throws {
        let control = settings.buttons[modePrefix + mode]
        try require(control.exists && control.isHittable, "multitasking control inaccessible: \(mode)")
        if !control.isSelected { control.tap() }
        let selected = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isSelected == true"), object: control)
        try require(XCTWaiter.wait(for: [selected], timeout: 8) == .completed,
                    "multitasking mode did not change to \(mode)")
        _ = try stable(settings)
    }

    private func rotate(_ orientation: UIDeviceOrientation) throws {
        requested = name(orientation)
        XCUIDevice.shared.orientation = orientation
        try require(XCUIDevice.shared.orientation == orientation, "device orientation request refused")
        _ = try stable(app)
    }

    private func resize(_ target: XCUIApplication) throws {
        let before = try stable(target)
        // Public lower-right corner gesture measured in screen points. This is an
        // attempted user operation; only subsequent live bounds can establish success.
        coordinate(target, CGPoint(x: before.maxX - 4, y: before.maxY - 4))
            .press(forDuration: 0.1, thenDragTo: coordinate(target, CGPoint(x: before.minX + 480, y: before.minY + 650)))
        let after = try stable(target)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "corner-resize"
        screenshot.lifetime = .keepAlways
        test.add(screenshot)
        attach("corner-resize-bounds", string: "before=\(before); after=\(after)")
        attach("window-controls", string: springboard.debugDescription)
    }

    private func move(_ target: XCUIApplication, x: CGFloat, y: CGFloat) throws {
        let frame = try stable(target)
        let start = CGPoint(x: frame.midX, y: frame.minY + 32)
        coordinate(target, start).press(forDuration: 0.1,
            thenDragTo: coordinate(target, CGPoint(x: x + frame.width / 2, y: y + 32)))
        let after = try stable(target)
        attach("move-bounds", string: "before=\(frame); after=\(after)")
    }

    private func coordinate(_ target: XCUIApplication, _ point: CGPoint) -> XCUICoordinate {
        let anchor = target.coordinate(withNormalizedOffset: .zero)
        // Element.frame and offset vectors use oriented screen points. In landscape
        // anchor.screenPoint can instead be in fixed portrait display coordinates.
        let origin = target.frame.origin
        return anchor.withOffset(CGVector(dx: point.x - origin.x, dy: point.y - origin.y))
    }

    private func stable(_ target: XCUIApplication) throws -> CGRect {
        let deadline = Date().addingTimeInterval(10)
        var prior = CGRect.null
        var count = 0
        while Date() < deadline {
            let frame = target.windows.firstMatch.frame
            if !frame.isEmpty && !frame.isInfinite && !frame.isNull && frame == prior { count += 1 } else { count = 0 }
            if count >= 3 { return frame }
            prior = frame
            Thread.sleep(forTimeInterval: 0.25)
        }
        throw Unverified(description: "app window did not stabilize: \(target.debugDescription)")
    }

    private func scene() throws -> [String: Any] {
        let probe = app.otherElements["audit-scene"]
        try require(probe.waitForExistence(timeout: 5), "target scene diagnostics unavailable")
        let value = try XCTUnwrap(probe.value as? String)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any])
    }

    private func displayFrame() -> CGRect {
        let image = XCUIScreen.main.screenshot().image
        return CGRect(x: 0, y: 0, width: image.size.width * image.scale / UIScreen.main.scale,
                      height: image.size.height * image.scale / UIScreen.main.scale)
    }

    private func capture(_ label: String, extra: [String: Any] = [:]) throws {
        let before = try stable(app)
        let beforeApp = app.frame
        let info = try scene()
        try require(abs((info["sceneWidth"] as? Double ?? 0) - before.width) < 0.5
                    && abs((info["sceneHeight"] as? Double ?? 0) - before.height) < 0.5,
                    "target scene and XCUI window bounds disagree")
        let screenshot = XCUIScreen.main.screenshot()
        let pixels = try XCTUnwrap(screenshot.image.cgImage)
        try require(try stable(app) == before && app.frame == beforeApp, "bounds changed during \(label) capture")
        try require(try scene()["interfaceOrientation"] as? String == info["interfaceOrientation"] as? String,
                    "target rotated during capture")
        let shot = XCTAttachment(screenshot: screenshot)
        shot.name = label
        shot.lifetime = .keepAlways
        test.add(shot)
        var metadata: [String: Any] = [
            "device": ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? UIDevice.current.model,
            "runtime": ProcessInfo.processInfo.operatingSystemVersionString,
            "testBuild": Bundle(for: HeadlessIPadAuditTests.self).infoDictionary ?? [:],
            "locale": Locale.current.identifier, "requestedDeviceOrientation": requested,
            "actualDeviceOrientation": name(XCUIDevice.shared.orientation),
            "appFrame": rect(beforeApp), "windowFrame": rect(before), "targetScene": info,
            "screenshotPixels": ["width": screenshot.image.size.width * screenshot.image.scale,
                                  "height": screenshot.image.size.height * screenshot.image.scale],
            "rawCGImagePixels": ["width": pixels.width, "height": pixels.height],
            "screenshotImageOrientation": screenshot.image.imageOrientation.rawValue,
            "scale": UIScreen.main.scale, "boundsVerifiedBeforeAndAfter": true
        ]
        metadata.merge(extra) { _, new in new }
        let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys]),
                                       uniformTypeIdentifier: "public.json")
        attachment.name = label + "-metadata"
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }

    private func attach(_ label: String, string: String) {
        let attachment = XCTAttachment(string: string)
        attachment.name = label
        attachment.lifetime = .keepAlways
        test.add(attachment)
    }

    private func rect(_ frame: CGRect) -> [String: CGFloat] {
        ["x": frame.minX, "y": frame.minY, "width": frame.width, "height": frame.height]
    }

    private func name(_ value: UIDeviceOrientation) -> String {
        switch value {
            case .portrait: return "portrait"
            case .portraitUpsideDown: return "portrait-upside-down"
            case .landscapeLeft: return "landscape-left"
            case .landscapeRight: return "landscape-right"
            default: return "unknown"
        }
    }
}
```

## Observed evidence and remaining verification

Evidence is recorded against main baseline
`7475a28bd9c3e1cd0c7f496a63273603a6f4c696` plus this change. The exact observed
configuration is Xcode 27.2 (27B52), iPadOS simulator 27.2 (24B8117), iPad Air
11-inch (M4), English with locale `en_US@rg=atzzzz`, backing scale 2. Other
runtimes, devices and locales are unverified.

Two passing native sessions observed these screen-point frames, including saved
landscape-left and portrait starting orientations. All landscape
captures are full 2360 × 1640-pixel images; portrait captures are 1640 × 2360.

| Check | Actual observation | Result |
| --- | --- | --- |
| Portrait | Window `(0, 0, 820, 1180)`, target interface portrait | Passed |
| Physical landscape-left | Window `(0, 0, 1180, 820)`, target interface landscape-right | Passed |
| Physical landscape-right | Window `(0, 0, 1180, 820)`, target interface landscape-left | Passed |
| Narrow left | Window `(70, 91, 375, 606)`, scene width 375, compact class, collapsed detail | Passed |
| Narrow right | Window `(735, 91, 375, 606)`, scene width 375, compact class, collapsed detail | Passed |
| Inputs on both sides | Done/All filters changed and restored; visible Settings switches and bounds unchanged | Passed |
| App-owned minimum | Window `(240, 50, 700, 606)`, scene minimum width 700, regular class | Refusal observed; unsupported for a narrow audit |
| Restoration | Full-screen window, saved known device/interface orientation and Full Screen Apps mode | Passed |
| Windowed Apps restoration follow-up | Inner audit saved/restored Windowed Apps and portrait full-screen `(0, 0, 820, 1180)`; outer cleanup restored Full Screen Apps with the same bounds | Passed |
| Failure cleanup | Earlier failed audit attempts retained separate restored metadata with `cleanup: passed` | Observed; failed audits do not count as narrow passes |
| Fresh boot with unknown orientation | Audit rejected the unknown initial state before changing mode; explicit portrait preparation passed | Unsupported until prepared |
| Host observation | No foreground change during native startup/audit; Simulator.app absent, DeviceHub already foreground | Ambient observation only |
| Simulator.app closed/backgrounded, cold/warm | Simulator.app unavailable; background preflight returned unverified (66) | Unverified |

The fixture executable SHA-256 was
`3a53f9793e9cbef1cd770c8d511bc4092f7ce9bf4d3cf013eacddeeded5adafa`.
The native refusal, narrow criterion, oriented screenshot extent and live-anchor
regressions passed (four tests, no skips). The package build and all 300 package
tests passed, and project SwiftLint reported no violations. The existing runtime
warning about Info.plist orientation support was also present in the unchanged
fixture feasibility run; no project, runner build or CI settings were changed.
The separately selected `testResponsiveAuditFromWindowedMode` follow-up passed
on the same configuration with no skips, using merged baseline
`1a6a7408f7cec90bd85c7e15cde868992a72daa3` plus this regression. Its inner
`initial` metadata recorded `originalMode: windowedApps`, both narrow windows
again measured 375 × 606 points at `(70, 91)` and `(735, 91)`, and its `restored`
metadata recorded `restoredMode: windowedApps` with `cleanup: passed`. The outer
`baseline-restored` metadata independently recorded `restoredMode: fullScreenApps`
and `cleanup: passed`. Both stages verified portrait device/interface orientation
and full-screen `(0, 0, 820, 1180)` bounds. The fixture executable digest above
was unchanged. The continuous host log contained 1,838 observations with no
foreground change; this remains ambient evidence because Simulator.app was
absent. Fresh closed and background preflights both exited 66. The standalone
documented XCTest source type-checked with the simulator SDK and XCTest framework;
the package build, all 300 package tests and project lint also passed. The
git-ignored `proof` corpus was unavailable; no corpus-backed validation is claimed.
The standard `testResponsiveAudit` also passed separately after this new case,
with no skips and verified portrait full-screen/Full Screen Apps restoration.

Review hardening reran `testRefusedNarrowSizing` and
`testRefusalRequiresObservedMinimum` on the same configuration (two passes, no
skips). The window shrank from 1180 to the reported 700-point minimum and restored
portrait full-screen bounds `(0, 0, 820, 1180)` and Full Screen Apps mode, with
`cleanup: passed`. The observer's eleven synthetic classification checks passed;
substituting the old sampled-state-only decision fails the delayed Simulator
activation case. This is regression coverage, not additional host matrix proof.

This installation provides DeviceHub.app (`com.apple.dt.Devices`) rather than a
discoverable Simulator.app. The host logs identify that distinction. A run with
no Simulator process and an unchanged already-foreground DeviceHub is not proof
of the requested Simulator.app-backgrounded condition. The closed/backgrounded
cold/warm host matrix must still be reproduced on a suitable host before the full
headless support promise or parent #39 can close. Please run that matrix on the
reported configuration, retain the logs and result bundles, and report the
actual window/restoration outcomes; orientation-only evidence is insufficient.

## Duo display discovery and capture (#96)

Source validation used main baseline `3f8bda9b8a549d762a77cb50b9809bd6898e7e1a`,
Xcode 27.2 (27B52), CoreDevice devicectl 651.32 / JSON version 5, and the
`iOS-27-2-iPhone19-4` runtime. Two fresh, run-owned Duo devices reproduced the
baseline: screenshot without a display failed with exit 22,
`NSPOSIXErrorDomain, code=22`, and `Cannot choose between 2 displays`. Boot
readiness repeated that permanent failure for 120 seconds. On the second owned
device the same failure was recorded with `loupe_before` before source edits;
no before image could be produced.

The operator supplied an external simulator test aid, `/tmp/sup_duo_pose/pose`
(with its source `pose.m`). It dispatches private HID hinge events. It was used
only to record fixtures and live evidence, and is **not** shipped or required by
Loupe. The recording recipe was:

```sh
xcrun simctl spawn "$OWNED_UDID" /tmp/sup_duo_pose/pose hinge "$ANGLE" "$PREVIOUS_ANGLE"
# Wait 3 seconds after the event sequence.
xcrun simctl io "$OWNED_UDID" enumerate
xcrun devicectl device info displays --device "$OWNED_UDID" --timeout 15 --json-output displays.json
xcrun simctl io "$OWNED_UDID" screenshot --display=1 --type=png -- outer.png
xcrun simctl io "$OWNED_UDID" screenshot --display=3 --type=png -- inner.png
# Cross-check the selected screen's UUID using the separate capture API:
xcrun devicectl device capture screenshot --device "$OWNED_UDID" \
  --display-unique-id "$ACTIVE_UNIQUE_ID" --destination active.png
```

The real, unmodified query outputs are in `Tests/Fixtures/SimulatorDisplays`.
JSON arguments retain the recording's original output filename. The closed,
open and half-open fixtures correspond to 0°, 180° and 130° respectively.
Synthetic malformed-state and reordered-ID tests modify those recordings in
memory; they are not represented as additional live observations.

| Hinge | `active` screen ID | Native pixel extent | Actual selected screenshot pixels | Scale |
| --- | --- | --- | --- | --- |
| Closed, 0° | 1 | 1398 × 2034 | 1398 × 2034 | 3 |
| Open, 180° | 3 | 2007 × 2853 | 2853 × 2007 | 3 |
| Half-open, 130° | 3 | 2007 × 2853 | 2853 × 2007 | 3 |

`simctl io … enumerate` alone is **insufficient**: every framebuffer port says
`Power state: On`, including the inactive panel. Connected Screens contains
`Screen ID`, `Unique ID`, `Pixel Size`, `Preferred UI Scale` and `Screen Type`,
but no per-screen active state. No selection is inferred from its ordering,
port dimensions, brightness, profile model name or assumed ID numbers.

Simulator support for devicectl was demonstrated with the owned simulator UDID.
The supported JSON contract is `info.outcome == "success"`, `info.jsonVersion == 5`,
and a nonempty `result.displays` array. Each entry supplies `displayId` (positive
integer), `uniqueId` (UUID), `active` (Boolean), `nativeSize` (two positive integral
pixel dimensions), `pointScale` (positive finite number), and `currentOrientation`
(`rot0`, `rot90`, `rot180`, `rot270`). IDs and UUIDs must be unique. Exactly one
entry must be active for automatic selection. Unknown versions, missing or
malformed fields, and zero/multiple active entries fail explicitly. Explicit
selection may capture an inactive screen; unknown IDs list the available IDs.
Both panels reported `backlightState: activeOn` in all three postures, so that
field is not a selection signal. `displayId` and `uniqueId` exactly matched
simctl's Screen ID and Unique ID. Explicit simctl screenshots and devicectl
UUID screenshots had matching extents for the selected panel. Default capture
in both tools remained ambiguous even when only one entry had `active: true`.

One warm preflight query cost about 95 ms for devicectl and 104 ms for enumerate.
During the loaded three-posture recording, devicectl took 0.279–1.419 seconds
and enumerate 0.332–2.797 seconds (one sample per posture; not a benchmark).
Production selection uses **one devicectl subprocess per selected frame**,
including temporary JSON-file I/O, then one simctl screenshot subprocess. It
does not run enumerate as well. A previously unknown multi-display driver pays
one failed screenshot, one discovery query and one selected screenshot on its
first attempt. Subsequent frames refresh selection immediately before capture.
A successful default single-display frame still runs only the original
`io UDID screenshot --type=png -- PATH` command, with no display query.

The per-driver injectable `SimulatorCaptureIO` limits test substitution to
screenshot/query subprocesses, clock and sleep. `SimulatorScreenshotFrame`
keeps PNG bytes, actual pixel extent and the matching `SimulatorDisplay`
(including ID, UUID, scale and orientation) together. Settling compares all of
these and returns the final frame. Selected-frame metrics override the cached
preparation scale. Readiness uses the same path and passes the remaining deadline
budget into queries and screenshots. Only the exact simctl startup diagnostic
`Screen capture service not available.` is retryable; this diagnostic is present
in the installed simctl executable. Other permanent/unknown errors, malformed
queries, missing output files, decoding failures and cancellation propagate.
One bounded ambiguity recovery is separate from readiness polling.

Geometry, tree/scene membership, annotations, input routing, CLI flags and MCP
propagation remain #97/#98 work. In particular, matching devicectl/simctl IDs
and UUIDs does **not** establish a UIKit screen or XCUI index mapping. No live
input, annotation, or geometry-bridge correctness is claimed here. The ignored
`proof` corpus could not be recovered; tests omitting it are incomplete validation
of that corpus, independently of the recorded display regressions.

## Selected-display identity gate (#102, partial evidence)

Examined baseline: `origin/main` **438cb2c406c8f7c7f215419236e317550917d00a**,
including merged #101 and the #97 implementation plan. This gate adds an
executable resolver contract, synthetic regressions and opt-in audit diagnostics.
It does **not** establish a successful production mapping, integrate the bridge
endpoints, or complete the requested three-posture target observation matrix.

### Live receipts and tool boundary

`Tests/Fixtures/SimulatorDisplays/Mapping` contains new, unmodified devicectl
JSON v5 and simctl enumeration from the inspect_ui-owned Duo
`76EE2A0F-732B-40DD-94F8-AE61A0BD7074`. The recording used Xcode 27.2 (27B52),
CoreDevice 651.32 and the iOS-27-2-iPhone19-4 runtime. The initial posture was
not independently angle-measured; it must not be relabelled a measured 0° run.

| Panel | displayId | uniqueId | active | native pixels | scale |
| --- | --- | --- | --- | --- | --- |
| Outer | 1 | AA025454-BDC2-4CC0-B918-6DDEFC486E6C | true | 1398 × 2034 | 3 |
| Inner | 3 | F4EA0D02-14C8-438F-A7C2-5E76DFE0F5A8 | false | 2007 × 2853 | 3 |

Both backlights were `activeOn`. The IDs/UUIDs agree across these two host
schemas. Explicit simctl screenshots of both panels completed and were retained
under the managed Builds folder; they prove no target membership. The previous
#96 closed/open/half-open recordings remain historical host-selection evidence,
not new UIKit/XCUI evidence for this gate.

Initial inspect_ui operation `effc38a1-8841-402d-b303-a3e59e55b01f` allocated and
booted that device but timed out after 120 seconds. Its omitted-display screenshot
failed with exit 22: `Cannot choose between 2 displays`. It returned no
`evidencePath`; **no visual verification is claimed**. A TaskDemo build request
(`25a8fffb-b057-40f3-ac5e-42475c41008c`) was interrupted by planned maintenance
and became unknown after restart. A second request
(`984b98e8-d986-49fc-a382-4b7c67877343`) reused the owned device and subsequently
returned `Swift.CancellationError error 1` after another maintenance interruption.
No successful simulator build or target launch receipt was returned.

The owned device was observed shut down after maintenance. No shared device was
modified, and no bulk shutdown, private posture helper, daemon restart, project
setting change or shell build was used. `simctl io` help supplies no hinge control;
its screen power/geometry controls are not evidence of physical posture. The
historical external private HID aid was not accessed. Open, half-open,
fold-away-and-back, target UIKit screens/windows and native XCUI screens remain
**unobserved in this run**. Inactive-panel target ownership is also unverified.

### Supported API/schema constraints

The host schema remains the strict devicectl v5 contract documented above.
Review of the installed iOS 27.2 SDK's public `UIScreen.h`, `UIWindowScene.h`,
`UISceneSession.h`, `UIApplication.h` and XCUIAutomation `XCUIScreen.h` found:

| Link | Supported observation | Identity limit |
| --- | --- | --- |
| Host ID ↔ host UUID | devicectl displays and simctl Connected Screens | Host association only |
| Target window → scene → UIKit screen | `window.windowScene`, `scene.windows`, `scene.screen` | Available inside the target process; no host display ID/UUID on UIScreen |
| Target scene session | `UISceneSession.persistentIdentifier` | App session identity, not a physical display or window identity |
| Target connected screens | Screens reached through `UIApplication.shared.connectedScenes` | Own process only; absence does not prove an inactive panel has no target scene |
| XCUI screen enumeration | `XCUIScreen.screens`, `main`, screenshot provider | Active screens only; no public display ID/UUID or target-window-to-screen property |
| XCUI target windows | `XCUIApplication.windows` and frames | No public scene/session/screen ownership key joining the host schema |

Apple documents [scene.screen](https://developer.apple.com/documentation/uikit/uiwindowscene/screen)
and [XCUIScreen](https://developer.apple.com/documentation/xcuiautomation/xcuiscreen).
The headers expose metrics and coordinate spaces but no supported identity-bearing
join completing **host ID/UUID → UIKit/XCUI screen → arbitrary target window**.
The runner's UIKit scene belongs to the runner. ObjectIdentifier strings are
process-local observations, can be reused after object destruction, and must
never be treated as host identities. Foreground/key-window state, screenshot
similarity, equal metrics and enumeration order do not repair the missing join.

The opt-in TaskDemo probe revision 2 records its own session, scene/window/screen
object observations, attachment revision, probe epoch, screen metrics and actual
window membership. `hostDisplayIdentity` is deliberately null. It reaches screens
through connected target scenes without using deprecated `UIScreen.screens`.
`DisplayMappingAuditTests/testRecordTargetAndScreens` is a finite native audit in
`Bridge/Tests/BridgeServer.swift`; it combines that target receipt with all public
active XCUI screen observations and target window frames in a retained JSON
attachment. It must run separately from `testServe`, once per externally prepared
posture. Neither the probe nor that test authorizes production mapping. Their
syntax was checked, but no successful Xcode compilation/execution was obtained.
The configured MissionControl test partition is SwiftPM LoupeTests; selecting
`DisplayMappingAuditTests` there cannot execute this Xcode-only test. The scoped
attempt was cancelled with the run during maintenance; no native pass is claimed.

### Resolver and #103 handoff

`Sources/LoupeSim/SimDisplayMapping.swift` defines the executable internal contract:

- Inputs: simulator UDID, selected host display (ID, UUID, active state and metrics),
  target bundle, current generation, observation continuity and independent evidence.
- Outputs: `verified(Ownership)`, `unverified(reason)`, `inactive`, or `unsupported(reason)`.
  Ownership carries simulator, display ID/UUID, screen, target bundle, scene,
  window and generation. Metrics cannot create ownership.
- `resolvePublicAPIs()` returns unsupported for an active selected panel and inactive
  for an inactive one. No supported live identity provider exists in this change.
  `supportedIdentity` is a trusted-adapter seam for a future independently proven
  API, exercised only with explicitly synthetic receipts here. Never deserialize
  that case from a host request, echo host assertions into it, or promote a probe
  receipt to it. An API name string alone is not evidence.
- Generations comprise a fresh UUID epoch and monotonic revision. The owner must
  serialize event invalidation with observation and delivery. Every observed
  display, geometry, scene or window replacement increments the revision; returning
  to identical values cannot revive a token. Restart, reconnection, observer gaps
  or counter exhaustion replace the epoch. This is a contract, not an installed
  event monitor.

`devicectl device info displays --stream` documents current state on subscription
and updates on change. It is a candidate host invalidation source, **not tested
here for fold event completeness, ordering or away-and-back loss**. In the target,
scene activation/deactivation/disconnection and
`windowScene(_:didUpdateEffectiveGeometry:)` provide lifecycle/geometry observations;
the SDK says the latter runs when a scene changes screens. They belong to that
process and cannot establish continuous arbitrary-target ownership from the runner.
Polling equal metrics twice cannot set `continuousObservation = true`. Without
proven continuous ownership, old interactive contexts must remain unverified.

#103 must bind and revalidate this result at geometry, describe and delivery,
requiring unverified/unsupported multi-display geometry, describe, annotation,
hit-testing and input to fail closed before coordinates or touches are produced.
Explicit simctl screenshots, including inactive panels, remain available without
starting the bridge. This change does not itself enforce the endpoint policy;
#103 owns that integration and #104 owns capture/facade propagation. The missing
live matrix remains a #102 evidence gap, rather than a claimed successful mapping.

Synthetic `SimDisplayMappingTests` cover equal metrics with different ID/UUID,
missing window membership, wrong target, observation-only evidence, inactive
selection, missing continuity, fold-away-and-back, scene replacement and epoch
reset. Synthetic positive receipts test the contract only. The ignored `proof`
corpus has no retained copy (`mc corpora`); tests omitting it are incomplete corpus
validation. Final package verification is reported in the PR and issue wrap-up.

### PR #105 native compilation follow-up

Review found retained `UIScreen.main` deprecations in the touched bridge source.
The iPad audit now obtains scale from the target probe and rejects unavailable or
invalid scale. Production geometry obtains metric-only context from a unique
screen reached through the runner's connected scenes; missing/ambiguous context
leaves geometry invalid. This does not establish target ownership or complete
#103's multi-display enforcement.

The review follow-up compiled both native sources against Xcode 27.2: TaskDemo
through inspect_ui and the test-only bridge scheme using `build-for-testing` in
the prescribed scratch. inspect_ui's plain `build` action cannot build that
scheme (exit 70, no build-action destinations). No project settings were changed.
Native compilation also exposed the new audit's unavailable `NSStringFromCGRect`
spelling; the harness and probe now use `NSCoder.string(for:)`. The existing
native input-test helper now serializes coordinates as Double and carries the
row-label identity metadata that production sends, fixing its CGFloat cast and
form-control stale-reference failures without weakening production validation.

On the inspect_ui-owned iPad Pro 11-inch (M5),
`BEF5DE88-CD9E-4CBD-B9C4-1719B16C4F17`, all four scoped native tests passed:
`testTargetControlChangesThroughActionHandler`, `testGeometryRejectsStaleSelection`,
`testRecordTargetAndScreens`, and `testScreenshotExtentIncludesImageOrientation`.
The native logs and XCTest attachments are retained in the managed scratch;
`native-bridge-review-test.log` is the final combined build/test receipt.
This adds single-display iPad execution evidence, not the missing Duo posture
matrix or visual verification through an inspect_ui evidencePath.

There were no Swift compiler warnings. Xcode's AppIntents metadata processor
still warns that extraction is skipped for bundles without an AppIntents
framework dependency; adding an unused dependency to hide it is inappropriate.
UIKit also emits existing runtime advisories about future orientation and launch
screen requirements in the fixture/generated test runner. Those are outside the
source deprecation fix and would require project/runner configuration changes,
which this task excludes. No warning suppression or configuration change was added.
