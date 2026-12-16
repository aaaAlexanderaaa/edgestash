---
doc_type: contract
status: current
authority: normative
implementation: implemented
verification_status: partial
updated: 2026-12-11
---

# Behavior grammar and the expectation check

This contract lists each effect, what triggers it, and how often it may appear.

## The grammar

Every runtime **effect** the app can produce — a popup, an overlay, an alert, a
system-facing mutation — is one production:

```
Effect ::= Trigger × Guards → Action @ Cardinality   [Suppression]
```

- **Trigger** — the event or call chain that can start it (a timer tick, a
  Space change, a hotkey, a drag, a preference change).
- **Guards** — the predicates that must hold (mostly `*Policy` checks in
  `Sources/EdgeStashLogic`).
- **Action** — the observable effect (present/hide a window, post, move/minimize
  a window).
- **Cardinality** — how many times / how often it may fire: once-per-launch,
  once-per-machine, per-session, every N seconds, and so on.
- **Suppression** — the dedup/mute/quiet state that enforces the cardinality,
  and *where it lives*.

Every presentation surface must have an entry in the manifest below. The
system-mutation table records window and screen-set state transitions
separately from presentation surfaces.

## The four deviations (all are failures)

An implementation is non-conforming — and the check fails — when any of these is
true. Each one is resolved deliberately, as either a code fix or a change to the
declared expectation (update this file):

1. **Should do, does not** — a declared effect has no implementation anchor
   (removed or renamed without updating the grammar).
2. **Should not do, does** — an effect is produced that no production declares
   (a new popup/overlay/alert appears out of the grammar).
3. **Does too much** — an effect fires more often than its declared cardinality
   (for example, an alert repeating on every Space change).
4. **Does too little** — a declared effect is gated so it can never fire when it
   should.

The checker looks for missing and undeclared presentations in every row (1–2).
For `executable` rows, an additional test drives the event sequence and checks
how often the effect fires (3–4).

## The expectation check

`./scripts/check-expectations.sh` is the standing gate. It:

1. Scans `Sources/EdgeStash/**` for every user-facing presentation primitive
   (`orderFront`, `orderFrontRegardless`, `makeKeyAndOrderFront`, `EdgeAlert.run`,
   `runModal`, popover `show(relativeTo:)`, and `begin` or `beginSheetModal` on a locally constructed
   `NSSavePanel`) and requires each call site's enclosing `file:symbol` to be
   a declared anchor in the manifest — catching deviation classes 1 and 2.
2. Matches the raw values of `PresentationSurfaceID` to manifest effect IDs.
   Labs use the one `PresentationHost.present(intent:)` anchor for panels and
   popovers. A reserved surface ID does not register or activate a feature.
3. Validates each row's verification status and confirms that every
   `executable=FILE#MARKER` test anchor exists.
4. Runs `swift run EdgeStashLogicTests`, which runs the marked cardinality
   tests — catching deviation classes 3 and 4 for covered behavior whose
   decision logic lives in `EdgeStashLogic`.

Review on-screen appearance and motion on a Mac. Before committing, run
the following check on macOS or Linux:

```bash
./scripts/check-expectations.sh
```

## Extending the grammar

When you add or change a user-facing effect: add or edit its production in the
manifest. For a cardinality-bearing effect, move the decision into a headless
coordinator/policy, add timeline tests, and replace `structural-only` with an
`executable=FILE#MARKER` anchor.

Open Diagnostics in Labs and enable Performance Recorder to show its settings
and menu actions. Turning off the recorder or its parent removes idle
controls. A local recording already underway keeps its Stop and Save action
in Labs and the menu until it finishes.

Performance recording opens a save panel only when the user asks to export a
readable report. One export panel may be open at a time. The recorder alerts
on launch failure, an unavailable report after a save request or failed run,
or an export write failure.

Failure Diagnostics stays active under Diagnostics in Labs once the parent is
enabled. The in-memory failure ring buffer runs silently without disk writes
even when Labs Diagnostics is collapsed. Exporting a Failure Report opens one
save panel on demand and alerts only if writing the chosen report file fails.
Timed local file logging is opt-in and auto-expires after 15 minutes.

Spring Portal draws its cue on the existing marker or merged segment. Only
an eligible native drag over the original glass hit area starts dwell; the
widened cue paints directly on that existing surface. The rail checks advertised drag
types, never reads the payload, and never accepts the drop. Menu Bar Center
builds its rows only when the status menu opens and revokes them on close;
it does not create another panel.

## Screen-set system mutations

