import Foundation

/// Keep fallback destinations across independently due retry batches. Starting
/// a fresh scatter for each one-window batch stacks all windows at (80, 80).
/// A changed desktop invalidates coordinates, but duplicate observations do not.
public struct ScreenSetFallbackLayout {
    private var displays: [DisplayGeometry] = []
    private var origins: [ScreenSetWindowKey: CGPoint] = [:]
    public init() {}
    public mutating func remove(_ key: ScreenSetWindowKey) { origins.removeValue(forKey: key) }

    public mutating func origin(for key: ScreenSetWindowKey, size: CGSize,
                                on connected: [DisplayGeometry]) -> CGPoint? {
        let sorted = connected.sorted { $0.id < $1.id }
        if sorted != displays { displays = sorted; origins.removeAll() }
        guard !displays.isEmpty else { return nil }
        if let saved = origins[key] { return saved }
        let used = Set(origins.values.map { Coordinate(x: $0.x, y: $0.y) })
        let start = origins.count % displays.count
        for offset in displays.indices {
            let display = displays[(start + offset) % displays.count]
            let usable = display.visibleFrame
            let clampedSize = CGSize(width: min(size.width, usable.width), height: min(size.height, usable.height))
            let candidates = ScreenSetPolicy.scatterOrigins(count: used.count + 1,
                                                            on: usable, windowSize: clampedSize)
            if let point = candidates.first(where: { !used.contains(Coordinate(x: $0.x, y: $0.y)) }) {
                origins[key] = point
                return point
            }
        }
        // Oversized windows may have only one fully fitting origin. Keep the
        // title-bar origin on the usable desktop and distinct even if content clips.
        for display in displays {
            let usable = display.visibleFrame
            let columns = max(1, Int(usable.width))
            for index in 0...used.count {
                let point = CGPoint(x: usable.minX + CGFloat(index % columns),
                                    y: usable.minY + CGFloat(index / columns))
                if usable.contains(point), !used.contains(Coordinate(x: point.x, y: point.y)) {
                    origins[key] = point
                    return point
                }
            }
        }
        return nil
    }

    private struct Coordinate: Hashable { var x: CGFloat; var y: CGFloat }
}

/// AX and app discovery can lag a settled display observation. Retry only the
/// failed targets, at 1/2/4 seconds, then leave the usable fallback and memory.
/// A new environment replaces this queue; deliberate capture/death cancels a key.
public struct ScreenSetRestorationRetry {
    private var failures: [ScreenSetWindowKey: (intent: ScreenSetRecoveryIntent, count: Int, dueAt: Date?, waiting: Bool)] = [:]
    private static let delays: [TimeInterval] = [1, 2, 4]

    public init() {}

    /// A repeated observation in the same selected memory, or a quiet increment
    /// that leaves surviving displays intact, preserves pending targets without
    /// spending their timed retry attempts early. A changed target is a new
    /// placement and can be attempted immediately.
    public mutating func beginApplication(
        restoring slots: [ScreenSetPlacement],
        retainingPending: Bool,
        preservingDisplayIDs: Set<String>? = nil
    ) -> [ScreenSetPlacement] {
        if !retainingPending {
            if let preservingDisplayIDs {
                failures = failures.filter { preservingDisplayIDs.contains($0.value.intent.placement.displayID) }
            } else {
                failures.removeAll()
            }
        }
        return slots.filter { slot in
            guard let failed = failures[slot.key] else { return true }
            return !failed.intent.placement.sameAnchor(as: slot)
        }.sorted { ($0.bundleID, $0.windowNumber) < ($1.bundleID, $1.windowNumber) }
    }

    public var pending: [ScreenSetPlacement] {
        failures.values.filter { $0.dueAt != nil || $0.waiting }.map { $0.intent.placement }.sorted {
            ($0.bundleID, $0.windowNumber) < ($1.bundleID, $1.windowNumber)
        }
    }

    public func due(now: Date = Date()) -> [ScreenSetPlacement] {
        pending.filter { slot in
            guard let entry = failures[slot.key], !entry.waiting else { return false }
            return entry.dueAt.map { $0 <= now } == true
        }
    }

