---
doc_type: contract
status: current
authority: normative
implementation: implemented
verification_status: partial
updated: 2026-12-16
supersedes: []
---

# EdgeStash

Presentation state, command scope and passive-input priority follow the
owner-requested [presentation ownership contract](presentation-ownership.md)
for 0.1.12. Merge selection is a visual preference, not permission to collapse
unnamed windows.

Recovery persistence, capture admission, and input-source precedence are further
specified by [Recovery safety and input identity](reliability-and-input-sources.md),
accepted by the owner on 2026-11-09.

Engineering text uses English while the application interface ships localized
in English and Simplified Chinese under the owner-requested
[project language and app localization policy](project-language.md).
`README_cn.md` remains the Chinese introduction.

## Purpose

Define EdgeStash as an independent macOS product, including its core
window-stashing behavior, display map, edge halo, and seam beacon.

## Product identity and ownership

- Product name: EdgeStash
- Bundle identifier: `top.whatif.edgestash`
- Product root: this git repository
- Source and visual assets: independently implemented for EdgeStash
- Publication terms: owned by this project and recorded in `LICENSE` when the
  owner selects the license

## Scope

### In scope

- A macOS menu-bar app that stashes selected application windows at display
  edges and restores them through markers, hover, shortcuts, and the
  named-stash activation paths in
  `docs/contracts/screen-set-and-window-life.md`
- Per-application enablement, appearance, edge selection, and shortcuts
- Exposed-edge offscreen presentation; shared-edge segments use system
  minimization so a stashed window truly leaves the screen
- Logical display arrangement map and real-display edge halo
- Shared-edge seam beacon
- Merged strips, pinning, focus return, launch-at-login, Spaces handling, and
  crash rescue
- Settings for core behavior and individually switchable Labs
- Modular core and Labs surfaces declared in the [behavior grammar](behavior-grammar.md)

### Out of scope

- Network access, telemetry, update feeds, screen capture, or window snapshots
- Rearranging displays from inside EdgeStash
- Importing external project scaffolding or policy checkers

## Architecture

`Sources/EdgeStashLogic` contains AppKit-free geometry, state transitions,
feature dependencies, and gesture and recall policies. Its tests run without
a desktop. The macOS target under `Sources/EdgeStash` has these boundaries:

- **Engine**: `StashEngine` connects the shared input monitor, window inventory,
  capture gestures, app activation and seam targeting. Each `StashSession`
  coordinates its window binding, readback, seam transport, chrome and leave
  watcher. Each command targets one session lifetime.
- **Platform**: window control, window-surface, Space and clock ports isolate
  native calls. Bounded AX lanes serialize each PID independently, reject the
  app's own PID, and set timeouts on the actual handles used. Display
  observation and login-item registration also live here.
- **Storage and Preferences**: `SettingsRepository` owns schema v4: capture
  scope, global defaults, app overrides, shortcuts, desired Lab settings and
  per-Lab configuration. `ScreenSetStore` and `RescueJournalStore` own their
  separate runtime data; editing a preference does not rewrite a rescue record.
  `Preferences` exposes a shared facade over those three stores.
- **Features and Labs**: `FeatureCatalog` registers core merge and the Labs.
  `FeatureHost` resolves parent and prerequisite settings. Disabling a feature
  synchronously revokes its generation's input, shortcuts, timers and
  presentation tokens without clearing saved child choices. Labs act through
  typed engine commands and `PresentationHost`.
- **Overlay, Appearance and Settings**: core rails, pin, halo and sheen use
  shared native rendering; the SwiftUI pages are General, Apps, Displays,
  Shortcuts and Labs, with About in the footer.
- `Tests` exercises pure policies. `NativeTests` exercises the compiled
  macOS adapters, sessions and feature host with synthetic inputs.

## States and triggers