The 2026-11-09 [recovery/input contract](reliability-and-input-sources.md)
adds acknowledged independent rescue storage before new hides. An expanded
seam recovery migrates while minimized and uses the same ordered commit and
compensation executor as a named reveal. Space refusal consumes the existing
bounded attempt budget but retains a minimized disabled beacon and the original
expanded/pinned intent; it does not use desktop fallback to bypass refusal.
Its asynchronous preparation resumes the existing retry owner and creates no
new polling timer. Shared failure injection is in `Tests/ReliabilityTests.swift`;
actual storage rejection and native accessibility actions are checked by
`scripts/check-native-adapters.sh`.

The explicit menu expand-all action uses the existing stash-marker production.
System overview input is not inferred from Control-arrow or Space changes.
Persistence failure text lives inside the existing Settings window. Marker,
pin and merged-segment accessibility actions invoke their existing actions;
no new presentation anchor or popup is introduced.

The screen-set contract also declares the non-presentation effects below.
These rules are exercised by headless policy suites and injected adapter replays
(`Tests/ScreenSetMemoryTests.swift` and `Tests/StateMachineBoundaryTests.swift`);
native AX timing and on-screen behavior are verified separately on macOS.

| Effect | Trigger and guards | Action and cardinality | Suppression / owner |
|---|---|---|---|
| screen-set placement | settled complete display observation, including display-only wake even with an identical layout; verified window control, awake and a usable display exists | `ScreenSetCoordinator.apply` restores each target member, releases extras, inspects retained members and skips placement writes when appearance already matches; one initial attempt plus at most three retries at 1/2/4s for failed targets, with an on-desktop fallback after a failed write | `ScreenSetMemoryCoordinator` returns complete target sets and explicit wake repairs every connected retained member; `ScreenSetPowerState` distinguishes display power from real sleep; `ScreenSetRestorationRetry` bounds retries and replaces stale destinations; synchronous writes stay under `isApplying`; old binding/lifecycle callbacks are rejected; unavailable control waits on existing discovery without spending or rearming the write budget; fallback retains original appearance, pin and geometry; a successful expanded unpinned refresh restarts the leave watcher with a fresh dwell |
| screen-set memory update | deliberate changed window membership/display/edge; observation settled and not mirrored | update that window in the selected memory; an unchanged reveal/pin/collapse writes no configuration | `ScreenSetMemoryCoordinator.recording` compares the window's placement; environment transitions never snapshot their result |
| screen-set memory removal | drag out of stash or its visible recovery fallback, or confirmed window death/app termination/app disable | drag removes from current set; death/disable removes from every set | `ScreenSetMemoryCoordinator.forgetting`; reflow, scale, projection and AX transport errors are not removal triggers |

Duplicate observations of an unchanged selected memory retain each failed
target's budget; successful targets are removed from the retry queue. A quiet
increment skips unaffected placements while resuming any paused leave watcher.
`Tests/WindowRecoveryTests.swift` adds shared-policy timelines for transport
failure, exact identity, stale notifications, read-only healthy wake, retained
pin/geometry, and a write budget that discovery cannot reset. Invalid AX and
missing metadata alone cannot remove memory; positive fresh same-window
identity can replace the reference. A pending fallback dragged or recaptured
by the user cancels its old automatic target. New screen-set decisions cancel
superseded recovery targets. Control-unavailable visible fallback writes wait
for a verified binding. Fresh process hydration preserves screen-set keys but
clears their window memberships.

Minimized AX bounds cannot authorize a placement or saved-size update, including
after the environment has settled. Unreadable minimize state waits for verified
control; invalid bounds cannot authorize frame writes. The shared geometry
decision and memory consequences are exercised by `Tests/WindowRecoveryTests.swift`
(`window_recovery minimized coordinates cannot replace saved placement`). The
seam commit reports the failed gate to existing local diagnostics while keeping
its original confirmation and compensation order. Ordering is tested in
`Tests/ReliabilityTests.swift` (`seam_reveal failure diagnostics preserve
transaction ordering`).

Acknowledged capture minimizes and recovery presentation writes use the existing
0.5-second observation pass to confirm actual state within the existing
1.5-second settle bound. Pending capture retains membership and the newest named
request. Expiry keeps visibility debt and recovery intent. Cancelling an
unconfirmed minimize cannot clear rescue on the same immediate false read.
Read-only recovery checks do not spend write attempts or replace rebased geometry;
persistent mismatch still uses the declared fallback and retry budget. The
fallback allocator retains per-window origins across independently due batches.
`Tests/WindowRecoveryTests.swift` covers delayed acknowledgement, bounded opacity
confirmation, inverse-write settle, and distinct fallback origins.

