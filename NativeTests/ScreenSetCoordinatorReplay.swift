#if AX_PROCESS_LANES_REPLAY
import ApplicationServices
import Foundation

@main
struct LaneReplay {
    static func main() {
        let lanes = AXProcessLanes()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let other = DispatchSemaphore(value: 0), next = DispatchSemaphore(value: 0)
        let pid = getpid()
        precondition(!lanes.enqueue(pid: pid, priority: .discovery) { fatalError("Own PID entered a lane") })
        precondition(lanes.enqueue(pid: pid + 1, priority: .discovery) {
            entered.signal()
            release.wait()
        })
        precondition(entered.wait(timeout: .now() + 2) == .success)
        precondition(lanes.hasPendingWork(pid: pid + 1) && !lanes.hasPendingWork(pid: pid + 2))
        precondition(lanes.enqueue(pid: pid + 1, priority: .interactive) { next.signal() })
        precondition(!lanes.enqueue(pid: pid + 1, priority: .discovery) { fatalError("Discovery exceeded its budget") })
        precondition(lanes.enqueue(pid: pid + 2, priority: .discovery) { other.signal() })
        precondition(other.wait(timeout: .now() + 2) == .success)
        precondition(next.wait(timeout: .now()) == .timedOut)
        release.signal()
        precondition(next.wait(timeout: .now() + 2) == .success)
        let crossPID = DispatchSemaphore(value: 0)
        let foreignHandle = AXUIElementCreateApplication(pid + 2)
        precondition(lanes.enqueue(pid: pid + 1, priority: .interactive) {
            precondition(!lanes.access(foreignHandle, unavailable: false) { true },
                         "A PID worker must not synchronously acquire a second PID lane")
            crossPID.signal()
        })
        precondition(crossPID.wait(timeout: .now() + 2) == .success)
        let ownHandle = AXUIElementCreateApplication(pid)
        precondition(!lanes.access(ownHandle, unavailable: false) { true })
        // Result handlers may schedule the next registration or issue control
        // immediately. Neither must race a still-reserved discovery slot.
        let handoff = AXProcessLanes { _, _ in .success }
        var delivered = false
        precondition(handoff.enqueue(pid: pid + 2, priority: .discovery, onMain: { value in
            precondition(Thread.isMainThread && value == 42)
            precondition(!handoff.hasPendingWork(pid: pid + 2))
            precondition(handoff.access(foreignHandle, unavailable: false) { true })
            delivered = true
        }) { 42 })
        let deadline = Date(timeIntervalSinceNow: 1)
        while !delivered && Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001))
        }
        precondition(delivered)
        print("AX lane replay passed: independent PIDs, same-PID serialization, load bound, own PID refusal, main handoff")
    }
}
#else
// Compiled alongside Sources/EdgeStash/Engine/ScreenSetCoordinator.swift by
// scripts/check-native-adapters.sh with injected display, session, and preference stubs.
import CoreGraphics
import EdgeStashLogic
import Foundation

struct NSScreen {
    static var screens: [NSScreen] = []
    var geometry: DisplayGeometry
    var backingScaleFactor: CGFloat = 1
}

enum DisplayCatalog {
    static func adjacencyGeometries(screens: [NSScreen] = NSScreen.screens) -> [DisplayGeometry] { screens.map(\.geometry) }
    static func builtinIdentifier() -> String? { NSScreen.screens.first { $0.geometry.id == "A" }?.geometry.id }
    static func identifier(for screen: NSScreen, screens: [NSScreen]) -> String { screen.geometry.id }
    static func displayID(for screen: NSScreen) -> CGDirectDisplayID? { nil }
    static func show(_ displays: [DisplayGeometry]) { NSScreen.screens = displays.map { NSScreen(geometry: $0) } }
}

final class ScreenSetStore {
    static let shared = ScreenSetStore()
    var storedScreenSets: [ScreenSetConfiguration] = []
}

enum StashDiagnostics {
    static let isEnabled = false
    static func record(_ event: String, _ fields: [String: Any]) {}
    static func recordFailure(
        category: FailureDiagnosticCategory,
        event: String,
        reason: String,
        appBundleID: String? = nil,
        details: [String: String] = [:],
        throttleKey: String? = nil
    ) {}
}

enum ScreenSetApplicationResult: Equatable { case succeeded, waitingForControl, waitingForPersistence, blockedSpace, failed }

