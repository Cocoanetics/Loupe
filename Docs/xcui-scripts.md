# Running XCUITest source as a script

A UI flow written once, in the XCUITest API, that runs two ways: compiled into a
UI-test target, or interpreted by
[SwiftScript](https://github.com/Cocoanetics/SwiftScript) against whatever is
already on screen.

```swift
import XCUIAutomation

let app = XCUIApplication(bundleIdentifier: "com.example.MyApp")
app.launch()

app.textFields["username"].typeText("admin")
app.secureTextFields["password"].typeText(env("APP_PASSWORD"))
app.buttons["Sign In"].tap()

XCTAssertTrue(app.staticTexts["Dashboard"].waitForExistence(timeout: 10))
app.screenshot().attach(named: "after-login")
```

```bash
loupe script login.swift --screenshots ./proof
```

No Loupe vocabulary anywhere. That matters for more than taste: it is the API the
app's existing tests are already written in, the API agents already know, and a
flow proven by hand pastes into a test target unchanged.

The job is not really *testing*, though — it is **navigate, then observe**. Drive
the app to the screen where a change shows, then print the values and capture the
proof. Expectations exist so that an unattended run has a meaningful exit status
rather than a screenshot of the wrong screen, not because a script should read
like a test suite.

## Why it is a facade and not Apple's framework

The tempting design is to bridge `XCUIAutomation` directly — no
re-implementation, exact semantics for free. It does not work, and it fails late
enough to be worth recording.

The framework is real and public
(`…/MacOSX.platform/Developer/Library/Frameworks/XCUIAutomation.framework`).
A plain command-line tool links and compiles against it happily, then throws on
the first call:

```
NSInternalInconsistencyException: Device is not configured for UI testing -
use of XCUIApplication is not supported.
```

from inside `-[XCUIApplication commonInitWithApplicationSpecifier:device:]`. XCUI
is a client of `testmanagerd`, and the daemon only grants a session to a process
it launched as a UI-test bundle. The constructor throws before any bridge code
could run, so nothing here can be Apple's implementation.

What it *can* be is a faithful surface over the same idea, backed by the drivers
Loupe already has. In exchange for giving up Apple's implementation you get the
things a test runner cannot do: drive an app that is already running, one nobody
wrote a test target for, or a web page; start in under a second; and never bring
the app forward or move the pointer.

## How one file runs both ways

`Interpreter.registerOnImport(_:module:)` keys on the import name as a **plain
string** — it never resolves a real module. Registering the XCUI surface under
`"XCUIAutomation"` makes the dispatch fall out for free:

| The same file | resolves `import XCUIAutomation` to |
| --- | --- |
| compiled into a UI-test target | Apple's framework |
| run by `loupe script` | this module, backed by Loupe |

Not a shim to opt into, not a conditional import, not a source difference of any
kind. `import XCTest` and `import Testing` are registered too, since roughly half
of real UI-test code drives `XCUIApplication` from Swift Testing rather than
`XCTestCase`.

## What is covered

Native `XCUIDevice` orientation and `XCUICoordinate` window setup are not
implemented by the SwiftScript facade. Use the complete compiled XCTest flow in
[simulator-audits.md](simulator-audits.md) for an iPad narrow-window audit. Run
setup, inputs, captures and restoration in that one finite session on a dedicated
simulator with no live Loupe bridge; Loupe commands can resume after it ends.
An app activation or XCTest teardown is not a verified window-state handoff.

Ranked by how often each appears in ~4,500 lines of existing UI-test code, since
that is a better guide to what matters than the header order.

| | |
| --- | --- |
| Waiting | `waitForExistence(timeout:)`, `waitForNonExistence(timeout:)` |
| Queries | keyed subscript, `firstMatch`, `element(boundBy:)`, `matching(identifier:)`, `matching(_:)`, `matching(_:identifier:)`, `containing(_:)`, `count`, `allElementsBoundByIndex`, `descendants()`, `children()` |
| Element types | all 82 query providers — `buttons`, `staticTexts`, `textFields`, `secureTextFields`, `collectionViews`, `menuItems`, `outlines`, `popUpButtons`, … |
| Attributes | `exists`, `isEnabled`, `isHittable`, `isSelected`, `label`, `value`, `identifier`, `title`, `elementType`, `frame`, `debugDescription` |
| Actions | `tap()`, `click()`, `rightClick()` (macOS), `typeText(_:)`, `swipeUp/Down/Left/Right()`, `screenshot()` |
| Application | `XCUIApplication(bundleIdentifier:)`, `launch()`, `activate()`, `terminate()`, `state`, `launchEnvironment`, `launchArguments`, `typeKey(_:)`, `typeKey(_:modifierFlags:)` |
| Predicates | `NSPredicate(format:)` over `label`, `identifier`, `value`, `title`, `isEnabled` with `==`, `!=`, `CONTAINS`, `BEGINSWITH`, `ENDSWITH`, `MATCHES`, `[c]`, `AND`, `OR` |
| Expectations | `XCTAssertTrue`, `XCTAssert`, `XCTAssertFalse`, `XCTAssertEqual`, `XCTAssertNotEqual`, `XCTAssertNil`, `XCTAssertNotNil`, `XCTFail`, `XCTUnwrap`, `XCTSkip` — see below |

### Keyboard modifiers

`typeKey(_:modifierFlags:)` accepts a single flag or a flat array of flags:

```swift
app.typeKey("g", modifierFlags: [.command, .shift]) // cmd+shift+g
app.typeKey("g", modifierFlags: .command)           // cmd+g
app.typeKey("g", modifierFlags: [XCUIElement.KeyModifierFlags.command, .shift])
let command = XCUIKeyModifierFlags.command         // compatibility type spelling
app.typeKey("g", modifierFlags: [command, .shift, command]) // deduplicated
app.typeKey("g", modifierFlags: [])                 // plain g
app.typeKey("g")                                    // plain g
```

On `mac:` targets, supported flags are `.command`, `.shift`, `.option` (alias `.alternate`),
`.control` and `.function`. Loupe forwards them in the stable order
`cmd+shift+option+ctrl+fn`, deduplicating repeats. Qualified constants may be
stored in variables, including arrays of qualified constants; bare leading-dot
values need argument context.

`web:` targets support Command, Shift, Option/Alternate and Control, but reject
Function. `sim:` targets reject every nonempty modifier combination because
the simulator bridge accepts only unmodified keys. Omitted modifiers, `[]` and
the empty string still send the plain key on both surfaces. These restrictions
apply to every modifier spelling and are checked before driver acquisition.
Live-session targets (`@name`) use the limits of their underlying target.

Modifier strings are a **Loupe-only compatibility form**, not reusable XCUI
syntax: `app.typeKey("g", modifierFlags: "cmd+shift")`. String tokens are
case-insensitive and may have surrounding spaces. Accepted aliases are
`cmd`/`command`/`meta`/`⌘`, `shift`/`⇧`, `alt`/`opt`/`option`/`⌥`,
`ctrl`/`control`/`⌃`, and `fn`/`function`. The empty string sends the plain key.
Every token is validated, so `"cmd+unknown"` and `"cmd+"` fail before a driver
is acquired.

`.capsLock` and `.alphaShift` are explicitly unsupported: Loupe's key parser
cannot represent Caps Lock. Unknown flags, foreign enums, associated payloads,
wrong types and nested arrays are rejected rather than sending an unmodified
key. Raw-value construction and general OptionSet operations such as `union`,
`insert` and bitwise algebra are outside this supported subset. Recorded shortcut
delivery does not establish that a background NSOpenPanel accepts it or opens
Go to Folder.

### Additions

Five things XCUI does not have, each earning its place:

- **`waitForExistence(timeout:orFailure:)`** — race the expected screen against
  the app's own error. Waiting for a dashboard that never arrives burns the whole
  timeout and then reports nothing useful; this returns in the time the app takes
  to reject you. Measured on the sample login: 25 s becomes 0.6 s.
- **`waitUntil(labelContains:timeout:)`** / **`waitUntil(valueContains:timeout:)`** —
  wait for an attribute to *change*, not merely for an element to exist. Every
  surveyed test suite hand-rolls this around `RunLoop.current.run(until:)`.
- **`setText(_:)`** — assign a value rather than select-all-then-type. Faster
  through accessibility, but it sets what the field shows: SwiftUI keeps the
  write out of its model unless the field is being edited, so use
  `typeText(_:)` there. A secure field shows only mask characters, so a write to
  one can be checked for length and nothing more.
- **`scrollToVisible()`** (also spelled `reveal()`) — ask the app to reveal the
  element instead of guessing a scroll distance. `AXScrollToVisible` is what
  VoiceOver uses to follow focus, and it works inside nested scrollers.
- **`XCUIApplication(target:)`** and **`env(_:)`** — a web page or a live session
  has no bundle identifier, and a password should come from the environment
  rather than the script. `env` uses the same `{{NAME}}` machinery as the CLI, so
  a secret never reaches a transcript.
- **`captureBefore(named:)` / `captureAfter(named:)`** — the point of the whole
  tool, and the reason a script exists at all. XCUI's `screenshot()` is an
  attachment; this is a comparison. `captureAfter` returns `summary`,
  `isDifferent`, `changedPercent`, `changedRegions` and `path` — the last being a
  side-by-side BEFORE | AFTER image with the changed regions boxed, ready to
  attach to an issue.

```swift
app.captureBefore(named: "totals-fix")
app.buttons["Recalculate"].tap()
XCTAssertTrue(total.waitUntil(labelContains: "1,284", timeout: 5))
let proof = app.captureAfter(named: "totals-fix")
print(proof.summary)   // 0.10% of pixels differ, max channel delta 255, 1 region(s)
print(proof.path)      // ~/.loupe/sessions/totals-fix/compare.png
```

Both use the driver the script already holds open, rather than the one-shot
`loupe before` / `loupe after`, which open their own — on a web target that would
mean a fresh page load, throwing away the state the script just navigated to.

### Divergences

`loupe script --divergences` prints this list; it also lives in
`XCUIModule.divergences` so it cannot drift from the code.

- `tap()` and `click()` are one verb. An accessibility tree has a single notion
  of activation, and this removes the `#if os(…)` twins that split real suites in
  half.
- Activation goes through AX, so the app never comes forward and nothing moves on
  screen.
- `launch()` attaches to a running app rather than starting a fresh one, unless
  `launchEnvironment` / `launchArguments` are set. Those only reach a process
  Loupe starts, so then each surface either delivers them or throws — never
  silently ignores them:
  - simulator: the app is restarted with them, discarding the state of a running
    copy;
  - Mac: a running app is refused (quitting it could lose unsaved work) — quit it
    first;
  - web pages and live sessions: refused.

  `activate()` is XCUI's: a running app is brought forward, never restarted, and
  keeps the state and options it already has; an app that is not running —
  including one that quit after `launch()` — is started with the options. The
  device decides which, not whether the script launched it. Web pages and live
  sessions refuse the options here too.

  On a Mac, a path (`XCUIApplication(target: "mac:/…/Debug/MyApp.app")`) names
  the copy running from there in every step, whichever other copies share its
  bundle id: in queries, `state` and `terminate()`, and in `launch()` and
  `activate()`, which bring that copy forward or fail if macOS brings another
  one forward instead. A bundle id given along with the path does not change
  that. While only another copy is running, `launch()` and `activate()` refuse,
  with or without options: a second copy would share the first one's preferences
  and data. The error names the running copy; quit it with `terminate()` on that
  copy, or name that copy instead.
- The keyed subscript also accepts a substring of the label, ranked below every
  exact match. SwiftUI merges a row's texts into one element, so exact-only
  matching fails on the single most common real case. The cost is that a very
  short key can match something XCUI would not — `buttons["n"]` finds "Open". It
  never matches Loupe's internal node handles, though, which would be worse: an
  arbitrary element, silently.
- `typeText(_:)` on macOS gives an unfocused field keyboard focus itself, where
  XCUI raises. It sets `AXFocused` — what Tab and VoiceOver move — which works
  with the app in the background and is the only way into a field without
  `AXPress`, such as a SwiftUI `SecureField`. Taking focus selects the field's
  text, as Tab does, so the typing replaces it; a field that already had focus
  keeps its caret. An element that does not take focus this way is pressed
  instead. The field's window becomes the app's main one, which is where keys
  go; a panel does not, so raise it first (`loupe window raise`). Focus is
  verified before the first character, and a field that will not take it raises
  — nothing is written through `AXValue` in its place, since SwiftUI keeps such
  a write to an unfocused field out of its model. Assert on what the model
  drives (`XCTAssertTrue(app.buttons["Save"].isEnabled)`), not on the field's
  value.
- `rightClick()` opens the context menu with `AXShowMenu`, so the pointer never
  moves, and only on macOS. An element that does not offer `AXShowMenu` raises
  an error naming `cursorRightClick()`, a Loupe addition that makes a real
  secondary click at the element's centre — visible to the user, and refused
  when another window covers it. While a menu is open, `app.menuItems["…"]`
  finds its items before the menu bar's; `tap()` on one presses it and checks
  that the menu closed, and a menu the script opened is closed when the script
  ends or fails. Simulator and web targets refuse both calls with a hint.
- `doubleTap()` (and `doubleClick()`) and `press(forDuration:)` work on
  simulator targets, through the UI-test runner, at the element's centre. On
  macOS `doubleTap()` raises an error naming `cursorDoubleClick()`, a Loupe
  addition that makes a real double click at the element's centre — visible to
  the user, and refused when another window covers it, like `cursorClick()`.
  `press(forDuration:)` raises on macOS: there is no accessibility action for a
  timed press. Web targets refuse all three. `press(forDuration:thenDragTo:)`,
  `twoFingerTap()`, `pinch` and `rotate` still raise everywhere.
- iOS-only queries (`keyboards`, `pickerWheels`, `statusBars`, `touchBars`) say
  why they cannot be satisfied instead of quietly matching nothing.
- `isSelected` reports focus and `isHittable` reports a non-empty enabled frame;
  XCUI computes both from a real hit test.
- Keyboard modifier flags support only the constants and flat arrays listed
  above, plus Loupe-only strings. Web targets reject Function; simulator targets
  reject all nonempty modifiers. Live sessions use their underlying target's
  limits. Caps Lock/alphaShift, raw-value construction
  and general OptionSet algebra are unsupported.
- `sim:` targets require the XCUITest runner bridge for element queries and
  input. Modifier shortcuts remain unsupported even with that bridge active.

### Interpreter limits

One SwiftScript gap still stops a *verbatim* Swift Testing file from running; two
earlier ones have been closed.

- **`#expect` and `#require` cannot be written**, because the interpreter has no
  evaluation for a macro expansion, and `@Test` / `@Suite` are refused as unknown
  attributes ([#14](https://github.com/Cocoanetics/SwiftScript/issues/14)). This
  is the one gap that still stops a real Swift Testing file from being pasted in
  and run. It is not a spelling problem that could be worked around with a plain
  function: the reason `#expect` is a macro is that it reports the *source text*
  of the expression and the operand values, and a function only ever receives
  `false`.
- Direct leading-dot arguments such as `descendants(matching: .any)` work via
  [SwiftScript #13](https://github.com/Cocoanetics/SwiftScript/pull/13).
  Leading-dot members inside array arguments to opaque bridges additionally
  require [SwiftScript #24](https://github.com/Cocoanetics/SwiftScript/pull/24),
  adopted at `25f998fbb1d803e44d9c1733036a01ddcd0c018b`. Loupe validates those
  deferred members for each bridge; this is not universal leading-dot support
  in arbitrary expressions or builtin containers.
- ~~Errors thrown from a bridge cannot be caught~~ — also closed by #13. A script
  can now `do`/`catch` a failed `tap()` and retry, which is what made a
  retry-on-failure flow worth writing as a script in the first place. The waiting
  API still returns `false` rather than throwing, because that is Apple's
  contract: ask the
  failure element's `.exists` to find out *which* condition tripped.

### Expectations follow Swift Testing's model

The spellings above are XCTest's, because they are real API that compiles in a
test target and `#expect` cannot yet be evaluated. What has been taken from
Swift Testing is the part that matters more than the spelling:

- **An expectation records an issue and the run continues.** Only the unwrapping
  form (`XCTUnwrap`, Swift Testing's `#require`) throws.
- A script that ran to completion having recorded issues is a **failed** run, and
  every issue is reported together at the end.

That is XCTest's real behaviour too — `XCTAssertTrue` has never stopped a test —
and for UI automation it is much the better half of the bargain: one run surfaces
every problem, each with the screenshot that was on screen when it happened,
instead of dying on the first and saying nothing about the rest.

```
login.swift FAILED after 2.3s
  ✗ dashboard did not appear
  ✗ XCTAssertEqual failed: Optional(String("2")) != String("7")
  ✗ the sidebar was still showing the previous account
```

Assertions are *not* catchable, deliberately: they are globals rather than bridge
methods, so a `do`/`catch` around a retry loop can recover from a missing element
without silently swallowing a failed expectation.

## Design notes

**Queries are staged, and stay lazy.** A query is a chain of stages — reach some
nodes, narrow them, optionally pick one, then descend into what is left. That is
what makes `app.tables.cells` mean "cells inside tables" rather than "things that
are both a table and a cell"; the flat-filter model that preceded it answered the
intersection, so every chain between two different types came back empty. It also
keeps `cells.element(boundBy: 2).buttons` scoped to row 2.

`app.buttons` resolves nothing until something is read off it, exactly as in
XCUI. That is not a detail to paper over — it is what lets a query survive the
screen changing underneath it, and it maps cleanly onto Loupe, where every action
re-describes the tree anyway. A polling loop therefore describes once per tick,
not once per query.

**Element types are matched against measured roles.** The mapping from XCUI's 82
query providers onto Loupe's fifteen normalized roles was written from the
headers first and was wrong in a dozen places — `<table>` describes as a `group`,
not a `list`; `<select>` as a `list`, not a `button`. The table now reflects what
the drivers actually emit. Native roles are matched as substrings (macOS glues
the subrole on: `AXTextField/AXSecureTextField`) but web roles are matched whole,
because a substring test there made `scrollViews` match a `scrollbar`.

**One driver for the whole script.** The CLI opens a driver per command; a script
holds one open for its lifetime. Per-statement teardown would mean a fresh page
load before every `tap()`, throwing away the login you just performed. `@session`
targets are the exception in the other direction — their shutdown is a no-op, so
a script can attach to a session someone else opened and leave it running.

**A timeout response and native completion are separate events.** Each invocation
of `ScriptRunner.run` establishes a child `Deadline.WorkScope` before acquiring a
driver or evaluating the interpreter. Both `Outcome` and `ScriptReport` carry
`nativeWork` snapshots and a live `completion` handle. A nested deadline records
structured abandonment before the bridge renders its error, so `try?`, polling,
focus-error transformations and fallback paths retain it even when the script
eventually passes. Assertion text, source, output and filenames are never inspected
for this signal.

```swift
let report = await LoupeScript.run(request, timeout: 120)
publish(report) // may be a prompt failure while native work is still finishing
await report.completion?.waitUntilDrained()
// It is now safe for the embedding host to release this invocation's UI slot.
```

The immutable `nativeWork.abandonments` array records `deadlineExceeded` or
`callerCancelled`, operation and parent IDs, redacted labels where available, and
whether each operation had finished when the snapshot was taken. Historical
abandonment can coexist with a drained scope. `outstandingOperationIDs`, `rootExited`
and `pendingCleanup` describe current state; in process, `completion.snapshot`
refreshes it and `isDrained` combines those conditions. The live handle supports
late, multiple and cancelled observers; cancellation never releases the wait early.

Drivers are retained during preparation, including failure, and until native
producers finish. Shutdown is awaited for ordinary runs and deferred for outstanding
native work; completion includes shutdown. A script timeout preserves partial
issues, output, attachments and native-work metadata while replacing the verdict.
A cooperative script timeout that fully unwinds has no outstanding native work.

MCP JSON encodes `nativeWork` but omits `completion`. Older JSON without metadata
decodes with `nativeWork == nil` (tracking unknown); decoded reports never have a
live handle. JSON cannot notify a remote host of later drain or reconnect via an
operation ID. An operation that never finishes keeps its resources and completion
pending. Detached work or callbacks must remain awaited inside a tracked body for
their full lifetime. For hosts using `LoupeTools`, scope the entire invocation to
also cover an outer `CallTrace` timeout; see the README's embedding example.

**Element types are a table, not 240 closures.** 82 query providers across three
receiver types vary only in which roles satisfy them. Every name is registered
even when nothing can back it, so pasting a real test in never dies on an unknown
property: it either works or says precisely why it cannot.