Recovery presentation confirmation also owns the existing newest-target queue.
Named requests cannot cancel an acknowledged write or mistake its stale
not-minimized read for a Dock reveal. Successful confirmation defers the newest
request until the synchronous coordinator commit has ended. Revision ownership
rejects superseded callbacks; expiry and environment/release cancellation clear
the queue and busy gate. `scripts/check-session-recovery.py` exercises the live
session methods with injected AX, UI, clock and main-queue boundaries.

For 0.1.12 the [presentation ownership contract](presentation-ownership.md)
defines a single admission point for explicit and passive presentation requests.
The coordinator retains deferred intent through main-queue handoff, and separates
input revision from native operation identity. Explicit no-ops invalidate older
replay; passive hover/leave cannot replace outstanding work. The engine freezes
batch scope and direction from controllable members; unavailable members are
logged and skipped. Merge reconciliation projects multiple expanded members
without emitting any collapse. Only an actual input can request a change.

`Tests/InteractionContinuityTests.swift` exercises toggle parity across every
handoff split for one through eight toggles, admission priority, operation
ownership and partial batch scope. `scripts/check-session-recovery.py` also
executes the current engine command methods and the complete merge coordinator
with injected native, clock, and UI boundaries. It covers completion order,
cross-app and show-all scope, merged hover versus newer commands, reentrant
admission, native refusal, pin protection and stale animation completion.

`Tests/ScreenSetMemoryTests.swift` and the live coordinator replay additionally
check partial-edge reflow/increment, unchanged sibling segments, reverse changes
and duplicate observations. Refresh reasons derive from saved window geometry,
never minimized AX bounds. The existing bounded local diagnostic writer records
request admission, replay/operation ownership, skipped batch members and geometry
decisions.

Session completion requires physical confirmation of final AX placement.
The first material fade sample is read back. A reveal must be transparent
before near-edge repositioning. If the opacity call succeeds but does not
take effect, use Slide on the same clock, with the same endpoints, instead
of jumping an opaque window or repeating ineffective fade calls. The existing
animator executes at most one active plan, using the existing 90Hz tick
ceiling; a supported Fade omits intermediate AX movement.
Reduced Motion uses immediate placement. Preparation/finalization failure
short-circuits to the session's existing recovery. This system mutation is
per accepted expand/collapse intent, with latest-intent queueing unchanged.
`Tests/AppearancePresentationTests.swift` (`appearance presentation invariants`)
exercises plans and injected write rejection.
The first outer park, a delayed move and a screen-set repair check actual
AX and WindowServer geometry. A visible clamp needs observed alpha at or
below 0.01 within the 48pt bound, otherwise use the permitted minimize
fallback or release visibly. The physical rail type does not change with
this transport. Only shared segments participate in the approach band;
mouse-up cannot start a second direct dwell on a seam. A disabled minimized
outer strip remains independent of the merged hover target.
Rescue completion also requires opacity and deminimization success; idle phase
or on-desktop geometry alone cannot clear a dossier. A seam reveal checks the
current destination before deminimization and after its frame write. Its existing
poll may re-enable a transiently unavailable beacon when availability changes;
the limitation explanation remains caller-gated and once-per-machine.

## Background observations and unchanged overlays

The existing 0.5-second minimize poll shares one Space-availability observation
per owning display within its synchronous pass. Each window still receives its
own AX minimized-state check. No observation survives into the next poll;
reveal preparation and both final destination checks read the transport directly.
`SeamSpaceObservationBatch` is used by the live poll and its per-pass query
bounds execute in `Tests/BackgroundObservationTests.swift`
(`background_observation per-pass query bounds`).

The same pass advances pending park, reveal, compensation and restore
readbacks. Re-entering a wait does not resend the write or reset its
deadline. A stored rescue is not a restore command for a same-shaped
sibling in a still-running process. No screen or key content is sampled.

A settled Space rebuild reads at most one on-screen metadata list, lazily.
Collapsed seam beacons do not need that list; their visibility is independent
of the minimized window's Space. Transparent slide windows still count as
on-screen metadata for Space visibility, but never as pointer targets.

Packing windows into the same rail never brings EdgeStash forward or interrupts
the current app with a dialog.

An unchanged visible marker or merged strip does not repaint, restart a fade,
or order its panel forward on reconciliation. A hidden panel is presented
again when requested, including reversal of an unfinished marker dismissal.
Pin polling also skips unchanged paint, frame, opacity, and hidden-panel writes.

