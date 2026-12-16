import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import EdgeStashLogic

func runFailureDiagnosticsTests(_ expect: (Bool, String) -> Void) {
    // MARK: Ring buffer bounded capacity, eviction, ordering, and clear
    var ring = FailureDiagnosticRingBuffer(capacity: 3)
    expect(ring.isEmpty && ring.droppedCount == 0, "new failure ring buffer starts empty")
    for index in 1...5 {
        ring.append(
            timestampISO8601: "2026-12-11T10:00:0\(index)Z",
            uptime: TimeInterval(index),
            category: index % 2 == 0 ? .shortcutFailed : .outerParkRejected,
            event: "event.\(index)",
            reason: "reason_\(index)",
            appBundleID: index % 2 == 0 ? "com.apple.Safari" : "com.apple.Finder",
            details: ["attempt": "\(index)"]
        )
    }
    expect(ring.count == 3 && ring.droppedCount == 2,
           "ring buffer enforces fixed capacity and tracks evicted entries")
    expect(ring.entries.map(\.id) == [3, 4, 5],
           "ring buffer retains the newest entries in chronological order")
    expect(ring.recent(2).map(\.id) == [5, 4],
           "recent(limit) returns newest entries first")
    let summary = ring.summary
    expect(summary.totalCount == 3 && summary.droppedCount == 2
           && summary.countsByCategory[.outerParkRejected] == 2
           && summary.countsByCategory[.shortcutFailed] == 1
           && summary.countsByApp["com.apple.Finder"] == 2
           && summary.countsByApp["com.apple.Safari"] == 1
           && summary.latest?.id == 5,
           "summary aggregates buffered entries by category, app, and latest record")
    ring.clear()
    expect(ring.isEmpty && ring.droppedCount == 0 && ring.summary.latest == nil,
           "clear removes all buffered failure records and resets dropped count")

    // MARK: INV-4 privacy sanitizer
    let sanitized = FailureDiagnosticSanitizer.sanitizeDetails([
        "windowTitle": "Secret Contract.pdf",
        "title": "Private Mail",
        "documentName": "budget.xlsx",
        "filePath": "/Users/alex/secret.txt",
        "sessionAlias": "My Alias",
        "keystroke": "Cmd+Shift+K",
        "chord": "0x28",
        "screenshot": "base64",
        "edge": "left\nline",
        "visibleOverlap": "16.0"
    ])
    expect(sanitized.keys.sorted() == ["edge", "visibleOverlap"],
           "privacy sanitizer strips titles, document names, paths, aliases, keystrokes, and screenshots")
    expect(sanitized["edge"] == "left line",
           "privacy sanitizer folds control whitespace onto a single line")

    // MARK: Markdown report generation and optional app anonymization
    var reportRing = FailureDiagnosticRingBuffer(capacity: 8)
    reportRing.append(
        timestampISO8601: "2026-12-11T10:00:01Z",
        uptime: 10,
        category: .outerParkRejected,
        event: "session.outer-park-rejected",
        reason: "clampedBeyondTolerance",
        appBundleID: "com.google.Chrome",
        details: ["visibleOverlap": "80.0", "edge": "left|bar"]
    )
    reportRing.append(
        timestampISO8601: "2026-12-11T10:00:02Z",
        uptime: 11,
        category: .shortcutFailed,
        event: "shortcut.stash-rejected",
        reason: "captureRefused",
        appBundleID: "com.apple.Finder",
        details: ["oneOff": "true"]
    )
    let env = FailureDiagnosticEnvironmentSnapshot(
        appVersion: "0.2.0-alpha",
        buildNumber: "15",
        osVersion: "macOS 27.2.1",
        accessibilityTrusted: true,
        spaceTransportAvailable: true,
        fallbackToMinimizeWhenClamped: false,
        timedFileLoggingActive: false,
        displayCount: 2,
        managedSessionCount: 1,
        hotkeysRegistered: 2,
        hotkeysFailed: 0,
        inputMonitorStatus: "eventTap",
        rescueRecordCount: 0
    )
    let plainReport = FailureDiagnosticReport.renderMarkdown(
        generatedAtISO8601: "2026-12-11T10:05:00Z",
        environment: env,
        entries: reportRing.entries,
        droppedCount: 0,
        anonymizeApps: false
    )
    expect(plainReport.contains("# EdgeStash Failure Diagnostic Report")
           && plainReport.contains("com.google.Chrome")
           && plainReport.contains("com.apple.Finder")
           && plainReport.contains("left\\|bar"),
           "plain Markdown report includes environment, app IDs, and escaped table cells")
    let anonReport = FailureDiagnosticReport.renderMarkdown(
        generatedAtISO8601: "2026-12-11T10:05:00Z",
        environment: env,
        entries: reportRing.entries,
        droppedCount: 0,
        anonymizeApps: true
    )
    expect(!anonReport.contains("com.google.Chrome")
           && !anonReport.contains("com.apple.Finder")
           && anonReport.contains("app-01")
           && anonReport.contains("app-02"),
           "anonymized Markdown report replaces real bundle IDs with stable opaque labels")
    let emptyReport = FailureDiagnosticReport.renderMarkdown(
        generatedAtISO8601: "2026-12-11T10:05:00Z",
        environment: env,
        entries: [],
        droppedCount: 0,
        anonymizeApps: false
    )
    expect(emptyReport.contains("No failure events recorded in this session."),
           "empty report renders a clear empty state")

    // MARK: Timed diagnostic file logging policy
    let baseTime = Date(timeIntervalSince1970: 1_000_000)
    let expiresAt = TimedDiagnosticLogPolicy.expirationDate(startingAt: baseTime)
    expect(TimedDiagnosticLogPolicy.isActive(until: expiresAt, now: baseTime.addingTimeInterval(60)),
           "timed file logging stays active before its 15-minute deadline")
    expect(TimedDiagnosticLogPolicy.remainingSeconds(until: expiresAt, now: baseTime.addingTimeInterval(839.2)) == 61,
           "remaining seconds rounds up cleanly")
    expect(!TimedDiagnosticLogPolicy.isActive(until: expiresAt, now: baseTime.addingTimeInterval(900))
           && TimedDiagnosticLogPolicy.remainingSeconds(until: expiresAt, now: baseTime.addingTimeInterval(901)) == 0,
           "timed file logging expires cleanly at and after its deadline")
    expect(!TimedDiagnosticLogPolicy.isActive(until: nil, now: baseTime),
           "nil timed file logging deadline is inactive")

    // MARK: OuterParkPolicy classification and Strategy B minimize fallback
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let neighborRight = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    let expectedLeft = CGRect(x: -500, y: 100, width: 500, height: 400)
    let clampedSliver = CGRect(x: -484, y: 100, width: 500, height: 400)
    let stronglyClamped = CGRect(x: -420, y: 100, width: 500, height: 400)

    func park(_ ax: CGRect?, _ surface: CGRect?, minimized: Bool? = false, alpha: Float? = 1,
              written: Bool = true, settled: Bool = false) -> OuterParkPolicy.Observation {
        OuterParkPolicy.observe(axFrame: ax, surfaceFrame: surface, minimized: minimized,
            expected: expectedLeft, display: primary, others: [neighborRight], edge: .left,
            frameWritten: written, alphaSet: true, observedAlpha: alpha, settled: settled)
    }
    expect(park(expectedLeft, .zero) == .waiting && park(expectedLeft, nil) == .waiting
           && park(nil, expectedLeft, settled: true) == .failed(.frameUnreadable)
           && park(expectedLeft, expectedLeft, minimized: nil) == .waiting,
           "unpublished bounds and missing minimized state are not a valid hidden window")
    expect(park(expectedLeft, clampedSliver) == .waiting
           && park(expectedLeft, clampedSliver, settled: true) == .failed(.alphaIneffective)
           && park(clampedSliver, clampedSliver, alpha: nil) == .waiting
           && park(clampedSliver, clampedSliver, alpha: 0) == .parked,
           "neither source alone can certify a physical outer park")
    let previous = CGRect(x: 0, y: 100, width: 500, height: 400)
    expect(park(previous, previous) == .waiting
           && park(previous, previous, written: false) == .failed(.clampedBeyondTolerance)
           && park(stronglyClamped, stronglyClamped) == .failed(.clampedBeyondTolerance)
           && park(expectedLeft, expectedLeft) == .parked,
           "wait for delayed placement but do not show an agreed opaque clamp for the whole bound")
    expect(park(expectedLeft, neighborRight, settled: true) == .failed(.bledOntoNeighbor)
           && park(neighborRight, clampedSliver, settled: true) == .failed(.bledOntoNeighbor),
           "neighbor overlap from either source is never a minimize fallback")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: nil,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: true
    ) == .frameUnreadable, "missing AX frame classifies as frameUnreadable")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: expectedLeft,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: false
    ) == nil, "zero-overlap offscreen park succeeds even without zero alpha")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: clampedSliver,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: true,
        observedAlpha: 0
    ) == nil, "clamped outer-edge sliver within 48pt tolerance succeeds when WindowServer confirms alpha == 0")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: clampedSliver,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: true,
        observedAlpha: 1
    ) == .alphaIneffective, "clamped outer-edge sliver classifies as alphaIneffective when macOS 27 leaves kCGWindowAlpha == 1")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: clampedSliver,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: true,
        observedAlpha: nil
    ) == .alphaIneffective, "clamped outer-edge sliver classifies as alphaIneffective when alpha cannot be confirmed zero")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: clampedSliver,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: false,
        observedAlpha: 1
    ) == .alphaWriteFailed, "clamped outer-edge sliver fails with alphaWriteFailed if alpha=0 failed")

    expect(OuterParkPolicy.classifyFailure(
        observedFrame: stronglyClamped,
        expectedFrame: expectedLeft,
        displayFrame: primary,
        otherDisplayFrames: [],
        edge: .left,
        alphaSet: true,
        observedAlpha: 0
    ) == .clampedBeyondTolerance, "window clamped past 48pt tolerance classifies as clampedBeyondTolerance")

    let bleedingRight = CGRect(x: 1440, y: 100, width: 500, height: 400)
    expect(OuterParkPolicy.classifyFailure(
        observedFrame: bleedingRight,
        expectedFrame: bleedingRight,
        displayFrame: primary,
        otherDisplayFrames: [neighborRight],
        edge: .right,
        alphaSet: true,
        observedAlpha: 0
    ) == .bledOntoNeighbor, "parked window overlapping a neighbor display classifies as bledOntoNeighbor")

    expect(OuterParkPolicy.shouldFallbackToMinimize(
        reason: .clampedBeyondTolerance,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ), "Strategy B falls back to minimize when enabled, minimizable, and Space transport is ready")

    expect(OuterParkPolicy.shouldFallbackToMinimize(
        reason: .alphaWriteFailed,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ) && OuterParkPolicy.shouldFallbackToMinimize(
        reason: .alphaIneffective,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ), "Strategy B also falls back when alpha write fails or WindowServer leaves a clamped window opaque")

    expect(!OuterParkPolicy.shouldFallbackToMinimize(
        reason: .clampedBeyondTolerance,
        fallbackEnabled: false,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ), "Strategy B stays off when opt-in setting is disabled")

    expect(!OuterParkPolicy.shouldFallbackToMinimize(
        reason: .clampedBeyondTolerance,
        fallbackEnabled: true,
        canMinimize: false,
        spaceAvailability: .ready(spaceID: 7)
    ), "Strategy B refuses fallback when window cannot minimize")

    expect(!OuterParkPolicy.shouldFallbackToMinimize(
        reason: .clampedBeyondTolerance,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .disabledFullScreen
    ) && !OuterParkPolicy.shouldFallbackToMinimize(
        reason: .clampedBeyondTolerance,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .unavailable
    ), "Strategy B refuses fallback when Space transport is unavailable or full-screen")

    expect(!OuterParkPolicy.shouldFallbackToMinimize(
        reason: .frameUnreadable,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ) && !OuterParkPolicy.shouldFallbackToMinimize(
        reason: .bledOntoNeighbor,
        fallbackEnabled: true,
        canMinimize: true,
        spaceAvailability: .ready(spaceID: 7)
    ), "Strategy B does not hide unreadable-frame or neighbor-bleed failures behind minimize")
}