| State | Entry trigger | Visible result | Exit trigger | Failure behavior |
|---|---|---|---|---|
| `untrusted` | Accessibility is unavailable | Settings remains usable; no window control | permission becomes available | do not start observers |
| `idle` | trusted engine sees an eligible window | window remains unmanaged | edge capture | no mutation |
| `collapsed-outer` | window reaches an exposed edge segment | window is parked offscreen at zero opacity after its chosen presentation; outer marker remains | reveal action | restore the saved frame |
| `collapsed-seam` | window reaches a shared edge segment | macOS minimizes the window so it truly leaves the screen; the seam beacon remains | reveal action | display-set events follow `docs/contracts/screen-set-and-window-life.md`; do not write a stale off-set frame |
| `collapsed-seam-disabled` | a seam stash's owning display is currently showing a native full-screen or split-full-screen Space | the minimized window stays hidden; its beacon remains visible but disabled | the first encounter explains once; later clicks stay silent; switch the display back to an ordinary user Space | never activate the subject app or pull the user to the stash's former Space |
| `peeking` | an admitted named reveal | window opens on its owning edge and keeps its edge home | collapse, pin or release | an automatic collapse never displaces a newer explicit request |
| `pinned` | an explicit Pin is accepted | window stays open with its edge home | unpin leaves it peeking; explicit collapse or release still works | pointer leave alone cannot collapse it |

Outer and seam collapse are two presentations of the same `stashed` state.
Release restores the window to the desktop, clears its edge home and alias,
and retires a temporary one-off session.

## Normative invariants

- **INV-1 — identity.** The app name is EdgeStash and the bundle identifier is
  `top.whatif.edgestash`.
- **INV-2 — independent implementation.** Product source, tests, documentation,
  and visual assets in this repository are the EdgeStash implementation.
- **INV-3 — modular scope.** Core surfaces remain available independently of
  experimental Labs. Some Labs default on; all user-facing effects, core or Labs,
  must be declared in the [behavior grammar](behavior-grammar.md).
- **INV-4 — local first.** The app does not use network, telemetry, screen
  capture, or window-content snapshot APIs. Window titles, document basenames,
  keystrokes, and session aliases stay out of diagnostic logs. Recall surfaces
  request descriptive metadata only when they need to show it. An always-on,
  bounded in-memory failure ring buffer records structured failure transitions
  without routine disk I/O; persistent JSONL file logging remains off in
  ordinary Release builds unless the owner enables timed local logging or
  stages a diagnostic build.
- **INV-5 — permission boundary.** Settings does not start Accessibility
  observers. The engine starts only after trust is already present.
- **INV-6 — geometry safety.** Exposed segments park completely offscreen
  (zero display overlap) so macOS marks the window occluded and stops hidden
  GPU/WindowServer rendering. If an application's frame constraints clamp a
  sliver back onto the display (`visibleOverlap > 0.5pt`), EdgeStash verifies
  that WindowServer opacity actually dropped to zero (`alpha <= 0.01`) before
  accepting slide-offscreen hiding; an unreflected cross-process
  `CGSSetWindowAlpha` return code on macOS 26/27 cannot commit a visible
  clamped sliver. When an exposed outer-edge window clamps onto the display
  without confirmed zero opacity, clamps beyond parking tolerance, or refuses
  offscreen placement, EdgeStash restores opacity and falls back to system
  minimization using INV-9 display-anchored reveal whenever
  `fallbackToMinimizeWhenClamped` (default on) is enabled and macOS 26.4+
  display-Space transport is ready; otherwise it restores visibility cleanly on
  the desktop and records a failure event. Late post-collapse clamping detected
  via `AXMoved` and screen-set repair apply the same rule. AX and
  WindowServer must both report a usable park. A missing or zero frame is
  not a hidden frame; an overlapping neighbor is never a valid destination.
  A confirmed clamp can be minimized directly, without first moving the
  whole window back onto the desktop. Slide, Nudge, or Fade follows
  `docs/design/appearance-and-settings.md`. Shared
  segments use system minimization so the window truly leaves the screen.
  When a display departure exposes a formerly shared edge, an already-minimized
  collapsed stash may stay minimized lazily until its next reveal and
  re-collapse rather than forcing an online deminimize during hotplug.
  **The rail follows the physical edge, not the transport.** A minimized
  exposed window keeps its outer strip and direct hover, including in a
  merge. It still requires the INV-9 Space gate and becomes visibly disabled
  when that gate closes. A learned clamp is local to this session, display
  and side. Resize alone does not forget it; release, an opt-out, a changed
  anchor or a newly shared segment does. A former seam is not a learned clamp.
  The seam beacon stays wholly inside the owning display. A clipped
  slide-through is not a permitted hide: the window would remain on the
  owning display, ghost-visible and hit-testable, and sliding fully through
  the seam would flip WindowServer ownership to the neighbor.
- **INV-7 — reduced motion.** Reduced-motion mode avoids slide decoration and
  uses immediate positioning or fades.
