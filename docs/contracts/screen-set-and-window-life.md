---
doc_type: contract
status: target
authority: normative
implementation: implemented
verification_status: partial
last_reconciled: 2026-11-22
supersedes_clauses_of: docs/contracts/edgestash.md
---

# Screen sets and the life of a stashed window

The [presentation ownership contract](presentation-ownership.md) clarifies
batch commands with unavailable members, deferred input, merge projection and
window-segment geometry refresh for 0.1.12.

The owner-accepted 2026-11-09 [recovery and input contract](reliability-and-input-sources.md)
clarifies shortcut precedence and limits automatic system show-all detection.
The explicit EdgeStash menu command is supported; arbitrary Control-arrow
chords and Space changes are not treated as proof of Mission Control.

## Purpose

Lock how a stashed window lives through ordinary Mac use: switching
apps, mixed on-desktop and stashed windows of the same app, sleep,
restart, and changing which displays are connected.

This target supersedes the first-version rules that treated a display
topology change as “release the stash and write the old frame back”,
and that treated a Dock app-icon click as a stash reveal. Hide
strategy (INV-6), display-anchored seam reveal (INV-9), and repeatable
seam lifecycle (INV-10) stay. Chrome stays in
`docs/design/glass-signal-and-repeatable-seam.md`.

## Product vocabulary

These words are the only ones this contract uses for the new model.
Do not invent others in later docs.

| Term | Meaning |
|---|---|
| **standard window** | An Accessibility standard window (document, Terminal, browser). Dialogs, settings panels, and floating palettes are not candidates. |
| **screen set** | The connected display identities plus their **relative** arrangement. A global origin shift that leaves who-is-left-of-whom unchanged is the same screen set. |
| **configured screen set** | EdgeStash has a remembered stash placement for that exact screen set: at least one standard window was stashed while that set was current, and that memory was not explicitly removed. |
| **stash placement** | Which standard windows were stashed on which display’s which edge in that screen set. |
| **on-desktop** | The window’s frame sits on an existing display’s desktop. Covered by another window still counts as on-desktop. |
| **stashed** | EdgeStash is managing the window on a display edge. Collapsed, temporarily open on the edge, and pinned are appearances of stashed, not other states. |
| **leave stash** | The window becomes an ordinary on-desktop window. It is no longer stashed. |
| **displaced** | The window left stash onto remaining displays because its owning display vanished and the remaining screen set is not configured. EdgeStash remembers the original edge so the window can return there when that display returns. |
| **scatter** | When two or more windows become on-desktop in one event, each receives a distinct origin. Stacking at one point is forbidden. |

A seam stash’s product location is **that display’s edge**, not the Dock.
The yellow traffic-light minimize is the Dock. The two stay distinct.

## Raw layer

The owner quotations below are English translations of the original Chinese.

### raw[1] — 2026-09-01

> I have three windows stashed on different edges of three displays. I unplug the displays for a meeting and adjust the layout while away. When I reconnect the same three displays, the layout becomes disordered. Before another meeting I have just configured everything again, but unplugging the displays disrupts it again.

> After I unplug displays, a window hidden at an edge does not return to the center when the current screen layout has no placement for it.

Context: three displays, three stashed windows; unplug for a meeting;
rearrange on the laptop; plug the three back; then unplug again. Both
placements were destroyed. A window whose owning display is gone stayed
at stale coordinates instead of becoming usable on a remaining display.

### raw[2] — 2026-09-01

> Terminal has five windows: two stashed and three on the desktop, possibly covered by other apps. Clicking Terminal also opens the stashed windows. I only want the three windows already on the desktop brought forward, without opening the other two.

Context: clicking the app (Dock) must raise on-desktop windows and must
not open stashed siblings.

### raw[3] — 2026-09-01

> This shows that the design and investigation did not account for ordinary user scenarios.

Context: display-set changes and app activation are normal use, not
edge cases. Acceptance is everyday desktop life, not only the capture →
reveal cycle.

### raw[4] — 2026-09-02

Owner choices while defining windows, operations, and screen sets
(plain-language options; not implementation):

- Only standard windows can be stashed.
- Three-display and laptop-only are two screen sets. Returning to a
  set restores that set’s stash placement.