// The standalone coordinator replay compiles only the coordinator adapter.
final class EnvironmentGate {
    struct State {
        var isApplying = false, isQuiet = false, isReconfiguringDisplays = false
        var blocksUserGeometry: Bool { isApplying || isQuiet || isReconfiguringDisplays }
    }
    var state = State()
    var onRequestWaitForControl: ((StashSession) -> Void)?
    var onCancelRestoration: ((StashSession) -> Void)?
    var onForgetPlacement: ((UInt32, String, Bool) -> Void)?
    var onReconcileUnannouncedTopology: (() -> Bool)?
    func releaseDesktop(_ displays: @autoclosure () -> [DisplayGeometry]) -> RescueDesktop {
        RescueDesktop(state.isReconfiguringDisplays ? [] : displays())
    }
}

final class StashSession {
    weak var environmentGate: EnvironmentGate?
    let windowID: UInt32?
    let bundleID: String
    var screenSetSlot: ScreenSetPlacement?
    var pendingScreenSetRecovery: ScreenSetRecoveryIntent?
    var pendingVisibleFallbackOrigin: CGPoint?
    var needsScreenSetRepair = false
    var awaitingWindowControl = false
    var usingSharedMinimize = false
    var minimizeReleaseAttempted = false
    var ownsWindowPresentation: Bool { usingSharedMinimize || idleVisibilityReconcilable }
    var idleVisibilityReconcilable = false
    var idleReconciles = 0
    var restoreFrame: CGRect? = CGRect(x: 80, y: 80, width: 640, height: 480)
    var rescueDisplayFrame: CGRect? = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    var outcome: ScreenSetApplicationResult = .succeeded
    var attempts = 0
    var scatters = 0
    var shutdowns = 0
    var landingOrigins: [CGPoint] = []
    var isManaged: Bool { screenSetSlot != nil }
    var isIdle: Bool { !isManaged }
    var recoveryIntent: ScreenSetRecoveryIntent? {
        pendingScreenSetRecovery ?? screenSetSlot.map { ScreenSetRecoveryIntent(placement: $0) }
    }

    init(_ slot: ScreenSetPlacement, managed: Bool) {
        windowID = slot.windowNumber
        bundleID = slot.bundleID
        screenSetSlot = managed ? slot : nil
    }

    func prepareForScreenSetChange() {}
    @discardableResult
    func reconcileIdleVisibilityDebt(retireTemporary: Bool = true, desktop: RescueDesktop? = nil) -> Bool {
        idleReconciles += 1
        if idleVisibilityReconcilable {
            usingSharedMinimize = false
            idleVisibilityReconcilable = false
            return true
        }
        return false
    }
    func shutdown(event: SessionLifecyclePolicy.Event) {
        shutdowns += 1
        screenSetSlot = nil
        usingSharedMinimize = false
    }
    func retainRecoveryIntent(_ intent: ScreenSetRecoveryIntent) { pendingScreenSetRecovery = intent; needsScreenSetRepair = true }
    func cancelPendingRecovery() {
        pendingVisibleFallbackOrigin = nil
        cancelPendingPlacement()
    }
    func cancelPendingPlacement() {
        pendingScreenSetRecovery = nil
        needsScreenSetRepair = false
        environmentGate?.onCancelRestoration?(self)
    }
    func completePendingVisibleFallback() { pendingVisibleFallbackOrigin = nil }
    func reconcileScreenSetPresentation(inspectFirst: Bool) -> ScreenSetApplicationResult {
        attempts += 1
        if outcome == .blockedSpace || outcome == .waitingForPersistence, let intent = recoveryIntent {
            retainRecoveryIntent(intent)
        }
        if outcome == .succeeded { pendingScreenSetRecovery = nil; needsScreenSetRepair = false }
        return outcome
    }
    func applyScreenSetSlot(displayID: String, edge: DisplayEdge, intent: ScreenSetRecoveryIntent) -> ScreenSetApplicationResult {
        attempts += 1
        if outcome != .waitingForControl, let windowID {
            screenSetSlot = ScreenSetPlacement(windowNumber: windowID, bundleID: bundleID,
                                              displayID: displayID, edge: edge.rawValue)
        }
        if outcome == .blockedSpace || outcome == .waitingForPersistence { retainRecoveryIntent(intent) }
        if outcome == .succeeded { pendingScreenSetRecovery = nil; needsScreenSetRepair = false }
        return outcome
    }
    static func withSharedRecoverySnapshot<T>(_ body: () -> T) -> T { body() }
    func leaveStash(to origin: CGPoint, maxSize: CGSize? = nil, preservingRecovery intent: ScreenSetRecoveryIntent?, on desktop: RescueDesktop? = nil) {
        scatters += 1
        landingOrigins.append(origin)
        pendingVisibleFallbackOrigin = awaitingWindowControl ? origin : nil
        if intent == nil { environmentGate?.onCancelRestoration?(self) }
        screenSetSlot = nil
        pendingScreenSetRecovery = intent
        needsScreenSetRepair = intent != nil
    }
    func diagnose(_ event: String, _ fields: [String: Any] = [:]) {}
}