- **INV-8 — recovery.** Rescue records are cleared only after the corresponding
  visibility and frame restoration succeeds, or after the window is known to
  be gone. Restart, quit, and crash do not restore stash membership; see
  INV-L9 in `docs/contracts/screen-set-and-window-life.md`.
- **INV-9 — display-anchored seam reveal.** A seam stash is anchored to its
  owning display, not to the Space on which it was captured. Before EdgeStash
  deminimizes or activates the subject app, it must resolve that display's
  current ordinary user Space, move the still-minimized window there when
  needed, and confirm membership. An empty or malformed Space list does not
  establish that a move is necessary. A failed, timed-out, or unsupported move is
  fail-closed: the window remains minimized and EdgeStash does not activate it.
- **INV-10 — repeatable seam lifecycle.** Minimize is the seam hide. An
  EdgeStash-owned or system minimize of a seam-presented session must not
  release it: collapsed stays collapsed, and an expanded seam window that
  miniaturizes recollapses and keeps its beacon. A 0.5s AX poll must not
  treat settle lag as a Dock reveal. A Space change must not dismiss a
  collapsed seam beacon. After any successful seam reveal and automatic or
  deliberate re-collapse, the same beacon remains reachable by pointer and
  may repeat the cycle without requiring a shortcut to recapture. A
  genuinely external minimize may still release an expanded *slide*
  session.

## Required behaviors

- Settings opens on launch only when Accessibility is unavailable; otherwise
  it is opened from the menu bar item or by reopening the app.
- Display-set events (increment, drop, return, reflow, projection, scale, sleep, fresh)
  follow `docs/contracts/screen-set-and-window-life.md`. The former rule that
  a topology change releases a stash and writes the old frame back is
  superseded.
- The Displays map and live engine use the same display-adjacency policy.
  Its halo ignores mouse events and clears on tab change or Settings close.
- Passive capture defaults to selected apps; All Apps Except uses a separate
  exclusion list. Stash Window Once targets one eligible window without
  enabling its app or capturing its siblings.
- Overlapping same-edge markers may fuse, and an expanded stash may be pinned.
- With Hover Roster active in Roster First mode, dwell opens the roster, not
  the window. In Direct Expand mode, or when the roster is disabled, direct
  hover follows the configured reveal delay. The named reveal activates its
  app without revealing its other hidden stashes.
- A dwell measures continuous presence in one target, including mouse motion
  within a merged segment. A visit reveals at most once; leaving rearms it.
  Clicks cancel pending hover work before toggling. Hover cannot reveal while
  a mouse button is pressed, including when the configured delay is zero;
  mouse-up re-evaluates a settled collapsed target with a fresh dwell. An
  owned reveal already in flight cannot rearm hover or let it overwrite a
  newer explicit collapse target.