- A vanished display’s windows first become usable on remaining
  displays; when the original set returns they go back to the original
  edges.
- Adding a display without changing the relative arrangement of the
  displays already present is an increment: the new display is empty
  and existing windows are not touched. Removing that added display
  affects only windows on it.
- Going from three displays to two, the other two unmoved: if the
  two-display set is already configured, switch to it; if not, the
  missing display’s windows leave stash, scatter on the remaining two,
  and return to the original edges when the third display returns.
  Stashes on the remaining displays stay.
- Rearranging displays in System Settings cancels that screen set’s
  configuration. Every stashed window leaves stash and scatters on the
  desktop.
- Mirroring is the same cancel.
- Resolution or scale change alone keeps each stash on the same
  display and the same side.
- Sleep, including closing the lid to sleep while externals stay
  connected, does not move or open stashes. Wake, lid open or still
  closed, keeps the pre-sleep placement.
- Closing or opening the lid while remaining awake is the same class
  as unplugging or replugging one display.
- Restart, quit, and crash do not restore stash membership.
- Dock app icon when some windows are on-desktop: raise those; do not
  open stashed windows.
- Dock app icon when every window of that app is stashed: a per-app
  setting; default is bring the app forward and leave stashes closed.
- System “show all windows”: stashed windows count, and they all open.
- The app’s stash shortcut addresses every stashed window of that app.
- Clicking that window’s own Dock thumbnail opens that one stash.
- Cmd-` skips stashed windows.
- Cmd-H leaves stashes closed; showing the app again does not open them.
- Yellow minimize and stash are different. Yellow follows the system
  when the person clicks the app; stashes follow this contract.
- Drag back to the desktop, close the window, or turn off that app’s
  stash switch: the window is no longer stashed. Moving it to the
  other edge is still stashed.
- System-menu move to another still-connected display: still stashed,
  same side of the destination display.
- Full-screening a window that is temporarily open on an edge: leave
  stash; it becomes an ordinary full-screen window.
- Pinned windows follow the same screen-set and activation rules as
  other stashed windows.
- Whenever many windows become on-desktop in one event, scatter them.

## Translated layer

### Outcomes

- **O1 — Screen-set memory.** Each configured screen set keeps its own
  stash placement. Returning to a configured set restores that
  placement. The product does not remember ordinary on-desktop stacking
  of unstashed windows.
  - from: raw[1], raw[4]
- **O2 — Usable when the current set cannot host the edge.** A window
  whose owning display is gone does not stay at stale coordinates. It
  becomes an on-desktop window on a remaining display, scattered if
  several move at once, until a later rule returns it to an edge.
  - from: raw[1], raw[4]
- **O3 — Increment is quiet.** Adding a display that does not change
  the relative arrangement of the displays already present does not
  move existing windows or stashes. The new display starts empty.
  - from: raw[4]
- **O4 — Clicking the app is not opening a stash.** On-desktop windows
  of that app, including covered ones, come forward. Stashed windows
  stay stashed unless a rule below names them.
  - from: raw[2], raw[4]
- **O5 — Everyday desktop life is in scope.** Sleep, lid, plug, unplug,
  meeting-room projection, Cmd-Tab, Dock, Mission Control, and mixed
  on-desktop/stashed windows of one app are acceptance scenes, not
  afterthoughts.
  - from: raw[3]

### What a window is

A live window is exactly one value from each layer. The layers do not
overlap.

**Kind.** Standard window (stash candidate), other app window (not a
candidate), or not an app window (system UI, EdgeStash rails).

**Identity.** Each standard window is distinct. After close, quit,
crash, or restart, a later window is a new identity and does not
inherit stash membership.

**Location.** Exactly one of: on-desktop on an existing display; left
or right edge of an existing display; in the Dock because the person
used yellow minimize; not on any existing display (owning display gone
and not yet settled, or the window is closed).

**State.** Exactly one of: unstashed, or stashed. Covered-by-another-
window is z-order, not a state. Full screen, application hide, and
yellow minimize remain system states and stay distinct from stashed.

### What an operation is

An operation changes exactly one of those layers, or the environment
around an unchanged window.

| Family | Operations |
|---|---|
| Birth or death | New window; close; quit app; crash; restart the Mac |
| Move | Drag on the desktop; move to another display; move to another Space; snap to an edge; drag back from an edge; move to the other edge |
| System state | Yellow minimize; hide application; full screen; zoom |
| Stash state | Capture; open; pin; turn off that app’s stash switch |
| Front | Click this window; click the app (Dock or Cmd-Tab); show all windows; click that window’s thumbnail; stash shortcut |
| Environment | Plug or unplug; System Settings arrangement; sleep; restart; resolution or scale; projection or mirror; lid while awake |

### Screen-set events

Classify a display change as exactly one event. Relative arrangement
is who-is-left-of-whom, not the global origin. The 2026-09-10 rules below
supersede raw[4]'s former cancellation on rearrangement and mirroring.

| Event | When | Windows |
|---|---|---|
| `sleep` | System sleep, including lid-close-to-sleep while externals stay connected. Brief topology blips during sleep and wake are this event, not unplug. | No stash opens while asleep. Wake first waits for enumeration. If only the built-in display remains absent, keep the pre-sleep placement. If external displays are still absent after the bounded grace, apply `drop-*` so their windows become usable; retain the departed memory. |
| `increment` | One or more displays appear, and the relative arrangement of the displays that were already present is unchanged. | Existing stashes and on-desktop windows stay. The new display is empty. |
| `drop-configured` | One or more displays disappear, and the remaining connected set plus arrangement is already a configured screen set. | Switch to that remaining set’s stash placement. Keep the departed set’s placement so it can return. |
| `drop-unconfigured` | One or more displays disappear, the remaining relative arrangement is unchanged, and the remaining set is not configured. | Stashes on remaining displays stay. Windows whose owning display is gone leave stash, scatter on remaining displays, and are displaced until those displays return, at which they go back to the original edges. |
| `return-configured` | Connected displays again match a configured screen set (including the set left by `drop-configured`). | Restore that set’s stash placement. Displaced windows that belong to this set return to their edges. |
| `reflow` | The same displays change arrangement, including a temporary system reflow or a System Settings arrangement. | Keep each stash on its display and side; refresh actual geometry on both the outward and return changes. Display notifications and a foreground Settings app do not authorize forgetting memory. |
| `projection` | Mirroring turns on or off. | Preserve ordinary screen-set memories. While mirrored, keep stashes on available displays and scatter those whose display is absent. The mirrored desktop does not read or overwrite a laptop-only configuration even if its visible display IDs match. Ending mirroring restores the matching ordinary configuration, or displaced placements if none exists. |
| `scale` | Resolution or scale changes; the screen set is otherwise the same. | Each stash stays on the same display and the same side. |
| `fresh` | The Mac restarts, or the subject app quits or crashes. | Do not restore stash membership. If a window would be off an existing display, scatter it on an existing display. |
| `lid-awake` | Lid closes or opens while the Mac stays awake. | Same class as `drop-*` / `increment` / `return-configured` for the built-in display. |

Pinned windows follow the same row as other stashed windows.

Lid-close-to-sleep is `sleep`, not `lid-awake`.

### Who may open a stash

| Action | Object | Opens a stash? |
|---|---|---|
| Hover or click the outer rail or seam beacon, or dwell in the seam approach band | That stashed window | Yes, that one |
| The app’s stash shortcut | Every stashed window of that app | Yes, all of that app’s stashes |
| Dock app icon or Cmd-Tab, and the app has at least one on-desktop window | The app’s on-desktop windows | No |
| Dock app icon or Cmd-Tab, and every window of that app is stashed | The app | No by default. Per-app setting may choose: still no; open the most recent stash; open stashes on the display the pointer is on; open all. Default is still no. |
| Click an on-desktop window of that app | That window | No |
| Click that window’s own Dock thumbnail | That window | Yes, that one |
| EdgeStash “Expand All Stashed Windows” menu command | Every managed application | Yes, every stash opens through its normal safe reveal path |
| System Mission Control / App Exposé, including gestures, hot corners, hardware keys and Dock show-all | System-owned overview | Automatic expansion is not guaranteed: no verified observation currently maps these inputs. Use EdgeStash's explicit command. |
| Cmd-` | On-desktop windows of that app | No. Stashed windows are not stops |
| Cmd-H, then show the app again | The application | No |
| Yellow minimize or its Dock restore | That yellow-minimized window | Follows the system. Does not open stashes |
| File drop on the Dock icon, or a notification for that app | The app or that file | No |

