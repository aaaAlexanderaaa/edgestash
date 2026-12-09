---
doc_type: contract
status: current
authority: normative
implementation: implemented
verification_status: partial
last_reconciled: 2026-11-11
---

# Recovery safety and input identity

Recovery uses the same window controls as ordinary stashing. The
[local-first limits](local-first.md) on network access, capture and permissions apply.

## Recovery storage

- A window may become invisible only after its rescue dossier has an
  acknowledged atomic local save. A failed save leaves the window visible or
  retains its previously acknowledged hidden state; it cannot commit a new hide.
- Rescue records have an independent file in the existing EdgeStash Application
  Support directory. Ordinary preference decoding cannot discard them. Both
  journal copies contain the same complete latest acknowledged set, so damage
  to one cannot discard the newest hidden member. A stale in-memory reader
  cannot overwrite rescue records it has not observed.
- A damaged preferences document is preserved before replacement. Optional
  fields and individual application profiles decode independently; an unknown
  shortcut scope uses the existing default, rather than invalidating rescues.
- An unreadable existing rescue journal with no valid recovery copy blocks new
  hides. It is never overwritten with an assumed empty list. Actual persistence
  failures are reported in the existing System settings page and local logs.
- Without Accessibility, launch can try to restore opacity, not position or
  minimized windows. Once trusted, engine startup makes one recovery pass before
  discovering live sessions. Unsettled records stay in the journal.
- Observing an enabled app does not give EdgeStash ownership of its ordinary
  windows. Quit, disable, and permission loss leave those windows alone and do
  not clear an unresolved rescue from an earlier session. For a stash the
  session does own, those exits confirm its desktop placement, opacity, and
  minimized state before dropping the record. A deliberate ordinary minimize
  or full-screen detach remains the user's choice.
- Quitting or disabling before display reconfiguration settles must not write
  positions onto a removed monitor. Keep a usable placement (including a
  just-resized expanded window); otherwise use the remaining desktop and the
  same per-window fallback slots as crash recovery.
- A retry checks both the recorded window and the window it actually matches.
  If a live stash owns the match, keep both records and leave the app hidden
  if the user hid it. An unheld sibling can still be restored.
- The original process takes precedence. If it is gone, a shape match must be
  unique across the possible relaunched copies and cannot claim a window named
  by another pending record. Do not unhide an unrelated copy to search for a
  candidate. A hidden original that omits its AX windows can be shown when
  WindowServer still confirms the recorded window number and process.
- Crash recovery chooses the current display with the largest overlap with
  the recorded display. A neighboring screen's border does not count. Placement
  and its visibility check use that same screen's current usable area; a
  removed screen's windows get separate fallback positions when room permits.
- If a recovery pass finds no displays, it can restore opacity and unminimize a
  matched window. Keep the record until that same window is visibly restored
  on a usable display.
- A relaunched app retries only its own records. If its relaunch coincides with
  a known display reconfiguration, wait for the displays to settle before
  looking up or changing its windows for recovery. EdgeStash startup and
  restored Accessibility still retry all pending apps.
- Acknowledgement protects recovery across process failure. It is not a claim
  that arbitrary storage hardware failure or sudden power loss cannot lose data.

## Capture and environment repair

- Drag, application shortcut, and temporary shortcut share the same admission
  boundary: an identified standard window, not a native full-screen or
  yellow-minimized window, with readable geometry. A temporary shortcut does
  not make dialogs or palettes eligible.
- Drag capture belongs to the window under the press and the point where the
  pointer was released. A click is not a drag; late window geometry cannot
  borrow a later pointer movement or a distant display's bezel.
- An application shortcut operates its configured managed-window scope whenever
  that application has a stash. Only when it has no stash may it capture an
  eligible ordinary window.
- An acknowledged minimize write can complete asynchronously. Capture keeps
  membership, its acknowledged rescue dossier, visible restore geometry, and
  the newest queued presentation request while readback settles. The existing
  0.5-second observation pass checks the existing 1.5-second settle bound; it
  does not repeat the write. Confirmation commits the collapse and consumes
  the queued request. Expiry retains the newest desired appearance for the
  existing control-validation and bounded recovery path; it cannot release an
  unconfirmed hide as an ordinary idle window.
- Cancelling an unconfirmed owned hide submits its inverse even when an
  immediate AX read still says not minimized. That same read cannot clear the
  rescue dossier. The existing observation pass waits through the settle bound
  before confirming release. An unresolved release retains the dossier; the
  confirmation pass cannot create an unbounded inverse-write loop. Quit or
  session removal can end observation, so persisted rescue remains necessary.
