import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum FailureDiagnosticCategory: String, CaseIterable, Codable, Hashable, Sendable {
    case captureRejected
    case shortcutFailed
    case outerParkRejected
    case outerParkFallbackMinimize
    case seamRevealFailed
    case axError
    case axLaneBusy
    case inputMonitorDegraded
    case recoveryFailed
    case persistenceFailed
}

/// Enforces INV-4 privacy boundaries on diagnostic failure records:
/// no window titles, document names, file paths, aliases, keystrokes, or pixels.
public enum FailureDiagnosticSanitizer {
    public static let maxDetailPairs = 16
    public static let maxKeyLength = 48
    public static let maxValueLength = 160

    private static let forbiddenKeyTokens = [
        "title",
        "document",
        "filename",
        "filepath",
        "path",
        "alias",
        "keystroke",
        "chord",
        "keycode",
        "keytext",
        "screenshot",
        "pixel",
        "clipboard"
    ]

    public static func isAllowedKey(_ key: String) -> Bool {
        let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return !forbiddenKeyTokens.contains { lower.contains($0) }
    }

    public static func sanitizeText(_ raw: String, maxLength: Int = maxValueLength) -> String {
        let folded = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard folded.count > maxLength else { return folded }
        return String(folded.prefix(max(0, maxLength - 3))) + "..."
    }

    public static func sanitizeDetails(_ raw: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in raw.keys.sorted() {
            guard result.count < maxDetailPairs else { break }
            guard isAllowedKey(key) else { continue }
            let cleanKey = sanitizeText(key, maxLength: maxKeyLength)
            guard !cleanKey.isEmpty, isAllowedKey(cleanKey) else { continue }
            result[cleanKey] = sanitizeText(raw[key] ?? "", maxLength: maxValueLength)
        }
        return result
    }
}

public struct FailureDiagnosticEntry: Equatable, Codable, Identifiable, Sendable {
    public let id: UInt64
    public let timestampISO8601: String
    public let uptime: TimeInterval
    public let category: FailureDiagnosticCategory
    public let event: String
    public let reason: String
    public let appBundleID: String?
    public let details: [String: String]

    public init(
        id: UInt64,
        timestampISO8601: String,
        uptime: TimeInterval,
        category: FailureDiagnosticCategory,
        event: String,
        reason: String,
        appBundleID: String? = nil,
        details: [String: String] = [:]
    ) {
        self.id = id
        self.timestampISO8601 = FailureDiagnosticSanitizer.sanitizeText(timestampISO8601, maxLength: 64)
        self.uptime = uptime.isFinite ? uptime : 0
        self.category = category
        self.event = FailureDiagnosticSanitizer.sanitizeText(event, maxLength: 80)
        self.reason = FailureDiagnosticSanitizer.sanitizeText(reason, maxLength: 120)
        let cleanApp = appBundleID.map { FailureDiagnosticSanitizer.sanitizeText($0, maxLength: 120) }
        self.appBundleID = (cleanApp?.isEmpty == false) ? cleanApp : nil
        self.details = FailureDiagnosticSanitizer.sanitizeDetails(details)
    }
}

public struct FailureDiagnosticSummary: Equatable, Sendable {
    public let totalCount: Int
    public let droppedCount: Int
    public let countsByCategory: [FailureDiagnosticCategory: Int]
    public let countsByApp: [String: Int]
    public let latest: FailureDiagnosticEntry?

    public init(
        totalCount: Int,
        droppedCount: Int,
        countsByCategory: [FailureDiagnosticCategory: Int],
        countsByApp: [String: Int],
        latest: FailureDiagnosticEntry?
    ) {
        self.totalCount = totalCount
        self.droppedCount = droppedCount
        self.countsByCategory = countsByCategory
        self.countsByApp = countsByApp
        self.latest = latest
    }
}

/// Fixed-capacity in-memory ring buffer for failure and fallback transitions.
/// Keeps routine runtime free of disk writes while retaining enough context
/// to diagnose stashing, shortcut, recovery, and AX issues on demand.
public struct FailureDiagnosticRingBuffer: Equatable, Sendable {
    public static let defaultCapacity = 512

    public let capacity: Int
    private var storage: [FailureDiagnosticEntry] = []
    private var nextID: UInt64 = 1
    public private(set) var droppedCount: Int = 0

    public init(capacity: Int = defaultCapacity) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var entries: [FailureDiagnosticEntry] { storage }