An EdgeStash-controlled open of a seam stash still follows INV-9. A
Dock app-icon click that does not open a stash must not run a seam
reveal transaction and must not activate the app a second time.

The application shortcut uses its configured all-managed/recent-window scope
when a stash exists; it captures an eligible ordinary window only when there
is no managed window. The most recent stash is updated by a successful capture or reveal and by
focused-window use of an expanded stash, including marker, merged strip,
and that window's Dock-thumbnail reveal. A failed capture does not change it.

### How a window stops being stashed

The window is no longer stashed when the person drags it back onto the
desktop, closes it, or turns off that app’s stash switch.

Moving it to the other edge of the same display, or to the same side of
another still-connected display through the system menu, stays stashed.

Full-screening a window that is temporarily open on an edge leaves
stash. Exiting full screen does not put it back on the edge.

## Normative invariants

- **INV-L1 — one window, one membership.** Stash membership is per
  standard window, not per application.
- **INV-L2 — two values only.** Product location gained “this display’s
  left or right edge”. Product state gained “stashed”. They do not
  replace on-desktop, yellow-minimize, hide, or full screen.
- **INV-L3 — do not hand over an unnamed stash.** Opening a stash
  requires an action in the table above that says yes. Clicking the
  app is not that action unless a per-app all-stashed setting says so,
  or the person used show-all, a thumbnail, a rail, a beacon, or the
  stash shortcut.