- Recovery frame and opacity writes also require observed presentation. An
  acknowledged write gets the same bounded readback wait before fallback;
  those read-only checks do not repeat writes or consume another attempt.
  Persistent mismatch still fails. In particular, opacity 1 cannot stand in
  for confirmed opacity 0. Geometry refreshes outside the screen transaction
  use the same retry owner while confirmation is pending.
- Pending recovery presentation confirmation owns the existing newest-target
  queue too. Named reveal/collapse requests wait without cancelling the accepted
  writes. Confirmation replays only the newest request after the coordinator's
  synchronous commit; a newer action, failure, release, or environment
  cancellation invalidates that replay. A stale not-minimized read during this
  wait is not a system-owned Dock reveal.
- Reopening an expanded seam window during environment repair obeys the same
  current-display ordinary-Space, minimized migration, membership confirmation,
  final recheck, and compensation gates as a named reveal. A refused destination
  leaves the window minimized with a reachable disabled signal and retains the
  original expanded/pinned recovery intent. It cannot use visible fallback to
  bypass the Space gate. Retries remain bounded by the existing coordinator.
  The same gate applies when a previously shared edge becomes exposed, including
  a collapsed window's conversion to transparent offscreen parking. Destination
  changes cancel pending preparation; same-target re-entry retains its completion.

## Input identity

- Recording a shortcut belongs to the visible field and its Settings window.
  Leaving the field's page or losing that window's focus cancels recording
  without changing the shortcut. Keys sent elsewhere are not consumed. Recording
  and clearing are separate buttons. Escape cancels; Tab can leave the field.
  A shortcut already assigned in EdgeStash keeps the previous binding and names
  its owner. Apps that are off keep their reservations, listed separately in
  Behavior so the shortcut can be cleared even after its app is removed.
  Clearing a reservation does not enable the app or erase other choices.
  A common system shortcut can be saved with a warning. Both fields
  show feedback inline until the next edit, including with Reduce Motion on.
- Shortcut fields distinguish separate keys: 1 and Keypad 1, Return and Keypad
  Enter. A shortcut handled by the key-down monitor toggles once per press.
  Holding it does not toggle again; releasing and pressing it again does.
- An outer-edge reveal completes its visible position without taking focus
  back if another app became frontmost during its slide. An unconfirmed focus
  snapshot does not cancel a named reveal's final focus attempt.
- Application activation alone does not prove Cmd-Tab or a stash-opening intent.
  Unknown activation sources leave stashes closed. Cmd-Tab requires a recent
  observed matching key gesture and Command-release commit; Escape, a different
  key, pointer activity, and expiry cancel it. A Dock or Cmd-Tab switch targets
  the activated process, even when another copy of the same app is running.
  Its all-stashed setting applies only after a complete standard-window read;
  owned reveals and unhide suppress only their own process's activation.
- First-use temporary capture uses the standard focused window from one
  discovery pass. A new AX wrapper cannot bypass an unresolved window's
  ownership. An app enabled only for that temporary window does not get
  observers for its siblings.
- A delayed focus observation must still belong to the current registered
  observer and application lifetime. Stopping control retires observers before
  restoring window visibility. A disabled app has no standing focus observer
  unless an actual temporary stash owns one.
- A Dock title is not a window identity. A title fallback must be unique; system
  deminiaturization and verified focused-window observations address their exact
  managed window. Ambiguous title matches never open an additional stash.
- The existing menu may expose an explicit command to expand all stashes.
  System Mission Control/App Exposé inputs may only be mapped when a reliable
  native observation proves that action; a Space change or an arbitrary arrow
  chord is not such proof. Unsupported system inputs must be described honestly.

## Verification and presentation

Keep AppKit-free decisions in EdgeStashLogic. Verify failure/late-callback paths
through the adapters that execute them, as well as shared policy timelines.
The existing System window, marker, merged strip, and pin carry status and
accessibility actions; these changes add no presentation production. Native
multi-display/macOS 27 acceptance remains separate from builds and simulations.

Implementation and workspace verification are recorded in
[the 2026-11-09 reliability review](../reviews/2026-11-09-reliability-fixes.md).
Owner multi-display acceptance and native input-source acceptance remain open.
The 2026-11-11 Stickies field evidence and asynchronous-write repairs are recorded
in [the incident review](../reviews/2026-11-11-minimized-window-position.md).