extension ScreenSetCoordinator {
    func captureReplayBaseline(_ sessions: [StashSession]) {
        sessions.forEach { $0.environmentGate = environmentGate }
        captureBaseline(sessions: { sessions }, registerDisplayCallback: false)
    }

    func replayScatter(_ sessions: [StashSession], on displays: [DisplayGeometry]) {
        scatterLeavingStash(sessions, on: displays)
    }
    func replayApply(_ displays: [DisplayGeometry], afterWake: Bool = false) {
        DisplayCatalog.show(displays)
        beginQuiet()
        apply(snapshot: Self.metrics(), afterWake: afterWake)
        // No run loop is driven in this replay. Retries are invoked explicitly.
        retryWork?.cancel()
        retryWork = nil
    }
    var replayPending: [ScreenSetPlacement] { restorationRetry.pending }
    func replayBudget(_ key: ScreenSetWindowKey) -> Int? { restorationRetry.writeAttemptsRemaining(for: key) }
    func replayRetry() { retryRestoration(); retryWork?.cancel(); retryWork = nil }
    var replaySettleDelay: TimeInterval { settleDelay }
    var replayHasWakeBaseline: Bool { preSleepFingerprint != nil }
    func replayFireSettle(subsetGraceElapsed: Bool = false, overran: Bool = false, stallOnly: Bool = false) {
        // Inject timer delivery and elapsed timestamps, leaving every live
        // finishSettle/finishWake decision and its scheduling code unchanged.
        if subsetGraceElapsed {
            wakeSubsetSince = Date().addingTimeInterval(-ScreenSetSettlePolicy.wakeSubsetGrace)
        }
        settleScheduledAt = Date().addingTimeInterval(-settleDelay
            - ((overran || stallOnly) ? ScreenSetSettlePolicy.sleptThroughSlack + 1 : 0))
        settleSleepBaseline = overran
            ? Self.kernelSleepSeconds() - ScreenSetSettlePolicy.sleptThroughSlack - 1
            : Self.kernelSleepSeconds()
        finishSettle()
        settleWork?.cancel()
        settleWork = nil
        retryWork?.cancel()
        retryWork = nil
    }
}

@main
struct AdapterReplay {
    static func main() throws {
        var assertions = 0
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            assertions += 1
            if !condition { failures.append(message) }
        }
        let first = ScreenSetCoordinator()
        let second = ScreenSetCoordinator()
        first.captureReplayBaseline([])
        second.captureReplayBaseline([])
        first.beginQuiet()
        first.handleDisplayReconfiguration(display: 1, began: true, flags: 0)
        first.environmentGate.state.isApplying = true
        check(first.environmentGate.state.blocksUserGeometry && !second.environmentGate.state.blocksUserGeometry,
              "one engine's display transaction must not suppress the other engine")
        second.invalidate()
        check(first.environmentGate.state.isApplying && first.environmentGate.state.isQuiet
              && first.environmentGate.state.isReconfiguringDisplays,
              "invalidating another coordinator leaves every live gate flag intact")
        first.invalidate()
        let displays = ["A", "B", "C"].enumerated().map {
            DisplayGeometry(id: $0.element, frame: CGRect(x: $0.offset * 1920, y: 0, width: 1920, height: 1080))
        }
        let allSlots = displays.enumerated().map {
            ScreenSetPlacement(windowNumber: UInt32($0.offset + 1), bundleID: "adapter.test", displayID: $0.element.id, edge: 1)
        }
        let full = ScreenSetConfiguration(fingerprint: ScreenSetObservation(displays: displays).fingerprint, slots: allSlots)
        let extra = ScreenSetPlacement(windowNumber: 99, bundleID: "adapter.test", displayID: "A", edge: 2)
        var timelines = 0
        var retryTimelines = 0
        var powerTimelines = 0