- **INV-L4 — do not keep a stale off-set frame.** A window must not
  remain at coordinates that belong to a display that is not
  connected, except during `sleep`.
- **INV-L5 — screen sets are distinct.** A configured three-display set
  and a configured laptop-only set are two memories. Returning to
  either restores that memory. They are not one placement scaled down.
- **INV-L6 — increment does not rewrite the present.** An `increment`
  event does not move, open, or leave existing stashes.
- **INV-L7 — environment is not permission to forget.** Reflow, scale,
  projection, and wake never delete a configured memory. Dragging a window
  out of stash removes its placement in the current memory only. Window
  destruction, app termination, and disabling that app remove its placements
  from every memory. An intentionally emptied configuration remains a valid
  empty target; returning to it must not import stashes from another set.
- **INV-L8 — scatter.** Any event that puts two or more windows
  on-desktop at once assigns distinct origins.
- **INV-L9 — fresh day.** Restart, quit, and crash do not restore
  stash membership. They may still place a window onto an existing
  display so it is not lost off-screen.
- **INV-L10 — sleep is not unplug.** `sleep` is not classified as
  `drop-*` or `fresh` while the Mac is asleep. A settled wake with genuinely
  absent external displays may subsequently become `drop-*`.

## Required behaviors

- Owner accepted the 2026-10-22 sleep/wake recovery implementation: an invalid
  AX reference is not window death. Rebind only a unique fresh standard-window
  reference with the same process launch identity, exact window number, and
  confirmed WindowServer owner. Destruction is confirmed by process death,
  changed ownership, or a destruction notification corroborated by successful
  complete fresh enumeration and absent server ownership. Unavailable process
  metadata is not a changed launch identity; missing workspace membership needs
  independent process-exit evidence. Missing/failed observations
  alone retain intent. Old binding and pre-environment callbacks cannot end a
  newer binding. No title/geometry matching or cross-launch membership reuse.
- Same-layout wake inspects each retained window before rewriting it. A matching
  hidden/minimized/expanded presentation needs no placement write; an expanded
  unpinned member still resumes its leave watcher. During recovery, unsolicited
  geometry cannot be interpreted as a user detach without gesture evidence.