    @discardableResult
    public mutating func append(
        timestampISO8601: String,
        uptime: TimeInterval,
        category: FailureDiagnosticCategory,
        event: String,
        reason: String,
        appBundleID: String? = nil,
        details: [String: String] = [:]
    ) -> FailureDiagnosticEntry {
        let entry = FailureDiagnosticEntry(
            id: nextID,
            timestampISO8601: timestampISO8601,
            uptime: uptime,
            category: category,
            event: event,
            reason: reason,
            appBundleID: appBundleID,
            details: details
        )
        nextID &+= 1
        if storage.count >= capacity {
            let overflow = storage.count - capacity + 1
            storage.removeFirst(overflow)
            droppedCount += overflow
        }
        storage.append(entry)
        return entry
    }

    public mutating func clear() {
        storage.removeAll(keepingCapacity: false)
        droppedCount = 0
    }

    public func recent(_ limit: Int) -> [FailureDiagnosticEntry] {
        guard limit > 0, !storage.isEmpty else { return [] }
        return Array(storage.suffix(limit).reversed())
    }

    public var summary: FailureDiagnosticSummary {
        var byCategory: [FailureDiagnosticCategory: Int] = [:]
        var byApp: [String: Int] = [:]
        for entry in storage {
            byCategory[entry.category, default: 0] += 1
            if let app = entry.appBundleID {
                byApp[app, default: 0] += 1
            }
        }
        return FailureDiagnosticSummary(
            totalCount: storage.count,
            droppedCount: droppedCount,
            countsByCategory: byCategory,
            countsByApp: byApp,
            latest: storage.last
        )
    }
}

public struct FailureDiagnosticEnvironmentSnapshot: Equatable, Sendable {
    public let appVersion: String
    public let buildNumber: String
    public let osVersion: String
    public let accessibilityTrusted: Bool
    public let spaceTransportAvailable: Bool
    public let fallbackToMinimizeWhenClamped: Bool
    public let timedFileLoggingActive: Bool
    public let displayCount: Int
    public let managedSessionCount: Int
    public let hotkeysRegistered: Int
    public let hotkeysFailed: Int
    public let inputMonitorStatus: String
    public let rescueRecordCount: Int

    public init(
        appVersion: String,
        buildNumber: String,
        osVersion: String,
        accessibilityTrusted: Bool,
        spaceTransportAvailable: Bool,
        fallbackToMinimizeWhenClamped: Bool,
        timedFileLoggingActive: Bool,
        displayCount: Int,
        managedSessionCount: Int,
        hotkeysRegistered: Int,
        hotkeysFailed: Int,
        inputMonitorStatus: String,
        rescueRecordCount: Int
    ) {
        self.appVersion = appVersion
        self.buildNumber = buildNumber
        self.osVersion = osVersion
        self.accessibilityTrusted = accessibilityTrusted
        self.spaceTransportAvailable = spaceTransportAvailable
        self.fallbackToMinimizeWhenClamped = fallbackToMinimizeWhenClamped
        self.timedFileLoggingActive = timedFileLoggingActive
        self.displayCount = displayCount
        self.managedSessionCount = managedSessionCount
        self.hotkeysRegistered = hotkeysRegistered
        self.hotkeysFailed = hotkeysFailed
        self.inputMonitorStatus = inputMonitorStatus
        self.rescueRecordCount = rescueRecordCount
    }
}