    public func nextDelay(now: Date = Date()) -> TimeInterval? {
        failures.values.filter { !$0.waiting }.compactMap(\.dueAt).min().map { max(0, $0.timeIntervalSince(now)) }
    }

    public func intent(for key: ScreenSetWindowKey) -> ScreenSetRecoveryIntent? { failures[key]?.intent }

    public func writeAttemptsRemaining(for key: ScreenSetWindowKey) -> Int? {
        failures[key].map { max(0, Self.delays.count + 1 - $0.count) }
    }

    public mutating func waitForControl(_ slot: ScreenSetPlacement, intent: ScreenSetRecoveryIntent, now: Date = Date()) {
        let previous = failures[slot.key].flatMap { $0.intent.placement.sameAnchor(as: slot) ? $0 : nil }
        let count = previous?.count ?? 0
        failures[slot.key] = (previous?.intent ?? intent, count, previous?.dueAt, count <= Self.delays.count)
    }

    /// Only the existing read-only discovery pass wakes a control wait. This
    /// resumes its budget, including the initial attempt; it does not rearm an
    /// exhausted target or create an extra polling clock.
    @discardableResult
    public mutating func controlBecameReady(_ key: ScreenSetWindowKey, now: Date = Date()) -> Bool {
        guard var entry = failures[key], entry.waiting, entry.count <= Self.delays.count else { return false }
        entry.waiting = false
        entry.dueAt = max(entry.dueAt ?? now, now)
        failures[key] = entry
        return true
    }

    public mutating func failed(_ slot: ScreenSetPlacement, intent: ScreenSetRecoveryIntent? = nil, now: Date = Date()) {
        let previous = failures[slot.key].flatMap { $0.intent.placement.sameAnchor(as: slot) ? $0 : nil }
        let count = previous?.count ?? 0
        let nextCount = count + 1
        let dueAt = nextCount <= Self.delays.count
            ? now.addingTimeInterval(Self.delays[nextCount - 1]) : nil
        failures[slot.key] = (intent ?? previous?.intent ?? ScreenSetRecoveryIntent(placement: slot), nextCount, dueAt, false)
    }

    @discardableResult
    public mutating func remove(_ key: ScreenSetWindowKey) -> Bool {
        failures.removeValue(forKey: key) != nil
    }
}

/// Screen power notifications are independent of system sleep. Only a real
/// system sleep authorizes retaining the missing built-in display on wake.
public struct ScreenSetPowerState {
    public private(set) var systemSleeping = false
    public private(set) var screensSleeping = false
    public private(set) var isWaking = false
    public private(set) var preservesClosedLid = false
    public var blocksEnumeration: Bool { systemSleeping || screensSleeping }

    public init() {}

    public mutating func systemWillSleep() {
        systemSleeping = true
        isWaking = false
        preservesClosedLid = true
    }

    public mutating func screensDidSleep() {
        screensSleeping = true
        isWaking = false
    }

    public mutating func didWake(systemWake: Bool) {
        systemSleeping = false
        screensSleeping = false
        isWaking = true
        preservesClosedLid = preservesClosedLid || systemWake
    }

    public mutating func settled() { self = ScreenSetPowerState() }
}

public enum ScreenSetSettleDecision: Equatable {
    /// Topology blips while the Mac is asleep must not classify as unplug.
    case ignoreSleepBlip
    /// The fingerprint moved again; wait for another quiet interval.
    case reschedule
    /// The timer fired after a wall-clock jump, so the Mac slept through it.
    case sleptThrough
    /// The observation has been stable long enough to classify.
    case apply
}

/// Screen-set notifications are not atomic. Unplug walks 3→2→1, wake
/// enumerates 1 then 3, and lid-sleep often reconfigures displays before
/// `willSleep`. Classify only after the fingerprint is quiet, and treat a
/// timer that overran as sleep rather than drop.
public enum ScreenSetSettlePolicy {
    /// Quiet interval after the last observation for grow, scale, and rearrange.
    public static let stabilityInterval: TimeInterval = 1.0
    /// Extra hold on a shrink so a late `willSleep` / screens-did-sleep can
    /// still freeze the set. A meeting unplug waits this long, then drops.
    public static let shrinkSleepGrace: TimeInterval = 2.0
    /// After wake, wait until enumeration stops before comparing to pre-sleep.
    public static let wakeStabilityInterval: TimeInterval = 2.0
    /// Extra hold when wake is still a subset of the pre-sleep set, so a
    /// dock that enumerates slowly is not treated as unplug.
    public static let wakeSubsetGrace: TimeInterval = 4.0
    /// A settle timer that fires this far past its delay slept through.
    public static let sleptThroughSlack: TimeInterval = 2.0
    /// AX moved can beat the screen-parameter notification. Hold a would-be
    /// user-leave until that notification has had a chance to quiet the set.
    public static let geometryDetachDeferral: TimeInterval = 0.8