- Visibility fallback and restoration intent are separate: preserve the target
  display/edge, expanded/collapsed appearance, pin, and original geometry across
  a failed environment write. A visible fallback is idle, not falsely collapsed.
  Keep its rescue record until the window reads back unminimized, opaque, and
  reachable on a current display. A landing on a vanished display stays
  pending for the next settled display set; a rejected write to a valid landing
  keeps the rescue record without starting another write. The user’s own
  yellow-button minimize is not a promise of visibility.
  Waiting for a verified control binding uses the existing discovery pass and
  spends no write attempts. Becoming controllable resumes the same initial plus
  three 1/2/4-second write budget; it cannot reset an exhausted budget. A drag of
  the fallback, deliberate recapture, death, disable, or quit cancels the target.
- Persist stash placement per configured screen set, locally, in the
  existing preferences document family. Do not add network or capture
  APIs.
- Persist the per-app setting for “Dock / Cmd-Tab when every window is
  stashed”, defaulting to leave stashes closed.
- After `return-configured`, stashes sit on the remembered display
  edges. Presentation (slide versus minimize) is decided from the
  **current** adjacency, with one Route A stability optimization: an
  already-minimized collapsed seam stash whose edge becomes exposed during
  hotplug remains minimized lazily until its next reveal and re-collapse.
- Unplugging and replugging displays in any order — including through
  unconfigured intermediate sets after `drop-configured` — preserves each
  window's home anchor (display, edge, original preferred size, and normalized
  vertical position within the display's usable frame clear of menu bar and
  Dock). Visiting a smaller display or scattering onto a fallback clamps
  visibly without destroying the remembered preferred size.
- Display identity remains stable when an identical display without a hardware
  UUID connects; adding a second unit does not rename the first. Display
  reconfiguration callbacks freeze unsolicited geometry detachment before
  WindowServer finishes relocating windows, and sleep overrun detection uses
  kernel sleep time rather than raw wall-clock timer lag so main-thread stalls
  cannot trigger false wake reconciliation.
- A quiet `increment` preserves pending restoration retries on already-connected
  surviving displays, and minor vertical alignment jitter still resolves a
  unique horizontal-relation screen-set memory.
- After `drop-unconfigured`, displaced windows are ordinary on-desktop
  windows until `return-configured` puts them back on the remembered
  edges.
- After `fresh`, there is no automatic return to an edge.
- A closed-lid wake's built-in-display hold survives repeated observations,
  reflow, and scale while the same external display identities remain. A
  display-identity or mirroring change ends the hold and follows the ordinary
  screen-set rules. Scaling the held desktop must not alias its smaller
  display set to the pre-sleep memory.
- A resolution-only change does not cancel a screen set and does not
  leave stash. Size changes are recognized before origin-based relation
  changes; the memory key is retained across scale-induced reflow.
- The latest observed geometry and the selected memory key are separate.
  Same-device reflow and scale retain the selected key. When devices return
  with a changed mode, an exact or previously resolved key wins; otherwise a
  unique remembered set of those same devices can be used. Ambiguous memories
  are not guessed.
- A configured set is the complete target membership, not an additive list.
  Release extra stashes even when their owning displays remain connected.
- Save deliberate per-window placement changes, not the transient aggregate
  after a restore or an appearance-only reveal/pin/collapse. Failed restores
  must not be erased by saving another window. Restoration uses current
  geometry and reports failed window writes to the on-desktop fallback.
- If cancelling an in-flight collapse leaves an unpinned session expanded,
  a successful geometry refresh resumes its leave watcher with a fresh dwell.
  Pinned sessions continue to suppress automatic collapse.
- Display-only power-off pauses window reactions too. Every screens-did-wake
  reconciles the settled displays, even without system sleep notifications.
  An identical pre/post-wake layout still repairs every connected retained
  stash's hidden or expanded presentation and resumes its leave watcher;
  unchanged geometry alone is not proof that window presentation survived.
  Periodic AX discovery/liveness checks pause with the unsettled environment.
  Only actual system sleep authorizes the closed-lid wake hold; display-only
  wake follows ordinary drop rules after enumeration. Empty enumeration does
  not consume the wake baseline.