public enum FailureDiagnosticReport {
    public static func renderMarkdown(
        generatedAtISO8601: String,
        environment: FailureDiagnosticEnvironmentSnapshot,
        entries: [FailureDiagnosticEntry],
        droppedCount: Int,
        anonymizeApps: Bool = false
    ) -> String {
        let appAliases = buildAppAliases(entries: entries, anonymize: anonymizeApps)
        var lines: [String] = []
        lines.append("# EdgeStash Failure Diagnostic Report")
        lines.append("")
        lines.append("Generated: \(escapeCell(generatedAtISO8601))")
        lines.append("")
        lines.append("## Environment & Health")
        lines.append("")
        lines.append("| Field | Value |")
        lines.append("|---|---|")
        lines.append("| App Version | \(escapeCell(environment.appVersion)) (\(escapeCell(environment.buildNumber))) |")
        lines.append("| macOS | \(escapeCell(environment.osVersion)) |")
        lines.append("| Accessibility Trusted | \(environment.accessibilityTrusted ? "yes" : "no") |")
        lines.append("| Display-Space Transport | \(environment.spaceTransportAvailable ? "available" : "unavailable") |")
        lines.append("| Clamped Minimize Fallback | \(environment.fallbackToMinimizeWhenClamped ? "enabled" : "disabled") |")
        lines.append("| Timed File Logging | \(environment.timedFileLoggingActive ? "active" : "inactive") |")
        lines.append("| Displays | \(environment.displayCount) |")
        lines.append("| Managed Sessions | \(environment.managedSessionCount) |")
        lines.append("| Hotkeys Registered / Failed | \(environment.hotkeysRegistered) / \(environment.hotkeysFailed) |")
        lines.append("| Input Monitor | \(escapeCell(environment.inputMonitorStatus)) |")
        lines.append("| Pending Rescue Records | \(environment.rescueRecordCount) |")
        lines.append("| Buffered Failure Entries | \(entries.count) (dropped: \(droppedCount)) |")
        lines.append("")

        if entries.isEmpty {
            lines.append("## Summary")
            lines.append("")
            lines.append("No failure events recorded in this session.")
            lines.append("")
            return lines.joined(separator: "\n")
        }

        var countsByCategory: [FailureDiagnosticCategory: Int] = [:]
        var countsByApp: [String: Int] = [:]
        for entry in entries {
            countsByCategory[entry.category, default: 0] += 1
            if let app = entry.appBundleID {
                let label = appAliases[app] ?? app
                countsByApp[label, default: 0] += 1
            }
        }

        lines.append("## Summary by Category")
        lines.append("")
        lines.append("| Category | Count |")
        lines.append("|---|---:|")
        for (category, count) in countsByCategory.sorted(by: {
            $0.value == $1.value ? $0.key.rawValue < $1.key.rawValue : $0.value > $1.value
        }) {
            lines.append("| `\(category.rawValue)` | \(count) |")
        }
        lines.append("")

        if !countsByApp.isEmpty {
            lines.append("## Summary by App")
            lines.append("")
            lines.append("| App | Count |")
            lines.append("|---|---:|")
            for (app, count) in countsByApp.sorted(by: {
                $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value
            }) {
                lines.append("| `\(escapeCell(app))` | \(count) |")
            }
            lines.append("")
        }

        lines.append("## Recent Incidents (newest first)")
        lines.append("")
        lines.append("| # | Time | Category | Event | Reason | App | Details |")
        lines.append("|---:|---|---|---|---|---|---|")
        for entry in entries.reversed() {
            let appLabel = entry.appBundleID.map { appAliases[$0] ?? $0 } ?? "-"
            let detailText: String
            if entry.details.isEmpty {
                detailText = "-"
            } else {
                detailText = entry.details.keys.sorted().map { key in
                    "\(key)=\(entry.details[key] ?? "")"
                }.joined(separator: "; ")
            }
            lines.append(
                "| \(entry.id) | \(escapeCell(entry.timestampISO8601)) | `\(entry.category.rawValue)` | "
                + "`\(escapeCell(entry.event))` | \(escapeCell(entry.reason)) | "
                + "`\(escapeCell(appLabel))` | \(escapeCell(detailText)) |"
            )
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func buildAppAliases(
        entries: [FailureDiagnosticEntry],
        anonymize: Bool
    ) -> [String: String] {
        guard anonymize else { return [:] }
        var map: [String: String] = [:]
        var nextIndex = 1
        for entry in entries {
            guard let app = entry.appBundleID, map[app] == nil else { continue }
            map[app] = String(format: "app-%02d", nextIndex)
            nextIndex += 1
        }
        return map
    }

    private static func escapeCell(_ value: String) -> String {
        FailureDiagnosticSanitizer.sanitizeText(value, maxLength: 320)
            .replacingOccurrences(of: "|", with: "\\|")
    }
}

public enum TimedDiagnosticLogPolicy {
    public static let defaultDuration: TimeInterval = 15 * 60

    public static func expirationDate(
        startingAt now: Date,
        duration: TimeInterval = defaultDuration
    ) -> Date {
        now.addingTimeInterval(max(1, duration))
    }

    public static func isActive(until: Date?, now: Date) -> Bool {
        guard let until else { return false }
        return until.timeIntervalSince(now) > 0
    }

    public static func remainingSeconds(until: Date?, now: Date) -> Int {
        guard let until else { return 0 }
        let remaining = until.timeIntervalSince(now)
        guard remaining > 0 else { return 0 }
        return Int(ceil(remaining))
    }
}

public enum OuterParkFailureReason: String, Equatable, CaseIterable, Sendable {
    case frameUnreadable
    case bledOntoNeighbor
    case clampedBeyondTolerance
    case alphaWriteFailed
    case alphaIneffective
}

/// Evaluates whether an exposed outer-edge park succeeded and whether a failed
/// park qualifies for INV-9 system-minimize fallback.
public enum OuterParkPolicy {
    public enum Observation: Equatable {
        case waiting
        case parked
        case failed(OuterParkFailureReason)
    }

    /// AX may lead WindowServer by a few refreshes. An agreed opaque lip
    /// needs immediate treatment; a stale pre-write frame is not a clamp.
    public static func observe(
        axFrame: CGRect?, surfaceFrame: CGRect?, minimized: Bool?,
        expected: CGRect, display: CGRect, others: [CGRect], edge: DisplayEdge,
        frameWritten: Bool, alphaSet: Bool, observedAlpha: Float?, settled: Bool
    ) -> Observation {
        guard minimized == false, let axFrame, let surfaceFrame,
              WindowRecoveryPolicy.isUsableFrame(axFrame),
              WindowRecoveryPolicy.isUsableFrame(surfaceFrame) else {
            return settled ? .failed(.frameUnreadable) : .waiting
        }
        func failure(_ frame: CGRect) -> OuterParkFailureReason? {
            classifyFailure(observedFrame: frame, expectedFrame: expected, displayFrame: display,
                otherDisplayFrames: others, edge: edge, alphaSet: alphaSet, observedAlpha: observedAlpha)
        }
        let ax = failure(axFrame), physical = failure(surfaceFrame)
        if ax == nil, physical == nil { return .parked }
        if !settled, frameWritten {
            if ax != physical || (physical == .alphaIneffective && observedAlpha == nil) { return .waiting }
            // A whole window still on its previous display can be the old
            // state. A partial, opaque clamp on this edge is positive evidence.
            let visible = WindowRecoveryPolicy.visibleOverlapWidth(of: surfaceFrame, on: display)
            if physical == .bledOntoNeighbor || (physical == .clampedBeyondTolerance &&
                (visible == 0 || visible >= surfaceFrame.width - 0.5)) { return .waiting }
        }
        if ax == .bledOntoNeighbor || physical == .bledOntoNeighbor { return .failed(.bledOntoNeighbor) }
        return .failed(physical ?? ax ?? .frameUnreadable)
    }

    /// The destination can reach a non-adjacent display across a gap.
    public static func overlapsAnotherDisplay(_ frame: CGRect, others: [CGRect]) -> Bool {
        others.contains {
            let overlap = frame.intersection($0)
            return !overlap.isNull && overlap.width.isFinite && overlap.height.isFinite
                && overlap.width > 0.5 && overlap.height > 0.5
        }
    }

    public static func canPark(_ frame: CGRect, at edge: DisplayEdge, on display: DisplayGeometry,
                               in displays: [DisplayGeometry]) -> Bool {
        let origin = StashGeometryPolicy.visualHiddenOrigin(
            edge: edge, frame: frame, display: display.frame, lockedWidth: frame.width)
        return !overlapsAnotherDisplay(CGRect(origin: origin, size: frame.size),
                                       others: displays.filter { $0.id != display.id }.map(\.frame))
    }

    public static func classifyFailure(
        observedFrame: CGRect?,
        expectedFrame: CGRect,
        displayFrame: CGRect,
        otherDisplayFrames: [CGRect],
        edge: DisplayEdge,
        alphaSet: Bool,
        observedAlpha: Float? = nil,
        clampedReach: CGFloat = StashGeometryPolicy.clampedLipTolerance
    ) -> OuterParkFailureReason? {
        guard let frame = observedFrame, WindowRecoveryPolicy.isUsableFrame(frame) else {
            return .frameUnreadable
        }
        if overlapsAnotherDisplay(frame, others: otherDisplayFrames) { return .bledOntoNeighbor }
        let exact = WindowRecoveryPolicy.framesMatch(frame, expectedFrame)
        let onEdge = StashGeometryPolicy.parkedEdge(
            of: frame,
            in: displayFrame,
            clampedReach: clampedReach
        ) == edge
        guard exact || onEdge else {
            return .clampedBeyondTolerance
        }
        let overlap = WindowRecoveryPolicy.visibleOverlapWidth(of: frame, on: displayFrame)
        if overlap <= 0.5 {
            return nil
        }
        guard alphaSet else {
            return .alphaWriteFailed
        }
        guard let observedAlpha, (0...0.01).contains(observedAlpha) else {
            return .alphaIneffective
        }
        return nil
    }

    public static func shouldFallbackToMinimize(
        reason: OuterParkFailureReason,
        fallbackEnabled: Bool,
        canMinimize: Bool,
        spaceAvailability: SeamSpaceAvailability
    ) -> Bool {
        guard fallbackEnabled, canMinimize else { return false }
        guard case .ready = spaceAvailability else { return false }
        return reason == .clampedBeyondTolerance
            || reason == .alphaWriteFailed
            || reason == .alphaIneffective
    }
}
