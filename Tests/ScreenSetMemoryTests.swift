import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import EdgeStashLogic

/// Exercises the same coordinator used by the live adapter with an in-memory desktop.
func runScreenSetMemoryTests(_ expect: (Bool, String) -> Void) {
    func display(_ id: String, _ x: CGFloat, _ y: CGFloat = 0, height: CGFloat = 1080) -> DisplayGeometry {
        DisplayGeometry(id: id, frame: CGRect(x: x, y: y, width: 1920, height: height))
    }
    func slot(_ number: UInt32, _ display: String, edge: Int = 1) -> ScreenSetPlacement {
        ScreenSetPlacement(windowNumber: number, bundleID: "test.app", displayID: display, edge: edge)
    }
    let desk = ScreenSetObservation(displays: [display("laptop", 0), display("external", 1920)])
    let laptop = ScreenSetObservation(displays: [display("laptop", 0)])
    let aDesk = slot(1, "external"), aLaptop = slot(1, "laptop")
    let b = slot(2, "laptop"), c = slot(3, "laptop")
    let deskConfig = ScreenSetConfiguration(fingerprint: desk.fingerprint, slots: [aDesk, b])
    let laptopConfig = ScreenSetConfiguration(fingerprint: laptop.fingerprint, slots: [aLaptop])

    // MARK: screen_set partial-edge geometry refresh uses occupied segments.
    do {
        let owner = DisplayGeometry(id: "A", frame: CGRect(x: 0, y: 0, width: 1440, height: 1080))
        let top = DisplayGeometry(id: "B", frame: CGRect(x: 1440, y: 0, width: 1000, height: 400))
        let moved = DisplayGeometry(id: "B", frame: CGRect(x: 1440, y: 500, width: 1000, height: 400))
        let added = DisplayGeometry(id: "C", frame: CGRect(x: 1440, y: 500, width: 1000, height: 580))
        let before = ScreenSetObservation(displays: [owner, top])
        let lower = slot(200, "A", edge: 2), upper = slot(201, "A", edge: 2)
        let lowerFrame = CGRect(x: 940, y: 550, width: 500, height: 300)
        let upperFrame = CGRect(x: 940, y: 50, width: 500, height: 200)
        let acrossGap = DisplayGeometry(id: "far", frame: CGRect(x: 1830, y: 500, width: 1200, height: 800))
        var gap = ScreenSetMemoryCoordinator(baseline: before)
        let addedAcrossGap = gap.settle(on: ScreenSetObservation(displays: [owner, top, acrossGap]),
            configurations: [], live: [lower, upper], windowFrames: [lower.key: lowerFrame, upper.key: upperFrame])
        expect(addedAcrossGap.refreshReasons[lower.key] == .windowSegment && addedAcrossGap.refreshReasons[upper.key] == nil,
               "a newly occupied parking rectangle refreshes only the affected window across a gap")
        for after in [ScreenSetObservation(displays: [owner, moved]), ScreenSetObservation(displays: [owner, top, added])] {
            var memory = ScreenSetMemoryCoordinator(baseline: before)
            let frames = [lower.key: lowerFrame, upper.key: upperFrame]
            let plan = memory.settle(on: after, configurations: [], live: [lower, upper], windowFrames: frames)
            expect(plan.refresh.contains(lower.key) && plan.refreshReasons[lower.key] == .windowSegment,
                   "a window changing from exposed to shared refreshes even when its whole edge was already shared")
            expect(plan.release.isEmpty && plan.restore.isEmpty, "partial adjacency does not change stash membership")
            if after.displays.count == 3 {
                expect(!plan.refresh.contains(upper.key), "increment leaves the unchanged upper segment quiet")
            }
            expect(memory.settle(on: after, configurations: [], live: [lower, upper], windowFrames: frames).refresh.isEmpty,
                   "duplicate adjacency observations do not repeat repairs")
            let returning = memory.settle(on: before, configurations: [], live: [lower, upper], windowFrames: frames)
            expect(returning.refresh.contains(lower.key), "removal/reflow back also refreshes the exposed segment")
            var unknown = ScreenSetMemoryCoordinator(baseline: before)
            expect(unknown.settle(on: after, configurations: [], live: [lower]).refreshReasons[lower.key] == .sharedIntervals,
                   "missing saved geometry conservatively compares shared intervals instead of a whole-edge Boolean")
        }
    }

    // MARK: screen_set round-trip membership and memory invariants.
    // MARK: screen_set unchanged-layout wake repairs presentation.
    do {
        var memory = ScreenSetMemoryCoordinator(baseline: desk)
        let live = [aDesk, b]
        let quiet = memory.settle(on: desk, configurations: [deskConfig], live: live)
        expect(quiet.refresh.isEmpty, "an ordinary duplicate observation does not rewrite stable windows")
        for systemWake in [false, true] {
            var power = ScreenSetPowerState()
            power.screensDidSleep()
            if systemWake { power.systemWillSleep() }
            power.didWake(systemWake: systemWake)
            let wake = memory.settle(on: desk, configurations: [deskConfig], live: live, afterWake: power.isWaking)
            expect(wake.event == .none && wake.refresh == Set(live.map(\.key)),
                   "display-only and system wake repair every retained stash even when the layout is identical")
            expect(wake.restore.isEmpty && wake.release.isEmpty && memory.memoryFingerprint == desk.fingerprint,
                   "wake repairs presentation without recapturing, opening, or forgetting a stash")
            power.settled()
            let duplicate = memory.settle(on: desk, configurations: [deskConfig], live: live, afterWake: power.isWaking)
            expect(duplicate.refresh.isEmpty, "awake duplicate notifications do not repeat the wake repair")
        }
        var held = ScreenSetMemoryCoordinator(baseline: desk)
        let externalOnly = ScreenSetObservation(displays: desk.displays.filter { $0.id == "external" })
        let closedLid = held.settle(on: externalOnly, configurations: [deskConfig], live: live,
                                   keepMissingDisplay: "laptop", afterWake: true)
        expect(closedLid.refresh == [aDesk.key] && closedLid.release.isEmpty,
               "wake only refreshes connected members while the missing-display sleep hold survives")
        var dropping = ScreenSetMemoryCoordinator(baseline: desk)
        let drop = dropping.settle(on: laptop, configurations: [deskConfig], live: live, afterWake: true)
        expect(drop.release == [aDesk.key] && drop.refresh == [b.key],
               "wake drop scatters the absent display's window and repairs the surviving stash")
        var returning = ScreenSetMemoryCoordinator(baseline: laptop)
        let restore = returning.settle(on: desk, configurations: [deskConfig], live: [b], afterWake: true)
        expect(Set(restore.restore.map(\.key)) == Set(live.map(\.key)) && restore.refresh.isEmpty,
               "configured wake restore does not also refresh the same target twice")
    }
    do {
        // Screen-only sleep must quiet geometry and subsequently reconcile,
        // without borrowing the system-sleep clamshell exception.
        var power = ScreenSetPowerState()
        power.screensDidSleep()
        expect(power.blocksEnumeration && !power.isWaking, "display power-off blocks transient enumeration")
        power.didWake(systemWake: false)
        expect(power.isWaking && !power.blocksEnumeration && !power.preservesClosedLid, "display-only wake reconciles even without system sleep")
        let wake = ScreenSetSettlePolicy.wakeDecision(
            preSleepIDs: ["laptop", "external"], currentIDs: ["external"],
            currentIsConfigured: true, onlyBuiltinMissing: power.preservesClosedLid,
            subsetHoldElapsed: 5
        )
        expect(wake == .applyClassified, "awake lid/display power changes cannot retain an absent built-in stash forever")
        power.settled()
        power.didWake(systemWake: false)
        expect(power.isWaking, "an unpaired screens-did-wake still repairs presentation")
        for screensFirst in [true, false] {
            power.settled()
            if screensFirst { power.screensDidSleep() }
            power.systemWillSleep()
            if !screensFirst { power.screensDidSleep() }
            power.didWake(systemWake: false)
            power.didWake(systemWake: true)
            expect(power.isWaking && power.preservesClosedLid && !power.blocksEnumeration, "screen/system notification order retains real sleep semantics")
            power.settled()
            power.screensDidSleep()
            power.didWake(systemWake: false)
            expect(!power.preservesClosedLid, "a later screen-only wake cannot inherit the previous system-sleep hold")
        }
    }
    do {
        var f = ScreenSetFixture(baseline: laptop, configurations: [deskConfig, laptopConfig], live: [aLaptop])
        let plan = f.move(to: desk, failing: [aDesk.key])
        var retry = ScreenSetRestorationRetry()
        let retryStart = Date(timeIntervalSince1970: 1_000)
        _ = retry.beginApplication(restoring: plan.restore, retainingPending: false)
        retry.failed(aDesk, now: retryStart)
        expect(retry.pending == [aDesk] && retry.nextDelay(now: retryStart) == 1, "only the failed AX target receives an automatic retry")
        // No extra unplug: the application becomes responsive on the same set.
        f.live[aDesk.key] = aDesk
        f.coordinator.didRestore(aDesk)
        retry.remove(aDesk.key)
        expect(f.members == [1, 2] && retry.nextDelay(now: retryStart) == nil, "same-set recovery completes without moving successful siblings or waiting for replug")
        expect(f.configuration(desk) == deskConfig, "successful retry preserves remembered membership")

        retry.failed(aDesk, now: retryStart)
        let repeated = retry.beginApplication(restoring: [], retainingPending: true)
        expect(repeated.isEmpty && retry.pending == [aDesk] && retry.nextDelay(now: retryStart) == 1,
               "same-memory reflow retains a failed target without attempting it before the timed retry")
        let changed = retry.beginApplication(restoring: [aLaptop], retainingPending: false)
        expect(changed == [aLaptop] && retry.pending.isEmpty, "a new configured set cancels old retry destinations")
        retry.failed(aDesk)
        expect(retry.beginApplication(restoring: [aLaptop], retainingPending: true) == [aLaptop], "explicit current target wins over a queued old placement")
        retry.failed(aLaptop)
        retry.remove(aLaptop.key)
        expect(retry.pending.isEmpty, "window death, app disable, or deliberate recapture cancels its pending restore")
    }
    do {
        var retry = ScreenSetRestorationRetry()
        let retryStart = Date(timeIntervalSince1970: 1_000)
        for (delay, elapsed) in [(1.0, 0.0), (2.0, 1.0), (4.0, 3.0)] {
            retry.failed(aDesk, now: retryStart.addingTimeInterval(elapsed))
            expect(retry.nextDelay(now: retryStart.addingTimeInterval(elapsed)) == delay && retry.pending == [aDesk], "transient failures back off within the bounded retry budget")
        }
        retry.failed(aDesk, now: retryStart.addingTimeInterval(7))
        expect(retry.nextDelay(now: retryStart.addingTimeInterval(7)) == nil && retry.pending.isEmpty, "persistent AX rejection stops after the initial attempt and three retries")
        retry.failed(b, now: retryStart.addingTimeInterval(7))
        expect(retry.pending == [b], "another failed target cannot rearm an exhausted window")
    }
    do {
        // Exposed-edge parking moves the entire window off-screen (0pt overlap)
        // so macOS marks it occluded and stops hidden GPU rendering. Apps whose
        // frame constraints clamp a small sliver still receive alpha 0.
        let channelDifference: Float = 255
        expect(channelDifference * StashGeometryPolicy.hiddenWindowAlpha == 0, "parked content is completely transparent, not a faint terminal stripe")
        expect(StashGeometryPolicy.edgeLip == 0 && StashGeometryPolicy.barThickness == 5, "zero-overlap occlusion parking preserves the accepted 5pt rail")
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let zeroOverlapLeft = CGRect(x: -500, y: 100, width: 500, height: 400)
        let clampedLeft = CGRect(x: -480, y: 100, width: 500, height: 400)
        let onScreen = CGRect(x: 0, y: 100, width: 500, height: 400)
        expect(StashGeometryPolicy.parkedEdge(of: zeroOverlapLeft, in: screen) == .left
               && StashGeometryPolicy.parkedEdge(of: clampedLeft, in: screen) == .left
               && StashGeometryPolicy.parkedEdge(of: onScreen, in: screen) == nil,
               "parkedEdge recognizes both zero-overlap offscreen frames and AppKit-clamped lips")
    }
    do {
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig, laptopConfig], live: [aDesk, b])
        let drop = f.move(to: laptop)
        expect(drop.event == .dropConfigured && f.members == [1], "configured shrink removes extras on surviving displays")
        f.record(aLaptop)
        expect(f.configuration(laptop) == laptopConfig, "appearance callbacks cannot import departed members")
        f.capture(c)
        let laptopEdited = f.configuration(laptop)
        for _ in 0..<100 {
            _ = f.move(to: desk)
            expect(f.members == [1, 2] && f.live[aDesk.key] == aDesk, "desk return restores exactly the desk's members and edges")
            f.record(b)
            expect(f.configuration(desk) == deskConfig, "desk reveal does not save a union of both configurations")
            _ = f.move(to: laptop)
            expect(f.members == [1, 3], "second unplug restores the separately edited laptop layout")
            f.record(aLaptop)
            expect(f.configuration(laptop) == laptopEdited, "repeated round trips preserve laptop memory")
        }
    }
    do {
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig], live: [aDesk, b])
        _ = f.move(to: laptop)
        expect(f.members == [2], "unconfigured drop only displaces the vanished display's window")
        f.record(b)
        expect(f.configuration(laptop) == nil, "hover on an inherited stash does not configure a transient desktop")
        f.capture(c)
        expect(Set(f.configuration(laptop)?.slots.map(\.windowNumber) ?? []) == [2, 3], "first deliberate capture remembers carried stashes")
        _ = f.move(to: desk)
        expect(f.members == [1, 2], "return to desk excludes laptop-only capture")
        _ = f.move(to: laptop)
        expect(f.members == [2, 3], "laptop capture survives return and second unplug")
    }
    do {
        var f = ScreenSetFixture(baseline: laptop, configurations: [deskConfig, laptopConfig], live: [aLaptop])
        f.forget(aLaptop.key, everywhere: false)
        expect(f.configuration(laptop)?.slots.isEmpty == true, "empty configuration remains an explicit target")
        expect(f.configuration(desk) == deskConfig, "dragging out on laptop does not erase desk membership")
        _ = f.move(to: desk)
        expect(f.members == [1, 2], "desk membership returns after a laptop-only removal")
        _ = f.move(to: laptop)
        expect(f.members.isEmpty, "returning to empty laptop memory releases every extra stash")
        f.forget(aLaptop.key, everywhere: true)
        expect(f.configuration(desk)?.slots.contains(aDesk) == false, "window death forgets every memory")
    }
    do {
        var f = ScreenSetFixture(baseline: laptop, configurations: [deskConfig, laptopConfig], live: [aLaptop])
        _ = f.move(to: desk, failing: [aDesk.key])
        expect(f.members == [2], "failed restore has a usable unstashed fallback")
        f.record(b)
        f.capture(slot(2, "laptop", edge: 2))
        expect(f.configuration(desk)?.slots.contains(aDesk) == true, "another window's update preserves the failed target")
        _ = f.move(to: laptop)
        _ = f.move(to: desk)
        expect(f.members == [1, 2], "later return can retry a preserved failed target")
    }
    do {
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig], live: [aDesk, b])
        let swapped = ScreenSetObservation(displays: [display("laptop", 1920), display("external", 0)])
        let outward = f.move(to: swapped)
        let back = f.move(to: desk)
        expect(outward.refresh == [aDesk.key, b.key] && back.refresh == [aDesk.key, b.key], "temporary relation change refreshes geometry in both directions")
        expect(f.coordinator.observation == desk && f.configuration(desk) == deskConfig, "live observation returns without changing intent")
        let shifted = ScreenSetObservation(displays: [display("laptop", 80, 40), display("external", 2000, 40)])
        expect(shifted.fingerprint == desk.fingerprint && shifted != desk, "settling compares full geometry, not just the memory fingerprint")
        expect(f.move(to: shifted).refresh == [aDesk.key, b.key], "global origin shift refreshes every retained stash")
    }
    do {
        let resized = ScreenSetObservation(displays: [display("laptop", 0), display("external", 1920, -360, height: 1440)])
        expect(resized.fingerprint != desk.fingerprint, "bottom-aligned resolution fixture changes origin relations")
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig, laptopConfig], live: [aDesk, b])
        expect(f.move(to: resized).event == .scale && f.members == [1, 2], "resolution-induced relation change preserves membership")
        f.capture(c)
        expect(f.configurations.count == 2 && f.configuration(desk)?.slots.contains(c) == true, "scale writes keep the canonical memory key")
        _ = f.move(to: laptop)
        expect(f.move(to: resized).event == .returnConfigured && f.members == [1, 2, 3], "reconnect at the changed resolution resolves the original memory")
        expect(ScreenSetPolicy.classify(previous: desk.fingerprint, current: resized.fingerprint, configured: [desk.fingerprint], flags: ScreenSetClassifyFlags(scaleChanged: true)) == .scale, "scale beats the old frontmost-Settings rearrange hint")
        var absent = ScreenSetFixture(baseline: desk, configurations: [deskConfig, laptopConfig], live: [aDesk, b])
        _ = absent.move(to: laptop)
        expect(absent.move(to: resized).event == .returnConfigured && absent.members == [1, 2], "a display returning with a changed mode still finds its unambiguous memory")
    }
    do {
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig, laptopConfig], live: [aDesk, b])
        let mirrored = ScreenSetObservation(displays: laptop.displays, mirroring: true)
        _ = f.move(to: mirrored)
        expect(f.members == [2], "projection does not load the laptop-only target")
        f.capture(c)
        expect(f.configurations == [deskConfig, laptopConfig], "mirrored desktop cannot overwrite normal memories")
        _ = f.move(to: desk)
        expect(f.members == [1, 2] && f.configuration(desk) == deskConfig, "ending projection restores the full desk target")
        let sameIDsMirror = ScreenSetObservation(displays: desk.displays, mirroring: true)
        _ = f.move(to: sameIDsMirror)
        expect(f.move(to: desk).event == .returnConfigured, "mirror exit restores even if visible display IDs did not change")
    }
    do {
        var f = ScreenSetFixture(baseline: desk, configurations: [], live: [aDesk])
        _ = f.move(to: laptop)
        expect(f.members.isEmpty, "missing owner is displaced even without a configured source")
        _ = f.move(to: desk)
        expect(f.live[aDesk.key] == aDesk, "unconfigured increment restores a displaced window when its display returns")
    }
    do {
        let before = Set(desk.fingerprint.displayIDs), after = Set(laptop.fingerprint.displayIDs)
        expect(ScreenSetSettlePolicy.wakeDecision(preSleepIDs: before, currentIDs: after, currentIsConfigured: true, onlyBuiltinMissing: false, subsetHoldElapsed: 1) == .waitLonger, "wake allows slow display enumeration")
        expect(ScreenSetSettlePolicy.wakeDecision(preSleepIDs: before, currentIDs: after, currentIsConfigured: true, onlyBuiltinMissing: false, subsetHoldElapsed: 5) == .applyClassified, "external absent after wake grace is a real drop")
        var f = ScreenSetFixture(baseline: desk, configurations: [deskConfig, laptopConfig], live: [aDesk, b])
        _ = f.move(to: laptop)
        expect(f.members == [1] && f.live[aLaptop.key] == aLaptop, "wake after unplug applies the usable laptop target")
        _ = f.move(to: desk)
        expect(f.members == [1, 2], "wake-after-unplug still preserves the original desk memory")
        let externalOnly = ScreenSetObservation(displays: [display("external", 0)])
        _ = f.move(to: externalOnly, keepMissing: "laptop")
        expect(f.members == [1, 2] && f.coordinator.memoryFingerprint == desk.fingerprint, "clamshell sleep retains built-in stash and pre-sleep memory")
    }
    do {
        let externalOnly = ScreenSetObservation(displays: [display("external", 0)])
        let externalConfig = ScreenSetConfiguration(fingerprint: externalOnly.fingerprint, slots: [slot(3, "external")])
        let configurations = [deskConfig, externalConfig]
        var f = ScreenSetFixture(baseline: desk, configurations: configurations, live: [aDesk, b])
        _ = f.move(to: externalOnly, keepMissing: "laptop")
        for _ in 0..<3 {
            let repeatObservation = f.move(to: externalOnly)
            expect(repeatObservation.release.isEmpty && repeatObservation.restore.isEmpty && f.members == [1, 2], "repeated closed-lid observations neither release held stashes nor load the external-only configuration")
        }
        let resized = ScreenSetObservation(displays: [display("external", 80, 40, height: 1440)])
        let scale = f.move(to: resized)
        expect(scale.event == .scale && scale.refresh == [aDesk.key] && f.members == [1, 2], "closed-lid scale refreshes the connected stash while retaining the built-in stash")
        _ = f.move(to: externalOnly)
        f.record(aDesk)
        expect(f.configurations == configurations && f.coordinator.memoryFingerprint == desk.fingerprint, "closed-lid geometry and appearance preserve the pre-sleep memory")
        _ = f.move(to: desk)
        expect(f.members == [1, 2], "opening the lid restores the full desk with the held member intact")
        let awakeDrop = f.move(to: externalOnly)
        expect(awakeDrop.event == .dropConfigured && f.members == [3], "a later awake lid close uses the external-only memory without a stale hold or cross-device scale alias")
    }
    do {
        let secondExternal = display("second-external", 3840)
        let three = ScreenSetObservation(displays: desk.displays + [secondExternal])
        let closedLid = ScreenSetObservation(displays: [display("external", 0), secondExternal])
        let third = slot(3, "second-external")
        let configuration = ScreenSetConfiguration(fingerprint: three.fingerprint, slots: [aDesk, b, third])
        let changedSets = [
            ScreenSetObservation(displays: [display("external", 0)]),
            ScreenSetObservation(displays: closedLid.displays + [display("new-external", 5760)]),
            ScreenSetObservation(displays: closedLid.displays, mirroring: true)
        ]
        for changed in changedSets {
            var f = ScreenSetFixture(baseline: three, configurations: [configuration], live: [aDesk, b, third])
            _ = f.move(to: closedLid, keepMissing: "laptop")
            _ = f.move(to: closedLid)
            let reflow = ScreenSetObservation(displays: [display("external", 3840), display("second-external", 0)])
            let rearranged = f.move(to: reflow)
            expect(rearranged.refresh == [aDesk.key, third.key] && f.members == [1, 2, 3], "rearranging the same external displays refreshes geometry without ending the clamshell hold")
            _ = f.move(to: closedLid)
            let transition = f.move(to: changed)
            expect(transition.release.contains(b.key) && !f.members.contains(2), "external connection or mirroring changes end the clamshell hold")
            expect(f.configuration(three) == configuration, "ending the clamshell hold preserves the departed memory")
        }
    }
    do {
        let frame = CGRect(x: 1920, y: 100, width: 800, height: 600)
        let original = CGRect(x: 1920, y: 0, width: 1920, height: 1080)
        let temporary = CGRect(x: 0, y: -360, width: 1920, height: 1440)
        let moved = StashGeometryPolicy.screenSetFrame(frame: frame, previousDisplay: original, display: temporary, edge: .left)
        let restored = StashGeometryPolicy.screenSetFrame(frame: moved, previousDisplay: temporary, display: original, edge: .left)
        expect(restored == frame, "outward and return coordinate rebasing preserve display-relative position")
        let small = CGRect(x: 0, y: 0, width: 640, height: 480)
        expect(small.contains(StashGeometryPolicy.screenSetFrame(frame: frame, previousDisplay: original, display: small, edge: .right)), "scale keeps the entire requested frame on a small display")

        // Non-destructive preferredSize + relativeY + visibleFrame clamping:
        let largeVisible = CGRect(x: 0, y: 37, width: 2560, height: 1330)
        let laptopVisible = CGRect(x: 0, y: 37, width: 1440, height: 800)
        let tallWindow = CGRect(x: 0, y: 102, width: 1000, height: 1200)
        let relY = StashGeometryPolicy.relativeY(of: tallWindow, in: largeVisible)
        let clampedOnLaptop = StashGeometryPolicy.screenSetFrame(
            frame: tallWindow, previousDisplay: largeVisible,
            display: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleDisplay: laptopVisible, edge: .left,
            preferredSize: tallWindow.size, relativeY: relY
        )
        expect(clampedOnLaptop.size == CGSize(width: 1000, height: 800) && clampedOnLaptop.minY >= laptopVisible.minY,
               "smaller display clamps height into visibleFrame clear of menu bar and Dock")
        let backOnLarge = StashGeometryPolicy.screenSetFrame(
            frame: clampedOnLaptop, previousDisplay: laptopVisible,
            display: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            visibleDisplay: largeVisible, edge: .left,
            preferredSize: tallWindow.size, relativeY: relY
        )
        expect(backOnLarge.size == tallWindow.size && abs(backOnLarge.minY - tallWindow.minY) <= 1,
               "returning to the large display restores exact preferredSize and vertical position non-destructively")

        // Vertical stagger jitter (e.g. 5pt drift on wake) must still resolve
        // the unique horizontal-relation memory even when another layout shares IDs.
        let sideBySide = ScreenSetObservation(displays: [display("laptop", 0, 0), display("external", 1920, 0)])
        let swappedSide = ScreenSetObservation(displays: [display("laptop", 1920, 0), display("external", 0, 0)])
        let jittered = ScreenSetObservation(displays: [display("laptop", 0, 0), display("external", 1920, 5)])
        let bothConfigs = [
            ScreenSetConfiguration(fingerprint: sideBySide.fingerprint, slots: [aDesk, b]),
            ScreenSetConfiguration(fingerprint: swappedSide.fingerprint, slots: [aLaptop])
        ]
        let coordinator = ScreenSetMemoryCoordinator(baseline: laptop)
        expect(coordinator.resolveConfiguredFingerprint(for: jittered, configurations: bothConfigs) == sideBySide.fingerprint,
               "minor vertical alignment jitter still resolves the matching horizontal-relation configuration")

        // Quiet increment preserves pending retries on surviving displays.
        var incRetry = ScreenSetRestorationRetry()
        incRetry.failed(b, now: Date(timeIntervalSince1970: 1000))
        let incTargets = incRetry.beginApplication(
            restoring: [aDesk], retainingPending: false, preservingDisplayIDs: ["laptop", "external"]
        )
        expect(incTargets == [aDesk] && incRetry.pending == [b],
               "increment preserves surviving-display retries while queuing newly arriving displays")
    }
    do {
        let data = try! JSONEncoder().encode(deskConfig)
        expect((try? JSONDecoder().decode(ScreenSetConfiguration.self, from: data)) == deskConfig, "shared policy types retain the existing persisted shape")
    }
}