- A temporary AX/discovery failure during restoration keeps the remembered
  target and schedules at most three retries after 1, 2, and 4 seconds. Only
  failed targets retry; each failed write uses the on-desktop fallback. A new
  selected memory supersedes old retry destinations; same-memory observations
  retain pending targets. Deliberate recapture, death, or disable cancels that
  window's pending target. Exhaustion leaves memory intact for a later return.
  Acknowledged writes wait for presentation readback for the existing
  1.5-second settle bound, using the existing 0.5-second observation pass.
  Read-only confirmation does not rewrite the window, restore pre-rebase
  coordinates, or spend another attempt. A persistent mismatch still falls
  back and consumes the failed attempt. Fallback destinations are retained per
  window across separately due retry batches; later batches cannot restart
  allocation at the same origin. Changed desktop geometry invalidates those
  destinations; successful restoration or deliberate placement releases them.
- Pin does not create a second screen-set policy.
- Geometry reconciliation waits until a drag finishes. A drag to the opposite
  edge keeps membership; a drag back to the desktop releases even a pinned
  stash. A non-drag system move to another connected display keeps the same
  side. An unsolicited move of a collapsed window repairs its hidden
  presentation instead of forgetting its placement.
  A window still reported minimized has no authoritative desktop geometry:
  its AX bounds cannot change the saved display, edge, size, or visible frame.
  A move-to-display decision requires an observed non-minimized window and
  usable bounds. A mouse button held over another window is not evidence that
  a minimized stash was dragged. Unreadable minimized state waits for control.
- A resize of an expanded stash updates its saved size and its marker, merged
  rail, and pin geometry after the gesture settles, including while pinned.
  Accepted live geometry is not rewritten merely to refresh those signals;
  a small deliberate width change is not rounded back to the old stash width.
- Fresh EdgeStash launches load configured screen-set keys with empty window
  memberships. Old numeric window identifiers cannot restore membership after
  a later replug. Discovery never captures a window merely because its frame
  resembles a parked window; pending rescue restores visibility separately.
- Duplicate observations of the same selected memory do not reset failed
  targets' retry budgets. An unaffected stash on an increment receives no AX
  placement write; changed adjacency, changed coordinates, and cancelled
  in-flight animations still require reconciliation. Paused leave watchers
  resume even when no placement write was needed. If a Space-marker refresh
  falls during display enumeration, it reads current-Space windows after the
  displays settle, not from the transient window list.

## Failure, recovery, and intervention

- If a display change cannot be classified, prefer INV-L4 (usable on
  an existing display, scattered) over writing a stale frame. Do not
  open stashes as a recovery tactic.
- If restoring a configured set cannot place a window on its
  remembered display because that display is still missing, treat that
  window as displaced.
- If scatter cannot find a distinct origin, use the next unused origin
  on the same display; never reuse the last origin.
- INV-8 in `docs/contracts/edgestash.md` still clears a live rescue
  record after a successful on-desktop placement. It must not
  re-stash a window after `fresh`.

## Acceptance evidence

| Outcome | Verification | Durable evidence |
|---|---|---|
| Screen-set classification and complete round trips | logic executable (`ScreenSetMemoryTests.swift`) | increment, drop-configured, drop-unconfigured, return-configured, reflow, projection, scale, sleep, recover, settle/sleep-hold |
| Activation does not open unnamed stashes | logic executable plus Debug build | Dock / Cmd-Tab with mixed on-desktop and stashed windows; default all-stashed setting |
| Explicit EdgeStash expand-all opens every stash | shared activation policy plus Debug build | five Terminal windows, two stashed; system overview inputs remain unsupported until their native observation is verified |
| Vanished display becomes usable | logic executable plus owner review | no stale off-set frames; scatter; return to edges when the set returns |
| Sleep versus lid-awake | owner review on a clamshell Mac | lid-sleep does not move stashes; lid-awake follows drop/increment |
| First-version topology-release and Dock-reveal rows | removed or pointed here | this contract |

Owner perceptual review on a multi-display Mac closes the usable-when-
gone and mixed-window activation rows. Logic tests and a Debug build
do not.

## Promise register

- promise[owner-screen-set-review]: due=2026-09-26; status=open;
  owner=product-owner; description=Owner review that three-display and
  laptop-only placements survive unplug/replug, that a vanished
  display’s windows appear usable and scatter, that clicking Terminal
  with mixed on-desktop and stashed windows does not open the stashes,
  and that lid-sleep does not move stashes.

## Reconciliation log

