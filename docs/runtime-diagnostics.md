# Window operations, failure diagnostics, and recovery

## Always-on Failure Diagnostics (in-memory ring buffer)

EdgeStash maintains an always-on, fixed-capacity (512 entries) in-memory ring
buffer for failure and graceful-fallback events with zero routine disk I/O.
Records contain structured timestamps, category, event name, reason, optional
app bundle identifier, and sanitized numeric/enum metadata. Window titles,
document names, session aliases, keystrokes, and pixel data are never stored.

Under **Settings → Labs → Diagnostics → Failure Diagnostics**, the owner can:

- View the recent failure count and latest incident summary.
- **Export Failure Report…** as a local Markdown file (with an optional
  **Anonymize app IDs** toggle that replaces bundle identifiers with stable
  opaque labels inside the exported report).
- **Clear** the in-memory ring buffer.
- Toggle **Timed file logging (15 min)** to enable the local rotating
  `~/Library/Logs/EdgeStash/runtime.jsonl` writer in an ordinary Release build
  for 15 minutes; the writer flushes and stops automatically when the timer
  expires or when turned off.

### Failure diagnostic categories

| Category | Meaning |
|---|---|
| `captureRejected` | Window capture refused (ineligible role, fullscreen, unreadable frame, already managed, or disallowed edge). |
| `shortcutFailed` | Global/app hotkey registration failure, empty target, or capture refusal on shortcut dispatch. |
| `outerParkRejected` | Exposed outer-edge collapse failed placement, bled onto a neighbor display, failed alpha write, or clamped beyond tolerance without fallback. |
| `outerParkFallbackMinimize` | An exposed edge selected INV-9 minimization after a clamp or refused park. Check the subsequent minimize confirmation for the result. |
| `seamRevealFailed` | Display-anchored seam reveal refused or cancelled (Space unavailable, full-screen Space, move timeout, or commit rollback). |
| `axError` | Accessibility attribute/action failure beyond normal absent-attribute checks. |
| `axLaneBusy` | Main-thread interactive AX request rejected because the target PID's AX lane already had work in flight. |
| `inputMonitorDegraded` | Event tap disabled by timeout or system and fell back to secondary monitor. |
| `recoveryFailed` | Post-write recovery confirmation expired or restoration retries exhausted. |
| `persistenceFailed` | Settings or rescue journal write/read failure. |

## Reading 0.2.4-alpha (20) failures

- `outer-park-observed` compares AX with the same window number and PID
  from WindowServer. A zero or stale rectangle can mean publication is
  still pending. `alphaSet=true` is an acknowledgement, not opacity evidence.
  A 40pt lip with observed alpha 1 is visible. A fully offscreen frame with
  alpha 1 can still be safely parked. `lateClamp` and `recovery` identify
  subsequent fallback paths. The rail stays an outer strip in all three.
- Compare `ax.lane-busy` (local contention) with `ax.failure` and
  `axError_-25204` (a native operation did not complete). Do not infer a
  dead window from either. An empty membership result is unknown, not proof
  of another Space. A delayed placement is checked without repeating it.
- The rescue count is a count of unresolved records, not necessarily closed
  windows. A matching sibling does not replace a missing original. Delayed
  restoration, unreadable geometry or a changed journal can retain a record.

## Diagnostic Release builds and rotating JSONL logs

Version 0.1.13 (14) retains explicit local diagnostics in the optimized Release
package. `blockedSpace` means environment recovery was refused by the current
Space safety gate. The window stays minimized, preserves its original expanded
or pinned recovery intent, and uses the existing bounded retry budget. It cannot
bypass refusal through a deminimized desktop fallback. Completing Space
preparation resumes that same budget without adding a background polling clock.
The native gate exercises WindowServer with real helper windows. It reports
missing Accessibility or display conditions separately. Physical mixed-display
sleep and wake still need a Mac with the corresponding layout.

## Reconstructing a 0.1.13 operation

Use `run` and `session` to group records; `pid`, `subjectLaunch` and `window`
identify the application/window lifetime. A `presentation.command` records one
batch's `command`, `source`, `targetExpanded`, `targets` and `skipped` before any
member executes. `session.command-skipped` explains which member lacked control
or was blocked by the environment. There is no implicit retry of that command.

`session.presentation-request` records the request source and target, the input
revision before admission, and `decision`: `start`, `queued`, `satisfied`, or a
refusal such as `unavailable`, `pinned`, `stale`, `unsettled` or `invalidPhase`.
Sources distinguish shortcut, marker, merged click, Dock, show-all, hover,
automatic leave, capture, system observation and recovery. No chord or key text
is logged. A satisfied explicit request can cancel an older deferred operation
without producing another AX write.