- Each unpinned window independently measures a continuous 0.22-second
  pointer departure from its own protected area. A sibling can cover this
  window, but interaction with the sibling never extends this window's dwell.
  Foreground ownership and physical confirmation
  follow [window scheduling](presentation-ownership.md#window-scheduling-and-per-window-leave-2026-12-12).
- Delayed focus return belongs to its completed operation and phase. A new
  reveal, pin action, direct pointer/keyboard interaction, session end, or
  environment cancellation invalidates it, including the right of an older
  animation completion to schedule another return. The existing Dock/shortcut
  return policy remains. A later operation or another focused window of the
  same app cancels the older handoff. Identity checks include the original
  running application so a recycled PID cannot inherit the handoff.
- Named reveal/collapse requests during an owned transition retain at most one
  newest target. A toggle addresses that target, not the uncommitted phase;
  successful completion applies it after the current writes settle. Failure,
  release, Space-reveal cancellation, and screen-set cancellation discard it.
  A newer operation begun by completion reconciliation supersedes an older
  pending target. Merged-window selection retains the last requested window
  even after the pointer leaves while that reveal is still in flight. Every
  named reveal entry point updates that selection when its request is accepted;
  replaying an earlier queued request does not make it newer again. Pin priority
  remains unchanged.
- Marker, strip, and pin panels stay at main-menu level and can appear on any
  Space, including full-screen. They stay stationary through transitions. A pin
  hides when its expanded window is known to be on another Space.
  A merged strip uses the same Space visibility as individual markers. A
  display-anchored collapsed seam remains reachable while other markers wait
  for the new Space to settle.
- Marker hover and click accept the whole marker panel, and a collapsed seam
  beacon is additionally reachable through an approach band inside the owning
  display with a small overshoot tolerance across the seam, because a pointer
  cannot be slammed into a seam the way it is slammed into a bezel.
- On macOS versions where the tested display-Space transport is available,
  every EdgeStash-controlled seam reveal path (approach, beacon hover/click,
  shortcut, merged strip, that window's Dock thumbnail, show-all, and a
  per-app setting that opens stashes when every window is stashed) follows
  INV-9. A Dock app-icon click or Cmd-Tab that does not open a stash is not
  a reveal path. The ordinary macOS Dock window thumbnail remains
  system-owned for Space switching.
- The transport is enabled only on macOS 26.4 or later and only when all
  required runtime capabilities are present. Without it, shared-seam capture
  is disabled rather than silently reverting to Space-anchored minimization;
  exposed outer-edge slide stashes remain available.
- A native full-screen or split-full-screen Space is not a migration target.
  Its seam beacon is visibly disabled and cannot begin a hover dwell. The
  first time this limitation is encountered, a one-time explanation is
  shown; later clicks stay silent. Returning that display to an ordinary
  user Space re-enables the beacon after Space-change reconciliation.
- Same-Space seam interaction is repeatable: capture, pointer reveal, leave
  collapse, and pointer reveal again preserve one managed session and one
  reachable beacon across every completed cycle.
- Preferences remain machine-local.

## Failure, recovery, and intervention

- Commit a slide transition only after the final writes and a matching
  physical observation. Reject parking on any other display.
  A failed collapse restores visibility and records a structured failure event;
  when `fallbackToMinimizeWhenClamped` (default on) is enabled and macOS 26.4+
  display-Space transport is ready, an exposed outer-edge window clamped onto
  the display without confirmed zero opacity or clamped beyond parking
  tolerance falls back to system minimization instead of leaving a visible
  sliver or rolling back to the desktop. A failed expand restores the collapsed
  presentation or takes the visibility-restoring release path. A failed
  synchronous collapse of an expanded window resumes its leave watcher.
  An idle session that retained minimize ownership or a rescue dossier after a
  failed release reconciles its visibility debt as soon as the window is
  confirmed unminimized, opaque, and visibly placed on a current display,
  clearing stale capture locks and settled rescue dossiers without dropping
  unresolved records for still-hidden windows.
- Rejected captures, failed or contended shortcuts, outer-park rejections and
  minimize fallbacks, seam reveal refusals, recovery expirations, AX errors or
  lane contention, degraded input monitors, and persistence errors record
  privacy-safe structured entries in the in-memory failure ring buffer so the
  owner can inspect recent incidents or export a local Markdown report from
  Settings → Labs → Diagnostics.
- Recheck seam destination and membership immediately before deminimizing and
  again after frame restoration, before activation. If the destination changed
  without a delivered notification, or the frame write failed, compensate by
  minimizing and clear the transaction; a failed compensation uses release.
- Clear a rescue record only after opacity and deminimization writes succeed,
  even if the session is idle or on-desktop.
  Rescue records survive failed opacity or deminimization writes, including
  detach and subsequent quit. Exact numeric rescue matches require the same
  app/process lifetime; an untrusted alpha-only rescue also verifies current
  WindowServer ownership. A known-dead process receives no visibility writes.
- A collapsed seam's transient unavailable state is rechecked by the existing
  0.5-second poll. Only a changed availability refreshes its marker; no new
  explanation is produced by polling.

- If Accessibility is lost, restore managed windows where possible, preserve
  unresolved rescue records, and suspend the live engine.
- If shared-edge minimization fails after positioning, restore the prior frame.
- If display-Space membership cannot be read, the destination is not an
  ordinary user Space, migration is rejected, or membership is not confirmed
  before the deadline, keep the subject window minimized and do not activate
  its application. Keep the beacon reachable in a disabled/error state.
- If the owning display changes Space after a reveal has deminiaturized the
  window but before the expand transaction commits, cancel the stale commit,
  re-minimize the window, and clear all reveal-in-flight blocking state.
  Independently track this compensating write through confirmation or
  bounded recovery and retain newer explicit input during that interval. If
  re-minimization itself is rejected, take the visibility-restoring release
  path rather than retain a false collapsed or permanently busy state, and
  preserve the rescue record if visibility restoration also fails.
- If a display-set event changes whether an edge is exposed or shared,
  keep the window stashed on that display and that side when the event
  says to keep it, and choose slide versus minimize from the current
  adjacency. Do not write a stale off-set frame.
- Screen-set memory and activation-versus-stash follow
  `docs/contracts/screen-set-and-window-life.md`.

## Verification

| Outcome | Check | Status / location |
|---|---|---|
| Independent EdgeStash identity | bundle and source review | `Sources/Info.plist`, this contract |
| Local-only capability boundary | forbidden-API search | `docs/contracts/local-first.md` |
| Geometry and lifecycle rules | logic executable | `swift run EdgeStashLogicTests` |
| Complete macOS target | Debug and Release builds | `scripts/stage-app.sh` (Xcode or CLT) |
| Real system boundaries | `scripts/check-native-adapters.sh` | Own-process and helper-process WindowServer observations, minimized Space membership, real panels; reports unavailable AX or display cases separately |
| Display-anchored reveal transaction | logic executable plus Debug build | move/confirm/commit, full-screen refusal, and post-deminimize Space-cancellation guards passed 2026-08-30; owner multi-display review pending |
| Repeatable seam lifecycle | logic executable plus live AX E2E | notification classification and 100-cycle logic guard passed plus Debug/Release builds succeeded 2026-08-30; live AX E2E and owner re-review pending |
| Multi-display presentation | owner review on real displays | failed 2026-08-30; code corrected the same day; owner re-review still pending. |

## Promise register

- promise[owner-multidisplay-rereview]: due=2026-09-26; status=open;
  owner=product-owner; description=Owner re-review on a multi-display Mac
  that a shared-edge stash truly hides, that hovering one of several
  stashes presents and activates exactly that window, and that a gentle
  seam approach reveals the beacon; additionally verify cross-Space reveal
  stays on the current display Space and native full-screen shows a disabled
  beacon with click explanation.
- promise[owner-screen-set-review]: due=2026-09-26; status=open;
  owner=product-owner; description=See
  `docs/contracts/screen-set-and-window-life.md`.

## Change log

- **2026-12-16 — v0.2.0 (21) stable release:** graduated the 0.2 series to a
  stable release after owner multi-display verification on macOS 27.2.1. Retains
  all opt-in experimental Labs under Settings → Labs for ongoing owner evaluation.

- **2026-12-15 — 0.2.4-alpha (20), native boundaries and recovery.**
  Separated the edge signal from the hide method. First park, late clamp
  and recovery now use the same physical checks. Nudge and Fade select
  Slide when the window cannot actually change opacity. Recovery and direct
  reveal share delayed placement and Space checks. Discovery, capture and
  rescue now distinguish a busy AX lane, a missing observation and confirmed
  identity loss. The native gate runs a separate Cocoa helper as well as the
  fast deterministic replays.

- **2026-12-15 — CoreGraphics single-window lookup repair, clamped-fallback default reset, and seam-reveal failure stage diagnostics:**
  fixed `CGWindowListCreateDescriptionFromArray` callers in `StashSurface`
  (`recoverySurface`, `belongsToProcess`, `windowBounds`) and
  `InsetPocketFeature` to pass a raw-pointer `CFArray` of `CGWindowID` values
  (`nil` callbacks) instead of `[NSNumber]`, which WindowServer silently
  rejected as empty arrays. This restores live alpha readback during outer-edge
  collapse, reveal placement confirmation (`confirmRevealPlacement`), seam
  screen-set recovery (`placeSeamFrame`), rescue settlement and launch crash
  recovery (`isVisiblyRestored` / `belongsToProcess`), and Shift Inset Pocket
  drag bounds tracking. Mapped `GlobalStashDefaults.fallbackToMinimizeWhenClamped`
  to `"minimizeClampedOuterWindows"` so early opt-in alpha stores that persisted
  `false` pick up the default-on macOS 27 clamped minimize fallback while
  preserving explicit toggles, enriched `session.seam-reveal-failed` failure
  diagnostics with exact stage and readback details, and added real live
  WindowServer `NSWindow` tests in `NativeAdapters`.

- **2026-12-11 — macOS 27 clamped-sliver minimize fallback, idle visibility-debt recovery, AX lane tuning, and Shift Inset Pocket visibility:**
  confirmed on macOS 27.2.1 that cross-process `CGSSetWindowAlpha` returns
  `.success` while WindowServer keeps `kCGWindowAlpha == 1.0`, causing clamped
  outer-edge windows to stick out visibly. `OuterParkPolicy` and recovery
  readback now require confirmed zero opacity (`alpha <= 0.01`) whenever a
  parked window overlaps a display (`> 0.5pt`), defaulting
  `fallbackToMinimizeWhenClamped` on so clamped outer windows cleanly use INV-9
  system minimization (including late `AXMoved` clamping). Fixed the permanent
  idle-capture deadlock caused by unresolved `usingSharedMinimize` /
  `unconfirmedOwnedMinimize` after timed-out minimize release (`observeMinimizeRelease`
  is now three-state and `reconcileIdleVisibilityDebt()` heals visibly restored
  idle sessions and clears settled rescue dossiers), tuned discrete AX control
  timeouts (`0.35s`) and moved background discovery reads off `.interactive`,
  and fixed multi-display `CaptureGestureController` diagnostics. Rebuilt Shift
  Inset Pocket to use an on-demand `CGEventTap` for drag tracking, `.mainMenu`
  overlay level, lazy `windowID`-based AX locking, dynamic multi-display target
  resolution (including unconfigured middle-display shared seams when
  display-Space transport is available, per-display Dock clearance, menu-bar
  hover tolerance, fast cross-edge/cross-display flick commit, transient
  window-bounds resilience, and fixed exclusion-mode one-off classification),
  non-destructive leave/re-entry, and an immediately visible 44pt pocket
  (`8–52pt` inset) whose drawn pill matches the exact commit band. Hardened
  clamped-outer minimize fallback across first-time placement refusal,
  post-collapse `AXMoved` ownership/rollback, and screen-set recovery
  expiration.

- **2026-12-11 — outer-park reliability, shortcut AX scheduling, clamped minimize fallback, and Failure Diagnostics:**
  restored acknowledged zero-alpha acceptance for clamped exposed-edge windows
  (without requiring cross-process `CGWindowList` alpha readback), fixed
  single-window `CGWindowList` lookup via `CGWindowListCreateDescriptionFromArray`,
  prevented intermediate `.nudge` position errors from aborting the final park,
  treated missing `AXFullScreen` attributes as non-fullscreen, deferred AX
  observer notification registration off the synchronous shortcut call stack
  (grouping batches per PID) so main-thread shortcuts no longer self-starve on
  AX lane contention, added the opt-in `fallbackToMinimizeWhenClamped` graceful
  fallback (macOS 26.4+ display-Space transport, reusing INV-9), and added
  always-on in-memory Failure Diagnostics with on-demand Markdown export and
  timed 15-minute local file logging under Labs → Diagnostics.

- **2026-12-11 — app i18n (`en` / `zh-Hans`) and v4 schema cleanup:** added
  standard macOS `.lproj` localization resources (`Localizable.strings` and
  `InfoPlist.strings`) for English and Simplified Chinese, system-locale
  resolution with a live in-app language picker (`appLanguage` in schema v4),
  and format-specifier/key parity checks in `scripts/check-project-language.py`.
  Removed the retired v4 dead fields (`advisedStripOverload`, `languageID`,
  `ghosts`) and temporary planning scaffolding.

- **2026-11-22 — Route A multi-display consistency and WindowServer performance:**
  owner selected Route A (dual hide strategy with lazy seam-to-outer
  conversion on hotplug), exact original-location/size restoration regardless
  of plug/unplug order, and elimination of sustained WindowServer/background
  load. Exposed outer edges now park at zero overlap (`edgeLip = 0`) so macOS
  occludes hidden windows instead of keeping them compositing; post-write
  confirmation no longer deadlocks when cross-process `CGWindowList` reports
  `alpha = 1` on a parked window. Seam reveal now supports asynchronous
  `AXMinimized` completion (up to the existing 1.5-second settle bound) and
  semantic expanded-frame acceptance (tolerating menu-bar/Dock clamping and
  character-cell increments). Global mouse-move monitoring, minimize polling,
  and discovery intervals are now demand-driven, AX calls use bounded timeouts,
  transient effect panels size tightly to the rail instead of the full screen,
  and rescue saves no longer rewrite `store.json`. Verified by logic tests,
  live coordinator/session replays, and local CLT Debug/diagnostic Release
  builds; full Xcode CI and physical multi-display macOS 27 review remain open.

- **2026-09-30 — review follow-up:** the owner requested fixes for two
  independently replayed regressions. Every accepted named reveal now updates
  merged selection, while queued replay cannot reassert an older preference.
  Marker mouse-up and delayed hover callbacks reject owned transitions so a
  second dwell cannot erase a queued shortcut collapse. Covered by
  `InteractionContinuityTests.swift`; native AX review stays open.

- **2026-09-30 — interaction continuity repair:** the owner requested fixes
  following the interaction review. Continuous dwell, click cancellation,
  operation-owned focus return, one newest pending presentation target, and
  visible sibling ownership now have shared policy tests. Native timers,
  marker/merge adapters, and resize bookkeeping use these rules. The existing
  hide and activation policies remain; real AX timing and owner review stay open.

- **2026-09-23 — transition completion and recovery fixes:** repaired unchecked
  animation/frame completion, final seam commit validation, failed-collapse
  watcher cleanup, premature rescue clearing, and recycled process/window
  identifiers. These implement INV-8/9 and the accepted window-life contract;
  policy rules are covered by unit tests while live AX and perceptual review
  remain open.

- **2026-09-02 — screen-set life accepted as target:** everyday plug,
  unplug, sleep, and app activation are first-version acceptance, not
  later product. Topology-release and unconditional Dock reveal are
  superseded by `docs/contracts/screen-set-and-window-life.md`. Live
  code follows that target; owner multi-display review is still open.

- **2026-08-30 — seam durability and 5pt painted chrome:** the owner
  reproduced the vanished seam beacon again after several notification-
  classifier patches, judged 10pt too wide, and rejected thin-rail
  `NSGlassEffectView` as a gray box. INV-10 now forbids seam-session
  release on minimize, forbids poll-adopt during owned-minimize settle,
  and forbids Space-transition hide of a collapsed seam beacon. Chrome
  target is a 5pt painted plate; pin may still use system glass.

- **2026-08-30 — overlay chrome target accepted:** the owner asked every
  desktop signal (outer rail, seam rail, merge, pin, halo, flourish) to
  become one tinted-glass family. A same-day 10pt / `NSGlassEffectView`-
  on-rail choice was superseded after the first run (see the durability
  entry above). Hide strategy, INV-6/9, and the approach band do not
  change. The target surface is
  `docs/design/glass-signal-and-repeatable-seam.md`.

- **2026-08-30 — Space-change cancellation race reopened:** code review found
  that a Space change between shared-window deminimization and the deferred
  expand commit invalidates the commit while the old cancellation guard can
  leave `busy` and `restoringShared` permanently set. INV-9 already requires a
  fail-closed transaction, so implementation is reopened for a phase/current-
  AX-state cancellation policy, re-minimize recovery, and regression tests.
  The policy, runtime compensation/fallback, exact logic cases, and Debug build
  landed the same day, returning `implementation` to `implemented` while live
  AX and owner repeated-Space-switch review remain pending.

- **2026-08-30 — repeated seam lifecycle reopened:** the owner reproduced a
  same-Space seam stash that reveals once, collapses, then loses its beacon and
  can only be recaptured by shortcut. Read-only live inspection found the
  target session had fallen from managed state to `idle`; its marker was
  ordered out and its display binding and rescue record were cleared. This
  violates INV-10 and reopens implementation for a notification-ownership
  guard, logic regression tests, and a live AX E2E.
  The code guard, 100-cycle logic regression, and Debug/Release builds landed
  the same day, returning `implementation` to `implemented`; verification
  remains `partial` until the live AX E2E and owner seam re-look pass.

- **2026-08-30 — accepted display-anchored seam target:** the owner rejected
  Space anchoring after reproducing a seam stash that could be revealed only
  by shortcut and that pulled the display back to the capture Space. Seam
  sessions now target the owning display's current ordinary user Space. A
  reveal transaction is move-while-minimized, confirm membership, then
  deminimize/restore/focus; activation is forbidden before confirmation.
  Native full-screen and split-full-screen Spaces keep a visible but disabled
  beacon whose click explains the limitation. The cross-process transport was
  accepted after a disposable cross-process migration trial. The runtime
  bridge, move/confirm/commit transaction, disabled beacon, logic guards, and
  Debug build landed the same day, returning this contract to `current` /
  `implemented`. Verification remains `partial`: owner perceptual review is
  still required.

- **2026-08-29 — first version implemented:** identity shell, Settings rail,
  live engine, markers, logical map, halo, seam beacon, merged strips, pin, rescue,
  Spaces handling, and original app icon compile in the independent product
  repository.
- **2026-08-29 — ownership corrected:** the contract records EdgeStash as
  an independent implementation whose publication license belongs to this
  project.
- **2026-08-29 — parameters re-derived:** every tunable (rescue matching,
  Dock hit depth, merged-strip geometry and overload rule, pin control, rescue
  offsets, hover defaults, slider, panel sizing, palette, keys, data shapes,
  and product copy) follows a recorded rationale — system geometry, HIG
  metrics, or proportional rules — documented in source comments at each
  definition site.
- **2026-08-29 — persistence shape:** settings persist as a single versioned
  JSON document under Application Support with EdgeStash's own field names,
  no flat key map, and no compatibility readers; stale defaults entries from
  pre-release builds are swept at launch by prefix.
- **2026-08-29 — motion and geometry derivations:** the slide uses one
  symmetric quintic easing, an AX write budget of one write per refresh tick
  under a hard ceiling, a stall allowance for blocked writes capped at a
  fraction of the duration, and error-triggered size locks. The Dock hit
  corridor is assembled from measurements — the depth macOS reserves plus the
  Dock window's server-reported extent — and the Dock side itself is detected
  from the gap between full and usable frames. Geometry constants derive from
  EdgeStash's marker metrics (capture band, edge lip, composited panel bleed),
  and the expand/collapse flourish is a gradient beam and ripple ring with no
  particle emitter. Verified by `swift run EdgeStashLogicTests` and a clean
  typecheck of the app target.
- **2026-08-29 — controls and schemas re-derived:** the Settings tuning
  control is a continuous stepped track (4pt capsule on the half-grid, 16pt
  HIG-minimum thumb, stop grid anchored at the range's lower bound, no
  per-step marks) replacing the former ruler control; note popovers render
  from one uniform width owned by `SettingsSurfacePolicy.notePopoverWidth`;
  accessory-app text-chord routing installs a table-driven main menu with
  untitled entries; the slide animator carries motion in one immutable
  `Slide` value and keeps only pacing state, with spans, easing, budgets, and
  stall refunds owned by `StashMotionPolicy`; rescue records persist as
  grouped dossiers (`subject`, `placement`, `landing`) over a single
  `StoredGeometry` point-or-rect type, moving the store document to version 3
  where an undecodable document starts the reader fresh — still no
  compatibility readers. Verified by `swift run EdgeStashLogicTests` and a
  Debug build of the app target.
- **2026-08-29 — conditional shared-edge slide (superseded 2026-08-30):** a
  WindowServer-clipped slide was tried for shared segments when displays have
  separate Spaces. That trial is not current behavior. See the 2026-08-30
  entries below.
- **2026-08-30 — owner perceptual review failed; clipped-slide trial
  discarded:** the owner's multi-display review rejected the clipped slide as
  not a true hide (ghost-visible, hit-testable, still listed on-screen),
  found hover reveal flooding the whole app forward through
  `activateIgnoringOtherApps`, and found the seam beacon insensitive to the
  gentle approaches a seam requires. Shared segments return to system
  minimization (INV-6). A collapsed seam beacon is reachable through
  full-panel hit testing plus an engine-level approach band with overshoot
  tolerance. A same-day present-without-activate hover trial was also
  discarded the same day (see the following hover entry). Verified at the
  logic and Debug-build layer; owner re-review on real displays is still
  pending.
- **2026-08-30 — reference hardening:** after comparing against the SideBar
  reference implementation, the owner approved four alignments: a singleton
  marker click-collapse lock with click-toggle semantics, removal of the
  marker fade-out/present race, a leave-collapse dwell (0.22s continuous
  outside) with same-app sibling grace (superseded by per-window leave on
  2026-12-12), and a 0.7s
  Space-change settle before markers rebuild with per-Space visibility
  (slide-stash markers only on the owning Space; minimized seam beacons
  everywhere). Verified by `swift run EdgeStashLogicTests`, a Debug build,
  and a Bugbot pass. Owner perceptual review remains open.
- **2026-08-30 — hover reveal activates; markers are permanent signals:** the
  owner's windows are always full-screen or edge-tiled, so a
  present-without-activate reveal would surface underneath the frontmost
  app's window and be invisible at the exact moment it matters. Current
  hover behavior is: reveal after the reveal-delay dwell, and activate the
  app. Marker, strip, and pin panels use `stationary` so the stash signal
  stays on top through full-screen transitions. The activation flood from
  the owner's review stays structurally impossible while stashes are truly
  hidden (minimized or offscreen) and no reveal path cascades from mere app
  activation.