        for order in [[1, 2], [2, 1]] {
            for removal in [[1, 2], [2, 1]] {
                for configuredIntermediate in [false, true] {
                    for failure in [ScreenSetApplicationResult.succeeded, .failed, .waitingForControl] {
                        for waking in [false, true] {
                            timelines += 1
                            DisplayCatalog.show(displays)
                            ScreenSetStore.shared.storedScreenSets = [full]
                            let sessions = allSlots.map { StashSession($0, managed: true) } + [StashSession(extra, managed: false)]
                            let coordinator = ScreenSetCoordinator()
                            coordinator.captureReplayBaseline(sessions)
                            let pair = [displays[0], displays[order[0]]]
                            if configuredIntermediate {
                                let relocated = ScreenSetPlacement(windowNumber: 2, bundleID: "adapter.test", displayID: "A", edge: 2)
                                ScreenSetStore.shared.storedScreenSets += [ScreenSetConfiguration(
                                    fingerprint: ScreenSetObservation(displays: pair).fingerprint, slots: [relocated, extra])]
                            }
                            let memories = ScreenSetStore.shared.storedScreenSets
                            coordinator.replayApply(displays.enumerated().filter { $0.offset != removal[0] }.map(\.element), afterWake: waking)
                            coordinator.replayApply([displays[0]], afterWake: waking)
                            sessions.forEach { $0.outcome = failure }
                            coordinator.replayApply(pair, afterWake: waking)
                            sessions.forEach { $0.outcome = .succeeded }
                            coordinator.replayApply(displays.reversed(), afterWake: waking)
                            let live = Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) })
                            check(live == Dictionary(uniqueKeysWithValues: allSlots.map { ($0.key, $0) }), "final membership case \(timelines)")
                            check(ScreenSetStore.shared.storedScreenSets == memories, "memory changed case \(timelines)")
                            check(coordinator.replayPending.isEmpty, "stale intermediate retry case \(timelines)")
                            check(sessions.allSatisfy { $0.pendingScreenSetRecovery == nil }, "stale session recovery case \(timelines)")
                            coordinator.invalidate()
                        }
                    }
                }
            }
        }

        // Last display arrives while an earlier restore is waiting for control.
        // Only discovery should resume it; duplicates must retain its budget,
        // and retry completion must not reapply successful sibling windows.
        for order in [[1, 2], [2, 1]] {
            DisplayCatalog.show([displays[0]])
            ScreenSetStore.shared.storedScreenSets = [full]
            let sessions = allSlots.map { StashSession($0, managed: false) }
            let coordinator = ScreenSetCoordinator()
            coordinator.captureReplayBaseline(sessions)
            coordinator.replayApply([displays[0], displays[order[0]]])
            sessions[order[0]].outcome = .waitingForControl
            coordinator.replayApply(displays, afterWake: true)
            let key = allSlots[order[0]].key
            check(coordinator.replayPending == [allSlots[order[0]]], "only final unavailable control waits")
            for _ in 0..<4 { coordinator.replayApply(displays) }
            check(coordinator.replayBudget(key) == 4, "duplicate notifications spend no waiting write budget")
            let siblingAttempts = sessions.enumerated().filter { $0.offset != order[0] }.map { $0.element.attempts }
            sessions[order[0]].outcome = .succeeded
            coordinator.controlBecameReady(sessions[order[0]])
            coordinator.replayRetry()
            check(Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) })
                == Dictionary(uniqueKeysWithValues: allSlots.map { ($0.key, $0) }), "ready control restores final membership")
            check(siblingAttempts == sessions.enumerated().filter { $0.offset != order[0] }.map { $0.element.attempts }, "retry leaves successful siblings alone")
            check(coordinator.replayPending.isEmpty, "successful control retry clears its queue")
            retryTimelines += 1
            coordinator.invalidate()
        }

        // Exercise the real power/settle entry points, not just apply(). Empty
        // enumeration, rapid arrival, and an intermediate subset that survives
        // the wake grace all end at the same remembered three-screen target.
        for order in [[1, 2], [2, 1]] {
            for systemSleep in [false, true] {
                for slow in [false, true] {
                    powerTimelines += 1
                    DisplayCatalog.show(displays)
                    ScreenSetStore.shared.storedScreenSets = [full]
                    let sessions = allSlots.map { StashSession($0, managed: true) }
                    let coordinator = ScreenSetCoordinator()
                    coordinator.captureReplayBaseline(sessions)
                    coordinator.noteScreensDidSleep()
                    if systemSleep { coordinator.noteWillSleep() }
                    DisplayCatalog.show([])
                    coordinator.noteDidWake(sessions: { sessions }, systemWake: systemSleep)
                    coordinator.replayFireSettle()
                    check(coordinator.replayHasWakeBaseline && coordinator.environmentGate.state.isQuiet,
                          "empty enumeration retains the wake baseline case \(powerTimelines)")
                    DisplayCatalog.show([displays[0]])
                    coordinator.noteTopologyChanged { sessions }
                    coordinator.replayFireSettle()
                    check(sessions.allSatisfy { $0.scatters == 0 }, "wake grace scatters no windows")
                    if slow {
                        coordinator.replayFireSettle(subsetGraceElapsed: true)
                        check(sessions[1].scatters == 1 && sessions[2].scatters == 1,
                              "expired grace makes genuinely absent display windows usable")
                    }
                    DisplayCatalog.show([displays[0], displays[order[0]]])
                    coordinator.noteTopologyChanged { sessions }
                    if slow { coordinator.replayFireSettle() }
                    DisplayCatalog.show(displays.reversed())
                    coordinator.noteTopologyChanged { sessions }
                    coordinator.replayFireSettle()
                    check(Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) })
                        == Dictionary(uniqueKeysWithValues: allSlots.map { ($0.key, $0) }),
                          "power timeline restores the configured final membership case \(powerTimelines)")
                    check(ScreenSetStore.shared.storedScreenSets == [full], "power timeline never overwrites memory")
                    check(!coordinator.environmentGate.state.isQuiet && !coordinator.replayHasWakeBaseline,
                          "complete final enumeration ends wake")
                    if !slow { check(sessions.allSatisfy { $0.scatters == 0 }, "rapid enumeration never releases a stash") }
                    coordinator.invalidate()
                }
            }
        }

        for order in [[1, 2], [2, 1]] {
            DisplayCatalog.show(displays)
            ScreenSetStore.shared.storedScreenSets = [full]
            let sessions = allSlots.map { StashSession($0, managed: true) }
            let coordinator = ScreenSetCoordinator()
            coordinator.captureReplayBaseline(sessions)
            DisplayCatalog.show([displays[0], displays[order[0]]])
            coordinator.noteTopologyChanged { sessions }
            check(coordinator.replaySettleDelay == ScreenSetSettlePolicy.stabilityInterval
                + ScreenSetSettlePolicy.shrinkSleepGrace, "unplug uses the shrink grace")
            // Enumeration changes before its timer fires, without another
            // delivered notification. The timer must observe and reschedule.
            DisplayCatalog.show([displays[0]])
            coordinator.replayFireSettle()
            check(sessions.allSatisfy { $0.scatters == 0 } && coordinator.environmentGate.state.isQuiet,
                  "changed observation reschedules instead of applying stale enumeration")
            DisplayCatalog.show(displays)
            coordinator.noteTopologyChanged { sessions }
            coordinator.replayFireSettle(overran: true)
            check(coordinator.replayHasWakeBaseline && coordinator.environmentGate.state.isQuiet,
                  "a timer delivered after a sleep-length overrun starts wake reconciliation")
            coordinator.replayFireSettle()
            check(sessions.allSatisfy { $0.isManaged && $0.scatters == 0 },
                  "rescheduled full enumeration preserves every stash")
            powerTimelines += 1
            coordinator.invalidate()
        }

        // Use real elapsed wall time for one failed-write budget: initial plus
        // the actual 1/2/4-second retries. No timestamp or retry state is patched.
        DisplayCatalog.show([displays[0]])
        ScreenSetStore.shared.storedScreenSets = [full]
        let failedSessions = allSlots.map { StashSession($0, managed: false) }
        let failedCoordinator = ScreenSetCoordinator()
        failedCoordinator.captureReplayBaseline(failedSessions)
        failedSessions[1].outcome = .failed
        failedCoordinator.replayApply(displays)
        let failedKey = allSlots[1].key
        check(failedCoordinator.replayBudget(failedKey) == 3, "initial rejected write spends one attempt")
        for (delay, remaining) in [(1.05, 2), (2.05, 1), (4.05, 0)] {
            for _ in 0..<3 { failedCoordinator.replayApply(displays) }
            Thread.sleep(forTimeInterval: delay)
            failedCoordinator.replayRetry()
            check(failedCoordinator.replayBudget(failedKey) == remaining, "timed retry budget advances to \(remaining)")
        }
        check(failedCoordinator.replayPending.isEmpty && failedSessions[1].screenSetSlot == nil,
              "exhausted write leaves a visible fallback and no additional retry")
        check(failedSessions[0].attempts == 1 && failedSessions[2].attempts == 1,
              "failed-write retries do not repeat successful sibling writes")
        check(ScreenSetStore.shared.storedScreenSets == [full], "retry exhaustion preserves the complete memory")
        failedSessions[1].outcome = .succeeded
        failedCoordinator.replayApply([displays[0]])
        failedCoordinator.replayApply(displays)
        check(failedSessions.allSatisfy(\.isManaged), "a later screen-set return can restore the retained exhausted target")
        retryTimelines += 1
        failedCoordinator.invalidate()


        // Exercise blockedSpace and waitingForPersistence outcomes through the coordinator.
        var reliabilityTimelines = 0
        for outcome in [ScreenSetApplicationResult.blockedSpace, .waitingForPersistence] {
            for retained in [false, true] {
                DisplayCatalog.show(retained ? displays : [displays[0]])
                ScreenSetStore.shared.storedScreenSets = [full]
                let sessions = allSlots.map { StashSession($0, managed: retained) }
                let coordinator = ScreenSetCoordinator()
                coordinator.captureReplayBaseline(sessions)
                sessions[1].outcome = outcome
                coordinator.replayApply(displays, afterWake: retained)
                let key = allSlots[1].key
                check(sessions[1].attempts == 1 && coordinator.replayBudget(key) == 3,
                      "new outcome spends exactly one initial attempt: \(outcome), retained=\(retained)")
                check(sessions[1].pendingScreenSetRecovery?.placement == allSlots[1]
                    && sessions[1].screenSetSlot == allSlots[1] && sessions[1].scatters == 0,
                      "new outcome preserves logical membership/intent without scatter")
                let siblings = [sessions[0].attempts, sessions[2].attempts]
                for _ in 0..<3 { coordinator.replayApply(displays) }
                check(sessions[1].attempts == 1 && coordinator.replayBudget(key) == 3,
                      "duplicate observations cannot spend the new outcome's retry budget")
                if retained {
                    for (delay, remaining) in [(1.05, 2), (2.05, 1), (4.05, 0)] {
                        Thread.sleep(forTimeInterval: delay)
                        coordinator.replayRetry()
                        check(coordinator.replayBudget(key) == remaining && sessions[1].scatters == 0,
                              "blocked/persistence retry consumes bounded budget without desktop fallback")
                    }
                    check(sessions[1].attempts == 4 && coordinator.replayPending.isEmpty
                        && sessions[1].pendingScreenSetRecovery?.placement == allSlots[1],
                          "exhaustion retains intent with no extra scheduled retry")
                    check(ScreenSetStore.shared.storedScreenSets == [full], "exhaustion keeps configured memory")
                    sessions[1].outcome = .succeeded
                    coordinator.replayApply([displays[0]])
                    coordinator.replayApply(displays)
                    check(Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) })
                        == Dictionary(uniqueKeysWithValues: allSlots.map { ($0.key, $0) })
                        && sessions.allSatisfy { $0.pendingScreenSetRecovery == nil }
                        && coordinator.replayPending.isEmpty && coordinator.replayBudget(key) == nil,
                          "later configured return restores exact placement and clears exhausted intent/budget")
                } else {
                    sessions[1].outcome = .succeeded
                    Thread.sleep(forTimeInterval: 1.05)
                    coordinator.replayRetry()
                    check(coordinator.replayPending.isEmpty && coordinator.replayBudget(key) == nil
                        && sessions[1].pendingScreenSetRecovery == nil,
                          "successful retry clears new outcome queue and retained intent")
                    check([sessions[0].attempts, sessions[2].attempts] == siblings && sessions[1].scatters == 0,
                          "new outcome retry leaves successful siblings and hidden target in place")
                }
                reliabilityTimelines += 1
                coordinator.invalidate()
            }
        }
        for hasIntent in [false, true] {
            DisplayCatalog.show(displays)
            ScreenSetStore.shared.storedScreenSets = [full]
            let session = StashSession(allSlots[0], managed: false)
            session.usingSharedMinimize = true
            if hasIntent { session.retainRecoveryIntent(ScreenSetRecoveryIntent(placement: allSlots[0])) }
            let coordinator = ScreenSetCoordinator()
            coordinator.captureReplayBaseline([session])
            coordinator.controlBecameReady(session)
            check(session.shutdowns == (hasIntent ? 0 : 1) && !session.isManaged,
                  "ready control releases only a failed capture's debt and cannot recapture")
            check(hasIntent ? session.pendingScreenSetRecovery != nil : !session.usingSharedMinimize,
                  "ready control preserves a real recovery intent instead of releasing it")
            reliabilityTimelines += 1
            coordinator.invalidate()
        }

        // Field regression: retries become due separately, so scatter must
        // retain destinations outside any one invocation's temporary array.
        DisplayCatalog.show(displays)
        let scattered = allSlots.map { StashSession($0, managed: true) }
        let scatterCoordinator = ScreenSetCoordinator()
        scatterCoordinator.captureReplayBaseline(scattered)
        scatterCoordinator.replayScatter(scattered, on: displays)
        let initialOrigins = scattered.compactMap { $0.landingOrigins.first }
        for index in [0, 1, 2, 2, 1, 2] {
            scatterCoordinator.replayScatter([scattered[index]], on: displays.reversed())
            check(scattered[index].landingOrigins.last == initialOrigins[index],
                  "separate retry batch retains each window's fallback")
        }
        check(Set(initialOrigins.map { "\($0.x),\($0.y)" }).count == 3,
              "initial scatter assigns distinct origins")
        scatterCoordinator.replayScatter(scattered, on: [displays[0]])
        let remainingOrigins = scattered.compactMap { $0.landingOrigins.last }
        check(Set(remainingOrigins.map { "\($0.x),\($0.y)" }).count == 3
              && remainingOrigins.allSatisfy { displays[0].frame.contains($0) },
              "display drop discards stale fallback coordinates and scatters on the remaining desktop")
        scatterCoordinator.invalidate()
        reliabilityTimelines += 1

        // MARK: screen_set live partial-edge reflow and increment repair.
        let owner = DisplayGeometry(id: "A", frame: CGRect(x: 0, y: 0, width: 1440, height: 1080))
        let top = DisplayGeometry(id: "B", frame: CGRect(x: 1440, y: 0, width: 1000, height: 400))
        let moved = DisplayGeometry(id: "B", frame: CGRect(x: 1440, y: 500, width: 1000, height: 400))
        let added = DisplayGeometry(id: "C", frame: CGRect(x: 1440, y: 500, width: 1000, height: 580))
        let original = [owner, top]
        for next in [[owner, moved], [owner, top, added]] {
            DisplayCatalog.show(original)
            let lower = ScreenSetPlacement(windowNumber: 200, bundleID: "segments.test", displayID: "A", edge: 2)
            let upper = ScreenSetPlacement(windowNumber: 201, bundleID: "segments.test", displayID: "A", edge: 2)
            ScreenSetStore.shared.storedScreenSets = [ScreenSetConfiguration(
                fingerprint: ScreenSetObservation(displays: original).fingerprint, slots: [lower, upper])]
            let lowerSession = StashSession(lower, managed: true), upperSession = StashSession(upper, managed: true)
            lowerSession.restoreFrame = CGRect(x: 940, y: 550, width: 500, height: 300)
            upperSession.restoreFrame = CGRect(x: 940, y: 50, width: 500, height: 200)
            let coordinator = ScreenSetCoordinator()
            coordinator.captureReplayBaseline([lowerSession, upperSession])
            coordinator.replayApply(next)
            check(lowerSession.attempts == 1 && lowerSession.scatters == 0 && lowerSession.isManaged,
                  "changed occupied edge segment reaches the live session repair exactly once")
            if next.count == 3 {
                check(upperSession.attempts == 0, "increment leaves a sibling on the unchanged segment untouched")
            }
            let attempts = [lowerSession.attempts, upperSession.attempts]
            coordinator.replayApply(next)
            check([lowerSession.attempts, upperSession.attempts] == attempts, "duplicate layout does not repeat segment repair")
            coordinator.replayApply(original)
            check(lowerSession.attempts == 2 && lowerSession.isManaged, "reverse segment change repairs without losing membership")
            coordinator.invalidate()
        }

        // MARK: screen_set live unconfigured commutativity, increment retry preservation, and stall immunity.
        do {
            var intermediateMaps: [[ScreenSetWindowKey: ScreenSetPlacement]] = []
            for removalPath in [[[0, 1], [0]], [[0, 2], [0]], [[0]]] {
                DisplayCatalog.show(displays)
                ScreenSetStore.shared.storedScreenSets = [full]
                let sessions = allSlots.map { StashSession($0, managed: true) }
                let coordinator = ScreenSetCoordinator()
                coordinator.captureReplayBaseline(sessions)
                for indices in removalPath {
                    coordinator.replayApply(indices.map { displays[$0] })
                }
                coordinator.replayApply([displays[0], displays[1]])
                intermediateMaps.append(Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) }))
                coordinator.replayApply(displays)
                let finalLive = Dictionary(uniqueKeysWithValues: sessions.compactMap(\.screenSetSlot).map { ($0.key, $0) })
                check(finalLive == Dictionary(uniqueKeysWithValues: allSlots.map { ($0.key, $0) }),
                      "live coordinator restores full set after unconfigured intermediate")
                coordinator.invalidate()
            }
            check(intermediateMaps.count == 3 && intermediateMaps[0] == intermediateMaps[1] && intermediateMaps[1] == intermediateMaps[2],
                  "live coordinator unconfigured {A,B} is identical across C->B, B->C, and simultaneous BC unplug orders")
            reliabilityTimelines += 1

            // Main-thread stall with zero kernel sleep delta must apply normally instead of triggering wake reconciliation.
            DisplayCatalog.show(displays)
            ScreenSetStore.shared.storedScreenSets = [full]
            let stallSessions = allSlots.map { StashSession($0, managed: true) }
            let stallCoordinator = ScreenSetCoordinator()
            stallCoordinator.captureReplayBaseline(stallSessions)
            stallCoordinator.noteTopologyChanged { stallSessions }
            stallCoordinator.replayFireSettle(overran: false, stallOnly: true)
            check(!stallCoordinator.replayHasWakeBaseline && !stallCoordinator.environmentGate.state.isQuiet,
                  "main-thread stall without kernel sleep delta does not trigger false wake reconciliation")
            stallCoordinator.invalidate()
            reliabilityTimelines += 1

            // A briefly reconnected target can disappear again while AX is still unavailable.
            DisplayCatalog.show(displays)
            ScreenSetStore.shared.storedScreenSets = [full]
            let waiting = StashSession(allSlots[1], managed: true)
            waiting.awaitingWindowControl = true
            waiting.outcome = .waitingForControl
            let fallbackCoordinator = ScreenSetCoordinator()
            fallbackCoordinator.captureReplayBaseline([waiting])
            fallbackCoordinator.replayApply([displays[0], displays[2]])
            fallbackCoordinator.replayApply(displays)
            check(waiting.pendingScreenSetRecovery?.placement.displayID == "B", "returning B has a pending target")
            fallbackCoordinator.replayApply([displays[2]])
            check(waiting.pendingScreenSetRecovery == nil && waiting.pendingVisibleFallbackOrigin.map(displays[2].visibleFrame.contains) == true,
                  "canceling a departed target keeps the landing for the surviving display")
            fallbackCoordinator.invalidate()
            reliabilityTimelines += 1

            // Quiet increment preserves surviving-display pending retries.
            DisplayCatalog.show([displays[0]])
            ScreenSetStore.shared.storedScreenSets = []
            let retrySessions = [StashSession(allSlots[0], managed: true), StashSession(allSlots[1], managed: false)]
            let incCoordinator = ScreenSetCoordinator()
            incCoordinator.captureReplayBaseline(retrySessions)
            retrySessions[0].outcome = .waitingForControl
            incCoordinator.waitForControl(of: retrySessions[0])
            incCoordinator.replayApply([displays[0], displays[1]])
            check(incCoordinator.replayPending.contains(where: { $0.key == allSlots[0].key }),
                  "quiet increment preserves surviving-display pending retries")
            incCoordinator.invalidate()
            reliabilityTimelines += 1

            // Rebinding reconciles debt but cannot manufacture a new release attempt.
            DisplayCatalog.show([displays[0]])
            let debtSession = StashSession(allSlots[0], managed: false)
            debtSession.usingSharedMinimize = true
            debtSession.idleVisibilityReconcilable = true
            let debtCoordinator = ScreenSetCoordinator()
            debtCoordinator.captureReplayBaseline([debtSession])
            debtCoordinator.controlBecameReady(debtSession)
            check(debtSession.idleReconciles == 1 && !debtSession.usingSharedMinimize && debtSession.shutdowns == 0,
                  "controlBecameReady reconciles idle visibility debt when window is already visible without forcing shutdown")
            debtSession.usingSharedMinimize = true
            debtSession.idleVisibilityReconcilable = false
            debtSession.minimizeReleaseAttempted = true
            for _ in 0..<3 { debtCoordinator.controlBecameReady(debtSession) }
            check(debtSession.idleReconciles == 4 && debtSession.usingSharedMinimize && debtSession.shutdowns == 0,
                  "repeated rebinds leave an unconfirmed release outstanding without new inverse writes")
            debtSession.pendingVisibleFallbackOrigin = CGPoint(x: 42, y: 64)
            debtCoordinator.environmentGate.state.isQuiet = true
            debtCoordinator.controlBecameReady(debtSession)
            check(debtSession.pendingVisibleFallbackOrigin != nil, "rebind cannot touch a frozen desktop")
            debtCoordinator.environmentGate.state.isQuiet = false
            debtCoordinator.controlBecameReady(debtSession)
            check(debtSession.pendingVisibleFallbackOrigin == nil, "a pending first landing resumes after rebind")
            debtCoordinator.invalidate()
            reliabilityTimelines += 1
        }
        if !failures.isEmpty {
            for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            exit(1)
        }
        print("PASS: screen-set coordinator replay (\(assertions) assertions).")
    }
}
#endif