## Manifest (machine-readable)

Interaction timing is exercised by the shared policies in
`Tests/InteractionContinuityTests.swift` (`stash_interaction dwell and
cancellation invariants`, `focus_return operation ownership invariants`,
`pointer_sibling visible ownership invariants`, `stash_presentation latest
target invariants`, `marker_mouse_up preserves explicit target invariants`, and
`merge_reveal named entry point invariants`).

The `merge_strip` production includes a narrow interactive rail and its
mouse-transparent label panel, both presented by the same `present` anchor.
A target change refreshes labels immediately without restarting dwell.

The checker parses the pipe-separated rows between the markers below. Columns:
`effect_id | kind | anchor_file | anchor_symbol | cardinality | suppression | trigger | verification`.

`verification` is either `structural-only` or
`executable=relative/test/file#stable marker text`. The checker verifies the
file and marker before it runs the headless suite.

<!-- BEGIN grammar-manifest -->
```text
seam_limitation_explanation | popup | Sources/EdgeStash/Overlay/StashMarkerWindow.swift | showDisabledExplanation | once-per-machine | Preferences.advisedSeamRevealLimitation | click a disabled seam beacon | structural-only
rescue_needs_accessibility_alert | alert | Sources/EdgeStash/AppDelegate.swift | notifyPendingRescueNeedsAccessibility | once-per-launch | pending-dossier presence | launch with pending rescue and no Accessibility trust | structural-only
modal_alert_engine | alert | Sources/EdgeStash/AppDelegate.swift | run | on-demand | caller-gated | EdgeAlert.run callers | structural-only
performance_recording_error | alert | Sources/EdgeStash/PerformanceRecordingController.swift | showError | per-failed-request-or-run | caller-gated | recorder launch failure, unavailable report after save request or failed run, or export write failure | structural-only
performance_report_save | window | Sources/EdgeStash/PerformanceRecordingController.swift | export | on-demand | choosingFile and readable report | user requests export of the finished or last report | structural-only
failure_report_error | alert | Sources/EdgeStash/FailureDiagnosticsController.swift | showError | per-failed-export | caller-gated | failure diagnostic report export write failure | structural-only
failure_report_save | window | Sources/EdgeStash/FailureDiagnosticsController.swift | export | on-demand | choosingFile | user requests export of the failure diagnostic report | structural-only
settings_window | window | Sources/EdgeStash/AppDelegate.swift | showSettings | on-demand | one Settings window | menu, app reopen, or launch without trust | structural-only
settings_halo_preview | overlay | Sources/EdgeStash/Overlay/EdgeHaloWindow.swift | show | per-space-preview | HaloPreviewPolicy and settings visibility | Displays tab edge selection | structural-only
slide_sheen | overlay | Sources/EdgeStash/Overlay/StashEffectOverlay.swift | present | per-animation | StashMotionPolicy.shouldEmitVisualEffects | exposed-edge collapse or expand | structural-only
stash_marker | overlay | Sources/EdgeStash/Overlay/StashMarkerWindow.swift | present | per-session | markerSuppressed and markerHiddenForSpace | session collapse or marker refresh | structural-only
merge_strip | overlay | Sources/EdgeStash/Overlay/StashMergeStrip.swift | present | per-group | Preferences.mergesStrips and MergeGroupPolicy | merge reconcile | structural-only
pin_control | overlay | Sources/EdgeStash/Overlay/StashPinWindow.swift | surface | hover-polled | PinControlPolicy.shouldShowControl | 0.1s leave timer while expanded | structural-only
color_tint_picker | popup | Sources/EdgeStash/Settings/Controls/ColorMenus.swift | present | on-demand | user-invoked | settings custom color selection | structural-only
lab_inset_pocket | overlay | Sources/EdgeStash/Features/PresentationHost.swift | present | one active pocket | Inset Pocket drag owner and presentation token | Shift-drag a window toward any connected display's enabled edge (immediately previewing the 8–52pt pocket on the current display), or arm the same pocket with a recognized Shake Pocket gesture; releasing inside the highlighted pocket stashes | structural-only
lab_hover_roster | overlay | Sources/EdgeStash/Features/PresentationHost.swift | present | one active roster or inline rename field | Hover Roster target, dismissal grace and token | 100ms dwell in Roster First or a right-click on the rail; dismiss after leaving rail and card, on outside click, Space change or disable; Escape first cancels active rename | structural-only
lab_quick_recall_hud | overlay | Sources/EdgeStash/Features/PresentationHost.swift | present | one active HUD | Quick Recall HUD generation and token | invoke its configured shortcut; dismiss on toggle, Escape, outside click, Space change or disable | structural-only
lab_deck_suggestion | overlay | Sources/EdgeStash/Features/PresentationHost.swift | present | one active suggestion | Spatial Decks topology, deck identity and token | new settled display setup matches an actionable saved deck; only explicit Apply moves windows; Dismiss, timeout, another display change or disable revokes the offer | structural-only
```
<!-- END grammar-manifest -->

