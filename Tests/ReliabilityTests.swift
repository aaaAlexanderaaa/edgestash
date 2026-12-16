import Foundation
import EdgeStashLogic

func runReliabilityTests(_ expect: (Bool, String) -> Void) {
    let laptop = DisplayGeometry(id: "laptop", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let external = DisplayGeometry(id: "external", frame: CGRect(x: 1440, y: -200, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1440, y: -168, width: 1856, height: 1048))
    for screens in [[laptop, external], [external, laptop]] {
        expect(RescueMatching.display(for: external.frame, in: screens) == external,
               "an adjacent primary cannot steal a secondary display's crash recovery")
    }
    expect(RescueMatching.display(for: external.frame, in: [laptop]) == nil,
           "a removed display's shared border is not a restoration destination")
    let scaled = DisplayGeometry(id: "external", frame: CGRect(x: 1440, y: 0, width: 1280, height: 720))
    let stranded = CGRect(x: 2740, y: 100, width: 500, height: 400)
    expect(RescueMatching.display(for: external.frame, in: [laptop, scaled]) == scaled
           && RescueMatching.hasUsablePlacement(stranded, on: external.frame)
           && !RescueMatching.hasUsablePlacement(stranded, on: scaled.visibleFrame),
           "a window in the old pixels of a scaled display still needs rescue")
    let landed = RescueMatching.landingFrame(size: CGSize(width: 600, height: 400), edge: .right,
        y: -300, on: external.visibleFrame)
    expect(landed.minY == external.visibleFrame.minY && landed.size == CGSize(width: 600, height: 400)
           && landed.maxX < external.visibleFrame.maxX && landed.minX > external.visibleFrame.minX,
           "recovery keeps normal size and parks below the menu bar and clear of a side Dock")
    expect(RescueMatching.landingFrame(size: CGSize(width: 2000, height: 1600), edge: .right, y: 800,
        on: scaled.visibleFrame, scatterOrigin: CGPoint(x: 2000, y: 500)) == scaled.visibleFrame,
           "a large fallback from another monitor fits the current usable area, not the first window's size")

    let fixedMinimum = CGRect(origin: scaled.visibleFrame.origin, size: CGSize(width: 1600, height: 900))
    expect(RescueMatching.hasUsablePlacement(fixedMinimum, on: scaled.visibleFrame)
           && !RescueMatching.hasUsablePlacement(fixedMinimum.offsetBy(dx: 0, dy: -150), on: scaled.visibleFrame),
           "a fixed-size window can be usable on a smaller screen, but not with its title bar stranded")

    let press = CGPoint(x: 400, y: 80)
    expect(!StashSessionPolicy.hasDragTranslation(from: press, to: press)
           && !StashSessionPolicy.hasDragTranslation(from: press, to: CGPoint(x: 400.25, y: 80))
           && StashSessionPolicy.hasDragTranslation(from: press, to: CGPoint(x: 401, y: 80)),
           "a stationary click cannot start late drag checks; a short drag still can")
    let flush = CGRect(x: 1200, y: 80, width: 240, height: 300)
    func admits(_ release: CGPoint) -> Bool {
        StashGeometryPolicy.pointerAllowsEdgeCapture(mouse: release, edge: .right,
            displayFrame: laptop.frame, windowFrame: flush)
    }
    expect(admits(CGPoint(x: 1230, y: 84)) && admits(CGPoint(x: 1445, y: 40)),
           "a title-bar release within the window or a small seam overshoot can capture")
    expect(!admits(CGPoint(x: 2100, y: 40)) && !admits(CGPoint(x: 1445, y: -200)),
           "another display beyond the seam or above it is not this display's bezel")

    let shape = CGRect(x: laptop.frame.maxX, y: 80, width: 600, height: 400)
    let saved = CGRect(x: laptop.frame.maxX - 600, y: 80, width: 600, height: 400)
    func relaunchMatch(_ ids: [UInt32], complete: Bool, original: Bool = false) -> RescueMatching.Verdict {
        RescueMatching.identify(recordedNumber: 12, recordedEdge: DisplayEdge.right.rawValue,
            recordedFrame: saved, recordedDisplay: laptop.frame,
            among: ids.map { .init(windowID: $0, frame: shape) },
            allowRecordedNumberMatch: original, inventoryIsComplete: complete)
    }
    expect(relaunchMatch([15], complete: true) == .matched(15)
           && relaunchMatch([15, 16], complete: true) == .unresolved
           && relaunchMatch([15], complete: false) == .unresolved,
           "a relaunch needs one plausible shape across all candidate processes, not one per process")
    expect(relaunchMatch([12, 16], complete: false, original: true) == .matched(12),
           "unreadable siblings do not discredit a verified current-process window number")
    expect(relaunchMatch([12, 12], complete: true, original: true) == .unresolved,
           "duplicate AX references cannot authorize restoration by number")
    let recordedAt = Date(timeIntervalSince1970: 200)
    func identity(_ exists: Bool?, terminated: Bool = false, bundle: Bool? = true,
                  launch: TimeInterval? = 100) -> RescueMatching.ProcessIdentity {
        RescueMatching.processIdentity(exists: exists, terminated: terminated, bundleMatches: bundle,
            launchedAt: launch.map(Date.init(timeIntervalSince1970:)), recordedAt: recordedAt)
    }
    expect(identity(true) == .original && identity(true, launch: nil) == .unknown
        && identity(nil, bundle: nil, launch: nil) == .unknown && identity(true, bundle: nil) == .unknown,
        "missing workspace and launch metadata cannot admit a geometric relaunch search")
    expect(identity(false, bundle: nil, launch: nil) == .gone && identity(true, terminated: true) == .gone
        && identity(true, bundle: false) == .gone && identity(true, launch: 201) == .gone,
        "exit, termination, reassigned PID and a later launch retire original-process rights")

    let desktop = RescueDesktop([laptop])
    let ordinary = CGRect(x: 120, y: 100, width: 500, height: 300)
    expect(RescueMatching.hasOpaqueLanding(axFrame: ordinary, surfaceFrame: ordinary, alpha: 1, displays: [laptop])
        && !RescueMatching.hasOpaqueLanding(axFrame: ordinary, surfaceFrame: shape, alpha: 1, displays: [laptop])
        && !RescueMatching.hasOpaqueLanding(axFrame: ordinary, surfaceFrame: ordinary, alpha: nil, displays: [laptop])
        && !RescueMatching.hasOpaqueLanding(axFrame: nil, surfaceFrame: ordinary, alpha: 1, displays: [laptop]),
        "an opaque landing needs positive AX and alpha observations and no contradictory surface")
    let firstKey = ScreenSetWindowKey(windowNumber: 41, bundleID: "one"), secondKey = ScreenSetWindowKey(windowNumber: 42, bundleID: "two")
    let untouched = CGRect(x: 37, y: 81, width: 845, height: 500)
    expect(desktop.exitFrame(untouched, key: firstKey, displayID: "gone", edge: .right) == untouched,
           "a saved placement already on this desktop is not adjusted on exit")
    let missing = CGRect(x: 1800, y: 80, width: 600, height: 380)
    let one = desktop.exitFrame(missing, key: firstKey, displayID: "gone", edge: .right)
    let two = desktop.exitFrame(missing, key: secondKey, displayID: "gone", edge: .right)
    expect(one.map(desktop.contains) == true && two.map(desktop.contains) == true && one != two,
           "quitting before display settle gives two stranded stashes distinct usable landings")
    expect(RescueDesktop([]).exitFrame(missing, key: firstKey, displayID: "gone", edge: .right) == nil,
           "without a desktop a release cannot apply stale off-screen coordinates")

    // reliability capture admission and explicit input identity.
    let frame = CGRect(x: 10, y: 10, width: 600, height: 400)
    func admission(standard: Bool = true, minimized: Bool? = false, fullscreen: Bool? = false,
                   numbered: Bool = true, geometry: CGRect? = frame) -> Bool {
        StashSessionPolicy.mayCapture(isStandard: standard, minimized: minimized,
            fullScreen: fullscreen, hasWindowNumber: numbered, frame: geometry)
    }
    expect(admission(), "a controllable ordinary standard window can be captured")
    expect(!admission(standard: false) && !admission(minimized: true) && !admission(fullscreen: true),
           "dialogs, yellow-minimized and full-screen windows never enter capture")
    expect(!admission(minimized: nil) && !admission(fullscreen: nil) && !admission(numbered: false)
        && !admission(geometry: nil) && !admission(geometry: .zero),
           "unreadable state or identity cannot authorize an irreversible hide")
    expect(AppShortcutPolicy.shouldCaptureIdleFrontWindow(hasIdleWindow: true, hasManagedWindow: false),
           "the first application chord can capture an ordinary window")
    expect(!AppShortcutPolicy.shouldCaptureIdleFrontWindow(hasIdleWindow: true, hasManagedWindow: true)
        && AppShortcutPolicy.targetExpanded(hasVisibleWindow: false, hasHiddenWindow: true) == true,
           "five-window app with two stashes opens those stashes without capturing the other three")
    // The recorder uses a process-local key monitor; only its current field
    // and key window are allowed to consume a chord.
    func record(_ active: UInt?, monitor: UInt = 1, owner: Bool = true,
                key: UInt16 = 8, flags: UInt = 1 << 20) -> ShortcutRecordingPolicy.KeyAction {
        ShortcutRecordingPolicy.action(activeGeneration: active, monitorGeneration: monitor,
                                      ownsKeyWindow: owner, keyCode: key, modifiers: flags)
    }
    expect(record(nil) == .pass && record(2, owner: false) == .pass,
           "closed editor and stale callbacks neither write nor cancel a newer recording")
    expect(record(2, monitor: 1, owner: true) == .pass && record(2, monitor: 1, key: 53) == .pass,
           "after rearming the same field an old key or Escape cannot change the new session")
    expect(record(1, owner: false) == .cancelAndPass && record(1, owner: false, key: 53) == .cancelAndPass,
           "modified keys and Escape outside the originating key window remain with that window")
    expect(record(1, key: 53) == .cancel && record(1, flags: 1 << 16) == .pass,
           "Escape cancels the visible editor; unmodified typing is not a shortcut")
    expect(record(2, monitor: 2, flags: (1 << 20) | (1 << 16)) == .record(modifiers: 1 << 20),
           "only the current editor records, with transient modifier flags removed")

    for action in AllStashedDockAction.allCases {
        expect(StashActivationPolicy.decision(kind: .unknown,
            allStandardWindowsStashed: true, allStashedDock: action) == .doNotOpenStash,
               "notification or unknown activation never borrows the all-stashed Cmd-Tab policy")
    }
    var intent = CommandTabIntent()
    expect(!intent.consume(now: 9), "activation alone has no keyboard intent")
    intent.note(timestamp: 10)
    expect(!intent.consume(now: 10.05), "holding the switcher does not authorize an unrelated activation")
    intent.observe(keyCode: 55, modifiers: 0, timestamp: 10.1, isModifierChange: true)
    expect(intent.consume(now: 10.2), "an observed Cmd-Tab authorizes one activation")
    intent.note(timestamp: 10)
    expect(!intent.consume(now: 10.3), "a duplicate late event cannot rearm a consumed intent")
    intent.note(timestamp: 11)
    intent.observe(keyCode: 55, modifiers: 0, timestamp: 11.1, isModifierChange: true)
    expect(!intent.consume(now: 12) && !intent.consume(now: 12.1), "stale intent expires without reuse")
    intent.note(timestamp: 11.9)
    expect(!intent.consume(now: 12.2), "a key callback queued before an observed activation cannot authorize a later one")
    intent.observe(keyCode: 48, modifiers: 1 << 20, timestamp: 20)
    intent.observe(keyCode: 53, modifiers: 1 << 20, timestamp: 20.1)
    intent.observe(keyCode: 55, modifiers: 0, timestamp: 20.2, isModifierChange: true)
    expect(!intent.consume(now: 20.3), "Escape cancels Cmd-Tab before a notification activates another app")
    intent.observe(keyCode: 48, modifiers: 1 << 20, timestamp: 21)
    intent.cancel(timestamp: 21.1)
    intent.observe(keyCode: 55, modifiers: 0, timestamp: 21.2, isModifierChange: true)
    expect(!intent.consume(now: 21.3), "a newer pointer gesture also cancels switcher intent")
    intent.note(timestamp: 22)
    intent.observe(keyCode: 56, modifiers: 0, timestamp: 22.1, isModifierChange: true)
    expect(!intent.consume(now: 22.2), "an unrelated modifier change is not a Command-release commit")
    intent.observe(keyCode: 55, modifiers: 0, timestamp: 24, isModifierChange: true)
    expect(!intent.consume(now: 24.1), "a missed release cannot preserve an old switch indefinitely")
    expect(CommandTabIntent.matches(keyCode: 48, modifiers: 1 << 20)
        && CommandTabIntent.matches(keyCode: 48, modifiers: (1 << 20) | (1 << 17))
        && !CommandTabIntent.matches(keyCode: 125, modifiers: 1 << 18),
           "forward/reverse Cmd-Tab are explicit; an arrow chord does not trigger system show-all")

    func candidate(_ id: UInt32, title: String = "same", managed: Bool = true,
                   collapsed: Bool = true, seam: Bool = false) -> DockThumbnailCandidate {
        DockThumbnailCandidate(windowID: id, title: title, isManaged: managed,
                               isCollapsed: collapsed, systemMinimize: seam)
    }
    expect(DockThumbnailPolicy.fallbackWindow(title: "same", candidates: [candidate(1)]) == 1,
           "a unique outer-window title can identify a thumbnail fallback")
    for sibling in [candidate(2), candidate(2, managed: false), candidate(2, collapsed: false)] {
        expect(DockThumbnailPolicy.fallbackWindow(title: "same", candidates: [candidate(1), sibling]) == nil,
               "identical titles cannot open an additional window, including ordinary/open siblings")
    }
    expect(DockThumbnailPolicy.fallbackWindow(title: "same", candidates: [candidate(1, seam: true)]) == nil,
           "system-minimized tiles wait for their exact deminiaturization signal")
    expect(DockThumbnailPolicy.focusedWindow(beforeClick: 1, now: 2,
                requestedTitle: "same", observedTitle: "same") == 2,
           "a verified focus transition identifies the exact second window despite duplicate titles")
    expect(DockThumbnailPolicy.focusedWindow(beforeClick: 1, now: 1,
                requestedTitle: "same", observedTitle: "same") == nil
        && DockThumbnailPolicy.focusedWindow(beforeClick: nil, now: 2,
                requestedTitle: "same", observedTitle: "same") == nil,
           "unchanged or unreadable pre-click focus cannot be mistaken for thumbnail destination")

    // reliability seam commit: execute the same ordered adapter used by live
    // named reveals and recovery, injecting failures rather than asserting a plan.
    for expanded in [false, true] {
        expect(WindowRecoveryPolicy.requiresSpacePreparation(expanded: expanded, minimized: true,
            previous: .systemMinimize, next: .slideOffscreen, ownsMinimize: false),
               "seam-to-outer conversion still confirms the display Space before any deminimize")
    }
    expect(!WindowRecoveryPolicy.requiresSpacePreparation(expanded: false, minimized: true,
        previous: .systemMinimize, next: .systemMinimize, ownsMinimize: true),
           "a healthy collapsed seam does not require a migration or visibility write")
    func replay(fail: String? = nil, changedAt: Int? = nil, compensation: Bool = true)
        -> (SeamRevealCommitResult, [String], [SeamRevealCommit.Failure]) {
        var trace: [String] = []
        var failures: [SeamRevealCommit.Failure] = []
        var observations = 0
        func write(_ name: String) -> Bool { trace.append(name); return fail != name }
        let result = SeamRevealCommit.perform(confirmsDestination: {
            observations += 1; trace.append("confirm")
            return observations != changedAt
        }, restoreOpacity: { write("alpha") }, deminimize: { write("deminimize") },
           placeFrame: { write("frame") }, reminimize: { trace.append("compensate"); return compensation },
           onFailure: { failures.append($0) })
        return (result, trace, failures)
    }
    let success = replay()
    expect(success.0 == .succeeded && success.1 == ["confirm", "alpha", "deminimize", "confirm", "frame", "confirm"],
           "no frame or visibility write precedes current ordinary-Space membership confirmation")
    let refused = replay(changedAt: 1)
    expect(refused.0 == .keptMinimized && refused.1 == ["confirm"],
           "a refused/full-screen destination does not deminimize, place, or activate")
    for failure in ["deminimize", "frame"] {
        let run = replay(fail: failure)
        expect(run.0 == .keptMinimized && run.1.last == "compensate",
               "an uncertain visibility/frame write compensates before any expand commit")
    }
    for check in [2, 3] {
        expect(replay(changedAt: check).0 == .keptMinimized,
               "a destination change during AX writes cancels both normal and recovery reveals")
    }
    expect(replay(fail: "frame", compensation: false).0 == .releaseRequired,
           "failed compensation explicitly takes visibility-restoring release")
    // MARK: seam_reveal failure diagnostics preserve transaction ordering.
    expect(success.2.isEmpty && refused.2 == [.destinationBeforeReveal],
           "successful commits stay quiet; a pre-reveal refusal identifies its exact gate")
    expect(replay(fail: "alpha").2 == [.opacity] && replay(fail: "alpha").1 == ["confirm", "alpha"],
           "opacity rejection is distinct and cannot deminimize")
    expect(replay(fail: "deminimize").2 == [.deminimize],
           "failed or unsettled deminimization is distinguishable from frame rejection")
    expect(replay(fail: "frame").2 == [.frame], "rejected frame readback identifies placement failure")
    expect(replay(changedAt: 2).2 == [.destinationAfterDeminimize]
           && replay(changedAt: 3).2 == [.destinationAfterPlacement],
           "the two post-write Space checks retain their separate failure stages")
    expect(replay(fail: "frame", compensation: false).2 == [.frame, .compensation],
           "failed compensation preserves the original failure as well as the release reason")

    func move(_ member: Bool?, _ now: TimeInterval, _ space: SeamSpaceAvailability = .ready(spaceID: 7))
        -> SpaceChangePolicy.MoveReadback {
        SpaceChangePolicy.moveReadback(target: 7, availability: space, membership: member, now: now, deadline: 1)
    }
    expect(move(true, 0.9) == .confirmed && move(false, 0.9) == .waiting && move(nil, 0.9) == .membershipUnreadable,
           "a move needs a readable positive membership; missing Space data cannot count as another Space")
    expect(move(false, 1) == .timedOut && move(true, 1.01) == .timedOut,
           "a late poll cannot approve an expired migration even if membership has since changed")
    expect(move(true, 0.5, .ready(spaceID: 8)) == .destinationChanged
           && move(true, 0.5, .disabledFullScreen) == .destinationChanged,
           "identical membership is insufficient if the owning display left the ordinary target")
    for phase in [StashSessionPhase.collapsed, .captured, .expanded] {
        expect(SpaceChangePolicy.pendingSeamRevealCancellation(phase: phase, revealInFlight: true,
            uncommittedRestore: true, observedMinimized: true) == .restoreCollapsedMinimizeThenClear,
               "neither a stale minimized read nor saved expanded intent releases an outstanding restore")
    }

    var preparation = SeamRecoveryPreparation()
    let first = ScreenSetPlacement(windowNumber: 42, bundleID: "test.app", displayID: "one", edge: 0)
    let second = ScreenSetPlacement(windowNumber: 42, bundleID: "test.app", displayID: "two", edge: 1)
    let oldTicket = preparation.begin(first)
    preparation.select(first)
    expect(preparation.state == .pending, "repeated same-target selection retains its live completion")
    preparation.select(second)
    expect(preparation.state == .idle && preparation.target == second,
           "changing restoration placement cancels pending state before re-entry")
    let newTicket = preparation.begin(second)
    expect(!preparation.complete(oldTicket, target: first, result: .prepared(10)),
           "old placement completion cannot strand or complete a newer target")
    expect(preparation.complete(newTicket, target: second, result: .prepared(20))
        && preparation.state == .prepared(20), "the replacement target owns the completion that resumes its budget")
    preparation.cancel()
    expect(!preparation.complete(newTicket, target: second, result: .prepared(20)),
           "an environment cancellation rejects even the most recent old callback")
}