private struct ScreenSetFixture {
    var coordinator: ScreenSetMemoryCoordinator
    var configurations: [ScreenSetConfiguration]
    var live: [ScreenSetWindowKey: ScreenSetPlacement]
    var members: Set<UInt32> { Set(live.values.map(\.windowNumber)) }

    init(baseline: ScreenSetObservation, configurations: [ScreenSetConfiguration], live: [ScreenSetPlacement]) {
        coordinator = ScreenSetMemoryCoordinator(baseline: baseline)
        self.configurations = configurations
        self.live = Dictionary(uniqueKeysWithValues: live.map { ($0.key, $0) })
        _ = coordinator.settle(on: baseline, configurations: configurations, live: live)
    }

    @discardableResult
    mutating func move(to observation: ScreenSetObservation, failing: Set<ScreenSetWindowKey> = [], keepMissing: String? = nil) -> ScreenSetTransition {
        let plan = coordinator.settle(on: observation, configurations: configurations, live: Array(live.values), keepMissingDisplay: keepMissing)
        for key in plan.release { live.removeValue(forKey: key) }
        for slot in plan.restore {
            if failing.contains(slot.key) { live.removeValue(forKey: slot.key) }
            else { live[slot.key] = slot; coordinator.didRestore(slot) }
        }
        return plan
    }

    mutating func capture(_ slot: ScreenSetPlacement) {
        live[slot.key] = slot
        record(slot)
    }

    mutating func record(_ slot: ScreenSetPlacement) {
        configurations = coordinator.recording(slot, live: Array(live.values), configurations: configurations)
    }

    mutating func forget(_ key: ScreenSetWindowKey, everywhere: Bool) {
        live.removeValue(forKey: key)
        configurations = coordinator.forgetting(key, everywhere: everywhere, configurations: configurations)
    }

    func configuration(_ observation: ScreenSetObservation) -> ScreenSetConfiguration? {
        configurations.first { $0.fingerprint == observation.fingerprint }
    }
}