- **2026-11-22 — order-independent multi-display restoration, Route A lazy conversion, and performance:**
  investigated cross-version multi-display consistency failures and sustained
  WindowServer load. Preserved per-window home anchors across `drop-configured`
  so unconfigured intermediate sets are strictly commutative regardless of
  unplug/replug order; added non-destructive `preferredSize`, normalized
  `relativeY`, and `visibleFrame` menu-bar/Dock clamping; stabilized
  unit-number fallback display IDs; added `CGDisplayRegisterReconfigurationCallback`
  geometry freeze and kernel-sleep-delta (`mach_continuous_time - mach_absolute_time`)
  overrun detection; resolved minor vertical-stagger jitter in configured
  fingerprint lookup; kept surviving-display retries across quiet increments;
  adopted Route A lazy seam-to-outer conversion, zero-overlap outer parking,
  semantic expanded-frame acceptance, and asynchronous seam deminimize
  confirmation; and moved mouse-move monitoring, minimize polling, AX timeouts,
  recovery window-list snapshots, transient effect panels, and rescue disk
  writes onto demand-driven low-overhead paths. Logic tests, live coordinator
  and session replays, and local CLT builds pass; full Xcode CI and physical
  macOS 27 multi-display review remain open.

- **2026-11-11 — asynchronous writes and fallback scatter:** the owner reports Stickies on
  macOS 27.0.1 with EdgeStash 0.1.10 remaining minimized after repeated shortcuts
  and opening near the primary display's upper-left area via its Dock tile.
  Supplied logs confirm accepted minimize writes completing about 0.6 seconds
  after capture had already failed and cleared rescue. Recovery opacity readback
  also failed immediately, and separate fallback batches reused the same origin.
  Bounded confirmation now preserves ownership and retry accounting; fallback
  allocation persists across batches. A separate code defect allowed minimized
  geometry to replace saved placement; that guard remains, but the supplied
  logs do not show it causing this incident. These repairs enforce the existing
  anchoring, rescue, and scatter promises without relaxing Space or opacity
  confirmation. Native verification of the repair remains open; see the
  [investigation](../reviews/2026-11-11-minimized-window-position.md).

- **2026-11-09 — owner accepted reliability and input repair:** rescue saves
  gate new hides; seam repair and seam-to-outer conversion share the verified
  Space reveal transaction. Unknown activation and ambiguous Dock titles cannot
  open unnamed stashes. The explicit expand-all menu replaces the historical
  Control-arrow inference; automatic system overview expansion remains outside
  the verified input set. This supersedes raw[4]'s show-all promise and the
  2026-09-02 key/title heuristics. Workspace verification is recorded in the
  [reliability review](../reviews/2026-11-09-reliability-fixes.md); native owner
  acceptance remains open.

- **2026-10-22 — owner accepted recovery repair:** implements the researched
  identity/rebinding boundary, retained appearance intent, observed wake repair,
  stale callback rejection, and Release-capable local diagnostics. This does not
  authorize automatic permission grants, unlimited write retries, or membership
  restoration after an EdgeStash restart. Native owner verification remains open.

- **2026-10-21 — unchanged-layout wake:** the owner reports losing automatic
  hiding after screen/system sleep, with shortcuts recovering windows one by
  one. Wake previously reused the geometry-only unchanged-observation gate,
  so stable retained sessions could receive no presentation repair. Explicit
  wake now refreshes connected retained members even when geometry is equal;
  ordinary duplicate observations and quiet increments still skip unaffected
  writes. Periodic discovery pauses during sleep/enumeration. Debug-only local
  event evidence is described in `docs/runtime-diagnostics.md`. The new logic
  timeline proves repair selection, not the owner's native failure cause;
  real sleep/wake and multi-display review remain open.

- **2026-09-30 — live size and recent-window repair:** expanded resize
  notifications update accepted size, rescue, and overlay geometry after
  settling without a redundant AX write. Capture, successful reveals, and
  focused expanded-window use update recent-stash selection. The owner asked
  to repair these continuity gaps; multi-display and native-input review remain open.

