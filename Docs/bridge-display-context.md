# Bridge display context v3

This endpoint integration consumes #102's merged contract (`f187a91`). That
contract has **no supported live arbitrary-target membership provider and no
proven continuous target transition source**. No verified multi-display input is
enabled. The existing single-display coordinate behavior remains an explicit
compatibility mode, not a claim that UIKit or XCUI can verify host display UUIDs.

## Host and runner boundary

Before describe, geometry or app input, `SimDriver.bridge(displayScoped: true)`
reads a fresh devicectl inventory. More than one panel, including inactive panels,
is unsupported even when only one is active. The selection must be active. This
happens before starting a runner. Device lifecycle and orientation operations do
not require display ownership; the runner's device buttons retain device semantics.
Explicit simctl screenshots remain available.

A bridge value retains an immutable encoded host selection for that operation.
Every request on that value carries `selectedDisplay` with `displayId`, `uniqueId`,
`active`, `nativeSize`, `pointScale` and `currentOrientation`. These are host
assertions, not an ownership receipt. The runner independently observes XCUI's
active screen count; after seeing multiple screens it refuses geometry, describe
and app input for the rest of that session, including a return to one active
screen. XCUI cannot detect inactive panels: the host inventory gate is essential.
Direct native test sessions retain the old single-screen compatibility path.

Both compiled revision literals are `loupe-display-context-20261227-5`, protocol
is 3, and `display-context` is required. Existing authenticated recovery retains
app selection, reuses compatible runners and retains busy runners on timeout.

## Endpoint and reference handoff to #104 and #98

- `/geometry` returns `displayContext` alongside actual oriented `capturePixels`,
  oriented point `displayFrame`, independently observed `backingScale` and its
  `scaleVerification`, target bundle, windows, selected window, signature and token.
- `/describe` returns `{ roots, displayContext }`. The internal host
  `Bridge.contextualDescription()` preserves both. `Bridge.describe()` remains a
  tree-only adapter for existing callers; shared capture/session propagation is
  intentionally left to #104/#98.
- `displayContext` contains `status`, `source`, `epoch`, `generation` and optional
  `hostSelection`. The only accepted status is `single-display`; source explicitly
  identifies compatibility and unverified host identity. No scene/screen identity
  is invented from the runner scene, dimensions, enumeration order or foreground
  state. Verified target scene/window membership remains unavailable.
- Element resolution retains the description's context. `/geometry` receives it
  as `describedContext` plus the original element reference. `owningWindow` retains
  the owning window's path, identifier and frame, in addition to the existing
  element path/type/identifier/label/row/point validation. Window renumbering within
  the existing single-display behavior remains supported; a path is not a stable
  physical-window identity.
- The signed geometry includes context and host selection, actual observed
  metrics and the selected window. The existing equivalent keyboard-window
  normalization is preserved. Host selection changes invalidate tokens even when
  metrics are identical. `/act` re-observes the live context and re-resolves the
  element before constructing coordinates; type/key also require tokens and a
  selected visible window. Tap-and-type validates again before typing.

The epoch is fresh for each runner session. Explicit selection, launch, activate,
background, termination and orientation operations, changed host selection and
changed sampled display geometry invalidate prior tokens. Counter exhaustion replaces
the epoch. This is **not** a continuous arbitrary-target scene observer: unseen
away-and-back target transitions cannot be inferred from equal samples. Such an
observer and independent target membership proof are prerequisites for any future
multi-display authorization. Never promote `single-display` to `verified` in a
public forwarding layer.

## Selection through the public surfaces (#98)

One selector per invocation, a positive simctl ID, travels in `Loupe.Options.display`;
`CaptureOptions` and `DescribeOptions` carry none, so the two cannot disagree. Nil
means the session's default, then the lit display. `Loupe.withDriver` holds
`SimDriver.withOperation(displayID:)` around preparation, actions and capture.

A live session stamps the selector on each capture, describe, act and record-start
request. The server wraps the entire request in one operation. `act` accepts
`actions` plus `capture`, and `capture` accepts `describe`, so an action with its
picture, or a picture with its tree, is one request under one selection. The single
`action` form still works. A request's override never changes the session's default.

`CaptureResultWire.simulatorContext` is optional. A payload without it decodes to nil,
which authorizes no input. No CLI or MCP argument accepts an expected context.
Recording refuses an explicit selection, requested or inherited, before the crop's
capture and before the device is prepared.

## Verification boundaries

Package tests compile the actual runner reference and context policy through the
existing `DescribedElement.swift` symlink. They cover identity changes with equal
metrics, return-to-one rejection, generation invalidation, stale owning windows,
2x/3x coordinates, all app input paths and compatibility recovery. Fixture touch
counts are separate from transport attempts. A finite native endpoint test also
asserts zero actual input invocations after multi-screen rejection; it requires
Xcode execution and is not part of the configured package test partition.

The configured MissionControl build skips native Xcode targets. No live Duo
posture receipts or native endpoint execution are claimed by package verification.
The ignored `proof` corpus has no retained copy; configured tests do not establish
coverage of those absent image assets. There is no visible product change requiring
before/after screenshots.

Display transition detection compares only request-independent display metrics:
point bounds, actual framebuffer pixels, scale/provenance and device orientation.
Changing the requested app, element or selected window does not advance the global
generation. Per-delivery signatures still include the target, selected window and
its bounds, and are revalidated immediately before input.

Delivery observations feed the same display tracker before element resolution,
including when resolution or delivery is rejected. Observed away-and-back changes
therefore cannot revive an earlier token. After tap-and-type, the focused editable
control is matched by identity and row in its owning window without requiring its
pre-tap centre; ordinary touches still require point containment. Native endpoint
regressions cover rejected delivery followed by return, and an opt-in TaskDemo
lower-field fixture (`-loupe-keyboard-scroll`) whose keyboard scrolls the field.
These native cases require separate Xcode execution; package tests exercise the
shared reference policy, not the native endpoints.
