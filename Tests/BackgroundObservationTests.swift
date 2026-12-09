import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import EdgeStashLogic

func runBackgroundObservationTests(_ expect: (Bool, String) -> Void) {
    // background_observation per-pass query bounds
    // Ninety stashes on three displays still perform three display queries
    // per poll. Every later poll must see the new Space/full-screen/error state.
    var totalReads = 0
    for poll in 0..<100 {
        var observations = SeamSpaceObservationBatch()
        var reads: [UInt32: Int] = [:]
        for window in 0..<90 {
            let displayID = UInt32(window % 3 + 1)
            let current: SeamSpaceAvailability
            switch poll % 3 {
            case 0: current = .ready(spaceID: UInt64(poll * 3) + UInt64(displayID))
            case 1: current = .disabledFullScreen
            default: current = .unavailable
            }
            let observed = observations.availability(for: displayID) {
                reads[displayID, default: 0] += 1
                totalReads += 1
                return current
            }
            expect(observed == current, "each poll reads the current state, including changed Space ids")
        }
        expect(reads == [1: 1, 2: 1, 3: 1], "display queries are bounded by displays, not stash count")
    }
    expect(totalReads == 300, "100 polls with 90 stashes make 300 display reads instead of 9000")

    var failedPass = SeamSpaceObservationBatch()
    _ = failedPass.availability(for: 7) { .unavailable }
    var nextPass = SeamSpaceObservationBatch()
    expect(nextPass.availability(for: 7) { .ready(spaceID: 88) } == .ready(spaceID: 88),
           "an unavailable observation never poisons the next poll")

    // A shared metadata list must preserve Space visibility and pointer
    // ownership as distinct questions: transparent slide windows stay listed.
    let frame = CGRect(x: 0, y: 0, width: 300, height: 200)
    let parked = WindowSurfaceHit(windowID: 5, pid: 11, frame: frame, alpha: 0)
    let visible = WindowSurfaceHit(windowID: 6, pid: 22, frame: frame)
    let snapshot = [parked, visible]
    expect(WindowSurfacePolicy.onScreenBounds(windowID: 5, pid: 11, in: snapshot) == frame,
           "a zero-alpha slide lip still proves presence on the current Space")
    expect(WindowSurfacePolicy.onScreenBounds(windowID: 5, pid: 22, in: snapshot) == nil,
           "metadata reuse still requires both the window id and its owner pid")
    expect(WindowSurfacePolicy.onScreenBounds(windowID: 7, pid: 11, in: snapshot) == nil,
           "an absent window cannot inherit another stash's Space visibility")
    expect(WindowSurfacePolicy.frontmostWindow(at: CGPoint(x: 50, y: 50), in: snapshot)?.windowID == 6,
           "transparent parked windows do not consume pointer ownership")
    // The lazy Dock path should match the full measured corridor. In
    // particular a measured run can cross a display boundary along its
    // length; rejecting by the full screen or the fallback run is incorrect.
    var mismatches = 0
    let screens = [
        CGRect(x: 100, y: -50, width: 300, height: 180),
        CGRect(x: -29, y: 11, width: 23, height: 21),
        CGRect(x: -400, y: -20, width: 480, height: 640)
    ]
    for screen in screens {
        for side in ["left", "right", "bottom", "top"] {
            for base in [DockMeasurement(depth: 37), DockMeasurement(revealsOnApproach: true),
                         DockMeasurement(), DockMeasurement(depth: 99_999), DockMeasurement(depth: 0)] {
                let origin = side == "bottom" ? screen.minX : screen.minY
                let runs: [(extent: CGFloat, midpoint: CGFloat)?] =
                    [nil, (28, origin + 3), (800, origin - 48)]
                for run in runs {
                    var old = base
                    old.extent = run?.extent
                    old.extentMidpoint = run?.midpoint
                    let fullRect = DockHitPolicy.hitRect(screenFrame: screen, side: side, measurement: old)
                    let xs: [CGFloat] = [screen.minX - 30, screen.minX, screen.midX, screen.maxX, screen.maxX + 30,
                                         fullRect?.minX ?? 0, (fullRect?.maxX ?? 0) - 0.25, fullRect?.maxX ?? 0]
                    let ys: [CGFloat] = [screen.minY - 30, screen.minY, screen.midY, screen.maxY, screen.maxY + 30,
                                         fullRect?.minY ?? 0, (fullRect?.maxY ?? 0) - 0.25, fullRect?.maxY ?? 0]
                    for x in xs {
                        for y in ys {
                            let point = CGPoint(x: x, y: y)
                            let hit = DockHitPolicy.contains(point, screenFrame: screen, side: side,
                                                            measurement: base) { run }
                            if hit != (fullRect?.contains(point) == true) { mismatches += 1 }
                        }
                    }
                }
            }
        }
    }
    expect(mismatches == 0, "lazy Dock hit tests preserve the existing exact corridor on every edge")

    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    var runReads = 0
    func hit(_ point: CGPoint) -> Bool {
        DockHitPolicy.contains(point, screenFrame: screen, side: "bottom",
                               measurement: DockMeasurement(depth: 48)) {
            runReads += 1
            return (extent: 400, midpoint: 190)
        }
    }
    for i in 0..<100 { _ = hit(CGPoint(x: i, y: 450)) }
    expect(!hit(CGPoint(x: 50, y: 48)) && runReads == 0,
           "interior clicks and the excluded far boundary make zero Dock footprint reads")
    expect(hit(CGPoint(x: -5, y: 0)) && runReads == 1,
           "a measured run extending past the screen is still discoverable from the near boundary")
    expect(!hit(CGPoint(x: 900, y: 20)) && runReads == 2,
           "a near-edge point outside the measured run requires exactly one fresh read")

}