    public static func delay(wakePass: Bool, isShrinkFromCommitted: Bool) -> TimeInterval {
        if wakePass { return wakeStabilityInterval }
        if isShrinkFromCommitted { return stabilityInterval + shrinkSleepGrace }
        return stabilityInterval
    }

    public static func isShrink(committedIDs: Set<String>?, currentIDs: Set<String>) -> Bool {
        guard let committedIDs else { return false }
        return currentIDs.isSubset(of: committedIDs) && currentIDs.count < committedIDs.count
    }

    public static func sleptThrough(
        elapsed: TimeInterval,
        scheduledDelay: TimeInterval,
        kernelSleepDelta: TimeInterval? = nil
    ) -> Bool {
        if let kernelSleepDelta {
            return kernelSleepDelta >= sleptThroughSlack
        }
        return elapsed > scheduledDelay + sleptThroughSlack
    }

    public static func decision(
        sleepingAndNotWakePass: Bool,
        currentMatchesLastObserved: Bool,
        elapsedSinceScheduled: TimeInterval,
        scheduledDelay: TimeInterval,
        kernelSleepDelta: TimeInterval? = nil
    ) -> ScreenSetSettleDecision {
        if sleepingAndNotWakePass { return .ignoreSleepBlip }
        if sleptThrough(elapsed: elapsedSinceScheduled, scheduledDelay: scheduledDelay, kernelSleepDelta: kernelSleepDelta) {
            return .sleptThrough
        }
        if !currentMatchesLastObserved { return .reschedule }
        return .apply
    }

    public static func wakeMatchesPreSleep(
        preSleep: ScreenSetFingerprint?,
        current: ScreenSetFingerprint
    ) -> Bool {
        preSleep == current
    }

    /// Only the built-in display left the pre-sleep set. Lid still closed
    /// after sleep is this, not unplug.
    public static func onlyBuiltinMissing(
        preSleepIDs: Set<String>,
        currentIDs: Set<String>,
        builtinID: String?
    ) -> Bool {
        guard let builtinID, preSleepIDs.contains(builtinID) else { return false }
        let departed = preSleepIDs.subtracting(currentIDs)
        return departed == [builtinID] && currentIDs.isSubset(of: preSleepIDs)
    }

    public static func wakeDecision(
        preSleepIDs: Set<String>?,
        currentIDs: Set<String>,
        currentIsConfigured: Bool,
        onlyBuiltinMissing: Bool,
        subsetHoldElapsed: TimeInterval
    ) -> ScreenSetWakeDecision {
        guard let preSleepIDs else { return .applyClassified }
        if preSleepIDs == currentIDs { return .sameSet }
        let isShrink = currentIDs.isSubset(of: preSleepIDs) && currentIDs.count < preSleepIDs.count
        let isGrow = currentIDs.isSuperset(of: preSleepIDs) && currentIDs.count > preSleepIDs.count
        if isGrow {
            return currentIsConfigured ? .restoreConfigured : .increment
        }
        if isShrink {
            if subsetHoldElapsed < wakeSubsetGrace { return .waitLonger }
            // Clamshell sleep keeps the built-in placement. A genuinely
            // unplugged external must become usable after enumeration settles.
            return onlyBuiltinMissing ? .keepPreSleep : .applyClassified
        }
        if currentIsConfigured { return .restoreConfigured }
        return .applyClassified
    }
}

public enum ScreenSetWakeDecision: Equatable {
    case sameSet
    /// Still a subset of pre-sleep; wait for more displays or the grace to end.
    case waitLonger
    /// Lid still closed: commit the smaller live set without scattering.
    case keepPreSleep
    case restoreConfigured
    case increment
    case applyClassified
}