- **2026-09-23 — state-machine boundary audit:** fixed duplicate observations
  resetting the retry budget, cross-launch window-number membership reuse,
  user/system geometry conflation, pinned-drag and opposite-edge handling,
  and unnecessary writes on quiet increments. The shared live geometry
  decision and failure/identity cases run in `StateMachineBoundaryTests.swift`.
  The audit and remaining live-input/physical verification gaps are recorded
  in `docs/reviews/2026-09-23-state-machine-audit.md`.

- **2026-09-22 — power and restoration follow-through:** owner reports further
  display-switch, power-cycle, and unplug/return failures. Display-only wake
  previously did nothing outside a system-sleep pass, and failed AX restoration
  only retried on a later topology change. The adapter now handles display power
  separately, preserves wake through empty enumeration, retries failed targets
  with a bounded backoff, and rechecks topology before a deferred move can
  forget placement. Cancelling animation also stops leave timers; retaining an
  expanded window restores its alpha/minimized state as well as its frame.
  Headless timelines cover power notification order and retry target/budget
  rules; physical display cycles and owner review remain required.
  The expectation check passed. `stage-app.sh` built both Debug and Release
  with Apple Command Line Tools and staged the Release app, zip, and
  `CURRENT.txt`; the script records that toolchain explicitly. This Mac still
  lacks full Xcode, so the required Xcode-project Debug gate remains open.

- **2026-09-11 — review fixes:** the clamshell hold now belongs to the memory
  coordinator across observations, with timeline regressions for repeated
  notifications, scale/reflow, and the later transitions that end it. A
  successful refresh of an unpinned expanded session restarts its leave
  watcher after animation cancellation. The timer integration still requires
  live macOS verification; the headless memory tests do not exercise AppKit.

- **2026-09-11 — verification:** the expectation check and full logic suite
  pass, including 100 desk/laptop round trips, failed-target preservation,
  mirror isolation, wake-after-unplug, and return at a changed resolution.
  The complete Swift app and Objective-C bridge compile and link with Debug
  flags using Apple Command Line Tools. This machine has no full Xcode, so
  the required `EdgeStash.xcodeproj` Debug build and `stage-app.sh` delivery
  are still blocked; the direct compiler check does not close those gates.
  Owner multi-display verification also remains open.

- **2026-09-10 — temporary environments preserve intent:** the owner requested
  fixes for the reviewed round-trip failures. Projection and arrangement
  changes preserve remembered placements; a frontmost Settings app is not
  evidence of an intentional reset. Scale-induced relation changes retain
  their memory key. Configured switches reconcile the full member set, and
  appearance callbacks cannot snapshot a partial restore over memory.
  Wake still protects clamshell sleep, but a genuinely absent external
  follows drop rules after the grace. Implementation verification includes
  executable round-trip memory/placement timelines; owner multi-display
  review remains open. Earlier reconciliation entries describe superseded
  cancellation and unconditional wake-subset rules.


- **2026-09-02 — wake, settle, and owned-reveal guard:** topology
  changes wait until the fingerprint is quiet before classifying.
  Sleep freezes the committed set; a settle timer that fires after a
  wall-clock jump is sleep, not drop. Display-only sleep is not system
  sleep, so lid-awake can still classify.   Wake onto a
  subset of the pre-sleep set waits, then keeps the pre-sleep placement
  without switching to a remembered laptop layout. A shrink with scrambled remaining
  frames is drop, not cancel. Same-ID relation scramble without
  System Settings is not cancel. Hardware mirroring still cancels.
  System window-moved notifications defer leave-stash so a following
  screen-parameter change can claim the move. A rail, beacon, or
  shortcut activate is `ownedReveal` and does not open sibling
  stashes. Control-Down opens every stash of the frontmost app;
  Control-Up opens every stash of every managed app. A Dock item whose
  title is a window title opens that stash. Trackpad Mission Control
  and the Mission Control key are still not a detected path.

- **2026-09-02 — implementation landed:** screen-set classify, per-set
  placement memory, sleep vs unplug, Dock/Cmd-Tab activation, and
  Apps-page all-stashed Dock setting are in the app. Logic tests pass.
  Owner multi-display review is still required.

- **2026-09-02 — target accepted from owner choices:** everyday display
  and activation life is in first-version scope. Topology-release and
  unconditional Dock reveal in `docs/contracts/edgestash.md` are
  superseded by this document. Implementation has not started.