Session snapshots include `desiredExpanded`, `requestRevision`,
`presentationOperation`, and `activeRequest` / `pendingRequest` /
`deferredRequest` (target, source, command). Input revision changes when newer
input arrives; operation identity stays stable while that write owns completion
or failure cleanup. `session.presentation-complete.completedOperation` links the
completion to its executor. `session.presentation-execution` records acceptance,
and `session.presentation-execution-dropped` explains superseded or refused
execution. `session.presentation-replay` and `session.presentation-replay-dropped`
retain the expected revision so an older callback can be distinguished from a
new operation. `session.hover-rejected` records a stale/unsettled merged dwell.

`merge.projection` records changed expanded-member sets and the visual highlight;
it never represents an implicit close command. Unchanged projections are not
logged repeatedly. `session.geometry-decision` records refresh/restore/release
selection and its reason: wake, display frame, scale, occupied window segment,
missing geometry or conservatively changed shared intervals. Pair it with
`screens.apply`, display geometry and the saved `restoreFrame` in the session row.

After an incident, record the approximate time, command scope, involved apps and
whether screens/Spaces changed, then promptly copy both local rotating logs.
This lets a report distinguish refused input, queued intent, cancelled ownership,
failed native writes and a skipped geometry repair without collecting contents.

`waitingForPersistence` means appearance is already correct but a rescue update
has not received save acknowledgement. Recovery intent and the same bounded
budget remain; this neither reports completion nor triggers visible fallback.

Recovery first reads `~/Library/Application Support/EdgeStash/rescues.json`,
using a valid `rescues.previous.json` if damaged. Ordinary settings remain in
`store.json`. Before acknowledgement, both rescue copies contain the same latest
complete set, including the newest hidden window. Settings and rescue errors
remain independent; success in one cannot conceal failure in the other. Legacy
records migrate only when no independent journal exists. Keep these local files;
do not overwrite or delete unresolved rescue records. They contain no window
titles, document contents, or screenshots.

