# Independent Duo verification — baseline

## Outcome

Baseline **3f8bda9b8a549d762a77cb50b9809bd6898e7e1a** compiled and passed the
available tests. Live reproduction was unavailable: the only `inspect_ui`
allocation returned no ownership receipt or UDID, then became unknown after
planned MissionControl maintenance. This is **not a pass for #99 or #95**.
Production code, existing tests and implementation documentation are unchanged.
Remote `main` was still this baseline when checked at the end of testing.
#96–#98 were not integrated; their independent integrated verification remains
outstanding. No regression test was added: this baseline-only task preserves
the implementation and tests owned by those issues.

## Build and tests

Both operations used MissionControl's canonical build/test tools and the
Build / build-and-test configuration, with output outside the checkout.
No shell Swift/Xcode build or project test script was run. There is no
`Scripts/ci-prechecks.sh` at this revision. No Swift files changed, so there
were no changed Swift files requiring semantic diagnostics.

| Gate | Operation | Measured result |
| --- | --- | --- |
| `build()` | `1d1ae199-55f2-40c2-8644-597a9acffb79` | Passed; 1,246 s; zero warnings |
| Unfiltered `test()` | `e8928e59-e722-4e06-b115-9fe0a150ca7b` | Passed; 689 s total; 528 tests in 78 suites, zero failures; test execution 65.516 s; zero warnings |
| Project lint | `swiftlint lint --strict`, SwiftLint 0.65.1 | Passed; zero violations or warnings |

Both build/test operations report the exact baseline SHA above. Full logs:
`missioncontrol://build/log?id=1d1ae199-55f2-40c2-8644-597a9acffb79` and
`missioncontrol://build/log?id=e8928e59-e722-4e06-b115-9fe0a150ca7b`.
The scratch/artifact directory is
`/Users/oliver/Library/Caches/MissionControl/Builds/.prewarm/artifacts/Loupe-tree-04`;
its debug products are available through `debug`.
The unfiltered LoupeTests run includes `SimGeometryTests`, the extensions in
`SimFacadeGeometryTests.swift` and `SimFacadeCaptureTests.swift`, and
`SimCaptureGeometryTests` (suite “Simulator full framebuffer capture”).
The facade scale/crop/annotation and element-at cases appear in the full log.
No new display tests exist in this baseline.

The tool reports full configured test coverage, but **corpus validation is
incomplete**: `mc corpora --repo Cocoanetics/Loupe` found no retained `proof`
directory in the canonical checkout or any listed worktree. Passing available
tests does not establish coverage of absent evaluation assets. Historical CI
run 51815759594 is not used as this run's evidence. No warnings were fixed or
left outstanding.

## Simulator capability and ownership

The only allocation request was `inspect_ui(action: "capture", target:
"sim:iPhone Duo")`. That name selects a template; it does not authorize use of
the existing template device. MissionControl was responsible for creating the
uniquely named run-owned copy. Operation
`199d9060-9acb-4bff-a4eb-34f63a76100f` started at
2026-12-25 23:17:51 UTC. Its initial response and one bounded follow-up both
reported `state: accepted`, without ownership, UDID or `evidencePath`.
The follow-up took approximately 60.184 s according to the retained event
timestamps. After maintenance, following that same operation returned:

```text
Unknown visual inspection operation '199d9060-9acb-4bff-a4eb-34f63a76100f'.
```

No duplicate request or replacement simulator was started. No device was
adopted from another run, including #96. Read-only inventory confirms the
installed `iPhone Duo` template has model `iPhone19,4` and that runtime
`com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4` is available. Runtime
availability alone does not establish successful allocation.

Without an owned UDID, baseline capture/describe commands were not issued.
There is no measured ambiguous-display stderr or capture/describe duration
from this verifier. Source inspection found that `rawScreenshot` omits a
display ID and `waitUntilResponsive` retries all screenshot errors; these are
code observations, not live reproduction. No posture-control mechanism was
established here, and no display-query output, geometry, screenshots or touch
results were obtained. Other issues' live results are not independent evidence
for this run.

## Retained evidence manifest and cleanup

Evidence root (outside the checkout):

```text
/Users/oliver/Library/Application Support/MissionControl/runs/55F58C6F-FC90-4D43-8C8D-748A3DE250E2/evidence/duo-baseline
```

The following paths are relative to that root and exist:

| Path | Contents |
| --- | --- |
| `manifest.json` | Absolute paths to retained files and explicit missing evidence |
| `build-1d1ae199.log` | Full compilation log |
| `test-e8928e59.log` | Full unfiltered test log |
| `inspect-ui-transcript.jsonl` | Original inspection request/response events with timestamps |
| `devices.stdout`, `devices.stderr`, `devices.json` | Raw device inventory, stderr, command/status/timing |
| `runtimes.stdout`, `runtimes.stderr`, `runtimes.json` | Raw runtime inventory, stderr, command/status/timing |
| `device-types.stdout`, `device-types.stderr`, `device-types.json` | Raw template inventory, stderr, command/status/timing |
| `corpora.stdout`, `corpora.stderr`, `corpora.json` | Actual missing-corpus report and command/status/timing |
| `cleanup-receipt.json` | No returned ownership; no shutdown/delete commands; unresolved daemon cleanup |

Cleanup is **unconfirmed**, not successful: no UDID was returned, so this
verifier issued no shutdown or delete command. The accepted allocation lost
across maintenance needs daemon-owned reconciliation and cleanup; ownership
must not be guessed from device names or inventory differences. Ordinary
`SimDriver.shutdown()` is a no-op and was not treated as a cleanup receipt.
All evidence is retained. There are no posture or action pictures to attach.

## Independent integrated verification still required

After #96/#97/#98 integrate, record their exact tested revision and run all
new display tests through the same full build/test partition. All six parent
acceptance items remain unverified by this baseline run:

1. Establish real posture controls; capture raw queries, geometry and pictures
   closed/open/half-open, automatic capture/describe, a fold during settling,
   and closed→open→half-open→closed within one live driver/session.
2. Verify explicit outer/inner selection and an unknown-ID error listing
   available IDs.
3. Check known annotations and screen/window pixel/point/normalized taps
   against selected-display geometry and visible before/after results; prove
   stale-display actions deliver no touch.
4. Verify single-display fixture command counts and an independently owned
   normal simulator if available.
5. Measure permanent-error fail-fast behavior and transient/cancellation
   handling after the fix.
6. Attach actual three-posture pictures to the relevant PR with build/log
   references and a confirmed receipt for deletion of only the owned UDID.

This finite baseline report leaves #99 open. A later live pass must obtain an
ownership receipt and preserve it before direct use; the lost allocation above
must be reconciled by MissionControl rather than silently replaced.