## Change log

- **2026-12-11 — Failure Diagnostics surface:** added `failure_report_save` and
  `failure_report_error` anchored in `FailureDiagnosticsController.swift` for
  on-demand Markdown failure report export and export-error alerts under
  Labs → Diagnostics.

- **2026-11-09 — English project and replay integration:** the owner requested
  English throughout the application, project text, and release notes, except
  `README_cn.md`. The language selector is removed and old settings still decode.
  The expectation check verifies the project language and copy identifiers.
  Coordinator replay now handles Space/persistence refusal and failed-capture
  visibility debt, retaining the bounded retry and no-scatter rules. It also runs
  in CI.

- **2026-10-22 — window identity across wake:** implemented the accepted
  transport/identity distinction, exact reference replacement, retained
  fallback intent and bounded control waits. Healthy wake avoids placement
  writes. Explicit diagnostic Release logging stays local. Physical macOS 27
  wake testing remains open.

- **2026-10-21 — unchanged-layout wake repair:** made the already-declared
  display-only/system wake reconciliation explicit for equal geometry. The
  shared coordinator's `screen_set unchanged-layout wake repairs presentation`
  timeline covers retained, missing, restored, and later duplicate members.
  Periodic AX discovery pauses while sleep/wake enumeration is quiet. Debug
  diagnostic writes are local and bounded. Live sleep/wake verification remains open.

- **2026-10-16 — accepted appearance target:** per-app materials and three
  exposed-edge presentation plans use the existing marker, merge, pin, sheen,
  and animator. Settings preview is local drawing in the existing window.
  Nudge/Fade require checked opacity writes and final placement before the
  existing session commit; seam minimization, queued intent, and recovery retain
  their contracts. See `docs/design/appearance-and-settings.md`. Native owner
  review remains open.

- **2026-10-14 — background WindowServer load:** the owner reports persistent
  desktop stutter after stashing on macOS 27. Shared display observations,
  one metadata list per Space rebuild, and unchanged-overlay guards remove
  redundant reads, redraws, fades, and ordering. Poll intervals, reveal commit
  validation, hide strategy, and visible chrome remain the accepted behavior.
  Query bounds are covered by unit tests; macOS 27 profiling and owner desktop
  review remain open.
  The expectation check and CLT Debug/Release builds passed. A disposable
  native probe on macOS 15.7.9 repeated each unchanged marker, merged strip
  (with and without labels), shown pin, and hidden pin update 500 times:
  zero `setFrame`, alpha, ordering, or redraw requests were observed in those
  loops. Marker dismissal reversal, hidden-strip re-presentation, and native
  frame-drift repair also passed. Xcode Debug build and macOS 27 profiling
  remain open.

- **2026-09-30 — continuity tests:** added the shared interaction timeline
  tests above and clarified the two panels of the merge surface.

- **2026-09-23 — state boundary tests:** added failure/duplicate-event tests
  for rescue completion, process and window lifetime, bounded retries, quiet
  increments, and the live user/system geometry decision. Removed unused
  superseded topology-release/geometry policies and their obsolete tests.
  Native notification ordering remains a live verification item.

- **2026-09-22 — failed restoration retries:** updated the declared system
  mutation cardinality from a single attempt to one plus three bounded retries.
  This implements the owner's repeated display/power restoration repair;
  successful siblings are not retried. The shared retry and power-state types
  are covered by timeline tests in `ScreenSetMemoryTests.swift`.

- **2026-09-10 — screen-set round trips:** declared AX placement and memory
  effects separately from the presentation-only scanner. Their membership and
  memory invariants now run in the logic suite through the coordinator used by
  the live app; multi-display AX and owner review remain open.

- **2026-09-03 — portable gate and explicit coverage:** the structural scanner
  now preserves its regular expression under both BSD awk and GNU awk, validates
  manifest shape and uniqueness, and checks explicit test markers. The manifest
  distinguishes rows with automated cardinality tests (`executable=...`) from
  rows with anchor checks only (`structural-only`).