Earlier packages did not contain complete sleep, session, and automatic-collapse
logs, so they cannot reconstruct failures from before installation.
The [v0.1.8 test release](https://github.com/aaaAlexanderaaa/edgestash/releases/tag/v0.1.8)
introduced startup logging without a separate diagnostic tool. Since 0.1.8 (9),
diagnostics and optimization are independent:

```bash
./scripts/stage-app.sh Release --diagnostics
```

This package uses Release optimization. `dist/CURRENT.txt` must report both
`configuration: Release` and `diagnostics: true`. The package's
`EdgeStashRuntimeDiagnostics` flag is written to Info.plist before signing;
terminal launch, environment variables, and development tools are unnecessary.
Ordinary `./scripts/stage-app.sh Release` disables diagnostics; Debug enables them.

Quit the running EdgeStash, then open `dist/EdgeStash.app`. Use
`dist/EdgeStash.zip` on another machine; quit the old process before opening the
extracted app. `app.start` records version, build, and configuration.

1. Stash windows normally, then turn the display off or sleep and wake as usual.
   A display-layout change is unnecessary.
2. If the problem recurs, note the approximate time and the window/rail state.
   Shortcuts can still be used normally.
3. In Finder's Go to Folder, open `~/Library/Logs/EdgeStash/` and copy or compress
   the entire directory for analysis. Copy promptly: rotation replaces older logs.

Logs are line-delimited JSON: `runtime.jsonl` and `runtime.previous.jsonl`, each
capped at 2 MiB, approximately 4 MiB total. They survive app launches. Each event
includes wall time, uptime, EdgeStash PID, and the current run ID. Directory mode
is 0700 and new files use 0600. A serial utility queue writes logs and drains on
quit; Console need not be open. Disk failure is reported once to system logging.
A missing log entry can also result from log rotation or write failure.

## Event reference

| Event | Purpose |
|---|---|
| `workspace.*` / `power.*` / `screens.*` / `display.reconfig-*` | Distinguish system sleep from display power (`kernelSleepDelta` uses kernel sleep time); record CoreGraphics display reconfiguration boundaries, unchanged-layout wake, settle, restoration plans, and retries. |
| `session.role-check-failed` / `ax.failure` | AX error and target reference; an error alone no longer means window death. |
| `session.control-wait` / `session.binding-check` / `session.control-rebound` | Unavailable reference, enumeration success/failure/completeness, exact candidate count, server ownership, previous/current process launch time, waiting, and rebinding. |
| `session.stale-ax-callback` | Rejected notification from an old binding or environment; snapshots also include binding/lifecycle generations. |
| `session.recovery-observed` / `session.recovery-unchanged` | Pre-write frame/minimized/alpha, computed versus effective Route A presentation, and healthy windows that need no placement write. |
| `session.recovery-readback` / `session.outer-park-observed` | Post-write confirmation, observed alpha and `visibleOverlap`. A clamped lip requires both a successful write and measured opacity at or below 0.01. |
| `session.minimize-confirmation` / `session.minimize-release-confirmation` / `session.seam-deminimize-confirmation` | Delayed capture confirmation, async seam deminimize confirmation (`seamRevealPending`), and settled cancellation of an unconfirmed hide. |
| `session.external-geometry` | Observed frame, minimized state and geometry decision. `ignore` prevents minimized bounds from overwriting the saved desktop location. |
| `session.seam-prepare-failed` / `session.seam-reveal-failed` | Exact preparation refusal, failure stage (`displayUnresolved`, `spaceNotReady`, `prepare:*`, `commitKeptMinimized`, `deminimizeExpired`, `finishKeptMinimized`, `alreadyDeminimizedSetFrameFailed`, `revealPlacementFailed`), readback state, and resulting availability for a named reveal. |
| `session.seam-commit-failed` / `session.seam-frame-rejected` | Commit stage, target display/Space, and expected versus observed frame. Separates deminimization failure, frame mismatch, changed destination, and failed compensation. Added in 0.1.11. |
| `session.restore-result` / `session.refresh-result` / `session.retry-result` | `succeeded`, `waitingForControl`, `waitingForPersistence`, `blockedSpace`, or `failed`; `remainingAttempts` is the remaining write budget and becomes -1 after successful queue removal. |
| `session.scatter-fallback` / `session.fallback-waits-for-control` | Visible desktop fallback or deferral until a verified binding; intent is distinct from idle appearance. |
| `session.recovery-exhausted` | Initial recovery plus three retries failed; automatic writes stop while the original target remains. Space/persistence refusal retains its existing presentation rather than forcing desktop fallback. |
| `session.shutdown` / `session.shutdown-result` / `memory.forget` | Actual release reason, visibility restoration result, and whether memory was removed. |
| `session.leave-gate` / `session.auto-collapse` | Changes in automatic-collapse guards and attempts; the 0.1-second observer does not log every tick. |
| `shortcut.*` | Idle/collapsed/expanded counts at the gesture, registration failure status, and whether an idle window was captured again. |
| `session.outer-park-fallback` / `session.outer-park-rejected` | Clamped outer-edge failure reason (`frameUnreadable`, `alphaWriteFailed`, `alphaIneffective`, `clampedBeyondTolerance`, `bledOntoNeighbor`), observed/expected frames, observed alpha, visible overlap, and whether INV-9 minimize fallback ran. |
| `ax.lane-busy` / `input.monitor-degraded` | Contended main-thread AX lane drops and event-tap fallback transitions. |
| `engine.trust-lost` / `engine.start` / `app.start` / `app.stop` | Permission suspension/recovery and app lifecycle events. |

`ax.slow` records calls longer than 0.25 seconds; it changes logging, not the AX
timeout. An identical target/operation/attribute/error is logged at most once per
five seconds. Ordinary fast successful calls are not emitted per frame. Session
snapshots include the subject PID, process launch time, window number, geometry,
pin, hide strategy, leave watcher, recovery, and binding generations. No titles,
filenames, document contents, keystrokes, or pixels are collected. There is no
networking or automatic upload. Ordinary Release neither evaluates diagnostic
snapshots nor creates the diagnostic directory.

## Repair boundaries and verification

An invalid AX reference no longer globally forgets a window. Uncertain identity
retains intent and waits; a verified replacement binds to the same session rather
than creating an idle duplicate. Death requires process death, changed ownership,
or destruction corroborated by complete successful fresh enumeration and absent
server ownership. Unavailable process metadata keeps the session pending
rather than marking it closed. Actual closure and disable still clean up memory.

Unchanged-layout wake observes healthy presentation before writing and resumes
the leave watcher for expanded unpinned windows. Failure fallback preserves the
original location, expanded/collapsed intent, and pin. Existing five-second
discovery resumes the same write budget when control returns; it cannot enable
unlimited rewrites. A real drag or recapture cancels the old target. Pre-sleep or
old-binding callbacks cannot overwrite new state.

Real permission revocation still suspends the engine. Quit/crash follows the
fresh-launch contract and does not revive membership. App-target changes still
require an Xcode Debug build, and physical macOS 27 multi-display sleep
acceptance remains open.
