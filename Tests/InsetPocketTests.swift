import Foundation
import EdgeStashLogic

func runInsetPocketTests(_ expect: (Bool, String) -> Void) {
    let frame = CGRect(x: -1000, y: 100, width: 1000, height: 700)
    let usable = CGRect(x: -1000, y: 126, width: 1000, height: 640)
    let source = DisplayGeometry(id: "source", frame: frame, visibleFrame: usable)
    let rightDisplay = DisplayGeometry(
        id: "neighbor",
        frame: CGRect(x: 0, y: 100, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 126, width: 1440, height: 874)
    )
    let both = DisplayEdgeSelection(leftEnabled: true, rightEnabled: true)
    let window = CGRect(x: -220, y: 90, width: 440, height: 500)
    func policy(_ selection: DisplayEdgeSelection = both, dock: DisplayEdge? = nil) -> InsetPocketPolicy {
        InsetPocketPolicy(display: source, enabledEdges: selection, dockEdge: dock)
    }
    func point(_ x: CGFloat, y: CGFloat = 140) -> CGPoint { CGPoint(x: x, y: y) }
    func move(_ p: inout InsetPocketPolicy, _ x: CGFloat, y: CGFloat = 140,
              shift: Bool = true, dragging: Bool = true,
              screen: InsetPocketPolicy.ScreenContext? = nil) -> InsetPocketPolicy.Target? {
        p.update(pointer: point(x, y: y), windowFrame: window, isDraggingWindow: dragging, shiftHeld: shift, screen: screen)
    }
    func up(_ p: inout InsetPocketPolicy, _ x: CGFloat, shift: Bool = true, dragging: Bool = true,
            screen: InsetPocketPolicy.ScreenContext? = nil) -> DisplayEdge? {
        p.mouseUp(pointer: point(x), windowFrame: window, isDraggingWindow: dragging, shiftHeld: shift, screen: screen)
    }

    var p = policy()
    expect(move(&p, -25, shift: false) == nil, "a drag without Shift never opens the pocket")
    expect(up(&p, -25) == nil, "a later mouse-up cannot revive an unarmed drag")
    p = policy()
    expect(move(&p, -25, dragging: false) == nil, "a Shift-drag of something other than a window is ignored")
    expect(move(&p, -25, dragging: true)?.insideCommitBand == true,
           "waiting for initial window motion does not permanently cancel the Shift drag")

    p = policy()
    let preview = move(&p, -200)
    expect(preview?.displayID == source.id && preview?.edge == .right && preview?.insideCommitBand == false,
           "Shift-dragging a window immediately reveals a calm preview pocket on the nearest eligible edge")
    expect(preview?.frame == CGRect(x: -52, y: 126, width: 44, height: 464),
           "the 44-point pocket sits at 8–52pt inside the edge, matching the exact commit band")
    expect(move(&p, -52)?.insideCommitBand == true && move(&p, -8)?.insideCommitBand == true,
           "the inner release band spans the exact 8–52pt pocket")
    expect(move(&p, -7)?.insideCommitBand == false && up(&p, -2) == nil,
           "the 0–7pt bezel strip outside the pocket is not a drop target")

    // Retreating back out of the pocket or into the 0–7pt bezel dims preview
    // without killing the drag, so moving back into 8–52pt re-arms cleanly.
    p = policy()
    expect(move(&p, -26)?.insideCommitBand == true, "entering the pocket arms it")
    expect(move(&p, -120)?.insideCommitBand == false, "retreating toward the desktop returns to preview")
    expect(move(&p, -3)?.insideCommitBand == false, "touching the bezel dims preview without cancelling")
    expect(move(&p, -26)?.insideCommitBand == true && up(&p, -26) == .right && up(&p, -26) == nil,
           "re-entering the pocket commits once on release")

    // Crossing onto another display dynamically tracks the destination display.
    p = policy()
    let neighborScreen = InsetPocketPolicy.ScreenContext(display: rightDisplay, enabledEdges: both)
    expect(move(&p, -26)?.displayID == source.id, "starts on source display")
    let crossed = move(&p, 1410, screen: neighborScreen)
    expect(crossed?.displayID == rightDisplay.id && crossed?.edge == .right && crossed?.insideCommitBand == true,
           "dragging onto a neighbor display moves the pocket to the destination display")
    let committed = p.mouseUpTarget(pointer: point(1410), windowFrame: window, isDraggingWindow: true,
                                    shiftHeld: true, screen: neighborScreen)
    expect(committed?.displayID == rightDisplay.id && committed?.edge == .right,
           "releasing inside the neighbor display's pocket commits to that destination display")

    p = policy()
    _ = move(&p, -26)
    expect(move(&p, -26, shift: false) == nil && up(&p, -26) == nil,
           "releasing Shift cancels instead of stashing")
    p = policy()
    _ = move(&p, -26)
    expect(up(&p, -26, dragging: false) == nil, "a lost window drag cannot commit")
    p = policy()
    _ = move(&p, -26)
    expect(up(&p, -26, shift: false) == nil, "mouse-up independently verifies Shift")
    for reason in ["Escape", "display change", "suspension"] {
        p = policy()
        _ = move(&p, -26)
        p.cancel()
        expect(move(&p, -26) == nil && up(&p, -26) == nil, "\(reason) invalidates the current drag")
    }

    p = policy(.init(leftEnabled: true, rightEnabled: false))
    expect(move(&p, -22)?.edge == .left && move(&p, -22)?.insideCommitBand == false,
           "a disabled right edge is never offered; the enabled left edge previews instead")
    p = policy(.init(leftEnabled: false, rightEnabled: false))
    expect(move(&p, -22) == nil, "a display with no enabled edges shows no pocket")
    p = policy(dock: .right)
    expect(move(&p, -22)?.edge == .left && move(&p, -22)?.insideCommitBand == false,
           "an explicitly known Dock edge stays clear even when auto-hidden")
    let docked = DisplayGeometry(id: "dock", frame: frame, visibleFrame: usable.insetBy(dx: 30, dy: 0))
    p = InsetPocketPolicy(display: docked, enabledEdges: both)
    expect(move(&p, -40) == nil, "a reserved side Dock prevents the pocket on that edge")

    p = policy()
    let menuBarHover = move(&p, -22, y: 115)
    expect(menuBarHover?.edge == .right && menuBarHover?.insideCommitBand == false
           && p.mouseUp(pointer: point(-22, y: 115), windowFrame: window, isDraggingWindow: true, shiftHeld: true) == nil,
           "brushing the menu bar keeps preview calm without arming or committing inside the menu bar")

    // Fast flick across midpoint or across displays without an intermediate coalesced update
    // still commits on release when the drop point lands inside the destination pocket.
    p = policy()
    expect(move(&p, -950)?.edge == .left, "earlier coalesced update saw left half of source display")
    let fastCrossDisplay = p.mouseUpTarget(
        pointer: point(1410),
        windowFrame: window,
        isDraggingWindow: true,
        shiftHeld: true,
        screen: neighborScreen
    )
    expect(fastCrossDisplay?.displayID == rightDisplay.id && fastCrossDisplay?.edge == .right,
           "fast flick onto a neighbor display's pocket commits without a stale-target rejection")

    // 3-display middle monitor: explicit Shift pocket enables unconfigured shared edges
    // when display-Space transport is available, while respecting explicit overrides and per-display Dock.
    let tripleLeft = DisplayGeometry(
        id: "left",
        frame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: -1380, y: 25, width: 1380, height: 875)
    )
    let tripleCenter = DisplayGeometry(
        id: "center",
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 25, width: 1440, height: 875)
    )
    let tripleRight = DisplayGeometry(
        id: "right",
        frame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 1440, y: 25, width: 1440, height: 875)
    )
    let triple = [tripleLeft, tripleCenter, tripleRight]
    expect(DisplayEdgePolicy.defaultSelection(for: tripleCenter, in: triple) == .init(leftEnabled: false, rightEnabled: false),
           "passive default selection disables fully shared middle-display edges")
    expect(DisplayEdgePolicy.explicitPocketSelection(
        for: tripleCenter, in: triple, preferences: [:], sharedSeamAvailable: true
    ) == .init(leftEnabled: true, rightEnabled: true),
           "explicit Shift pocket enables unconfigured middle-display edges when seam transport is ready")
    expect(DisplayEdgePolicy.explicitPocketSelection(
        for: tripleCenter, in: triple, preferences: [:], sharedSeamAvailable: false
    ) == .init(leftEnabled: false, rightEnabled: false),
           "explicit Shift pocket stays off on shared seams when seam transport is unavailable")
    expect(DisplayEdgePolicy.explicitPocketSelection(
        for: tripleCenter, in: triple,
        preferences: ["center": .init(leftEnabled: false, rightEnabled: true)],
        sharedSeamAvailable: true
    ) == .init(leftEnabled: false, rightEnabled: true),
           "explicit per-display overrides still govern Shift pocket edges")
    expect(DisplayEdgePolicy.blockedDockSide(for: tripleLeft, in: triple, dockSide: "left") == "left"
           && DisplayEdgePolicy.blockedDockSide(for: tripleCenter, in: triple, dockSide: "left") == nil
           && DisplayEdgePolicy.blockedDockSide(for: tripleRight, in: triple, dockSide: "left") == nil,
           "a left Dock blocks only the display hosting it, never center or right displays")
    expect(DisplayEdgePolicy.blockedDockSide(for: tripleRight, in: triple, dockSide: "right") == "right"
           && DisplayEdgePolicy.blockedDockSide(for: tripleCenter, in: triple, dockSide: "right") == nil
           && DisplayEdgePolicy.blockedDockSide(for: tripleLeft, in: triple, dockSide: "right") == nil,
           "an auto-hidden right Dock blocks only the rightmost outer display")
    p = policy()
    // 1-frame windowBounds lag where pointer.y is below windowFrame.maxY still
    // stays valid inside usable space so fast titlebar drags do not drop out.
    let lagged = move(&p, -22, y: 600)
    expect(lagged?.edge == .right && lagged?.insideCommitBand == true && lagged?.frame.contains(point(-22, y: 600)) == true,
           "pointer inside usable bounds expands pocket vertically past lagging window bounds")

    p = policy()
    let left = move(&p, -980)
    expect(left?.edge == .left && left?.frame.minX == -992 && left?.frame.width == 44 && up(&p, -980) == .left,
           "left-side geometry mirrors the right on a negative-origin display")
    runStaggeredPocketGeometry(expect)
}

/// A left portrait screen extending below the primary, plus a right
/// landscape screen staggered above it. All synthetic dimensions are points.
private func runStaggeredPocketGeometry(_ expect: (Bool, String) -> Void) {
    let primaryHeight: CGFloat = 900
    let center = DisplayGeometry(id: "center", frame: CGRect(x: 0, y: 0, width: 1440, height: 900))
    let left = DisplayGeometry(id: "lower", frame: CGRect(x: -1080, y: -40, width: 1080, height: 1920),
                               visibleFrame: CGRect(x: -1080, y: -14, width: 1080, height: 1894))
    let right = DisplayGeometry(id: "upper", frame: CGRect(x: 1440, y: -920, width: 2000, height: 1440),
                                visibleFrame: CGRect(x: 1440, y: -879, width: 2000, height: 1399))
    let screens = [left, center, right]
    let both = DisplayEdgeSelection(leftEnabled: true, rightEnabled: true)
    func appKit(_ frame: CGRect) -> CGRect {
        StashGeometryPolicy.appKitRect(fromQuartz: frame, primaryHeight: primaryHeight)
    }
    func quartz(_ frame: CGRect) -> CGRect {
        StashGeometryPolicy.cgRect(fromAppKit: frame, primaryHeight: primaryHeight)
    }
    let leftHidden = CGRect(x: -1650, y: -14, width: 570, height: 620)
    let rightHidden = CGRect(x: 3440, y: -879, width: 570, height: 620)
    expect(appKit(leftHidden) == CGRect(x: -1650, y: 294, width: 570, height: 620) &&
           appKit(rightHidden) == CGRect(x: 3440, y: 1159, width: 570, height: 620) &&
           quartz(appKit(leftHidden)) == leftHidden && quartz(appKit(rightHidden)) == rightHidden,
           "negative-X and negative-Y parked windows share the primary display's Y anchor")

    var policy = InsetPocketPolicy(display: center, enabledEdges: both)
    for display in screens {
        let visible = display.visibleFrame, screen = appKit(display.frame)
        for edge in DisplayEdge.allCases {
            let bezel = edge == .left ? display.frame.minX : display.frame.maxX
            let pointer = CGPoint(x: bezel + (edge == .left ? 52 : -8), y: visible.minY + 4)
            let frame = CGRect(x: pointer.x - 100, y: visible.minY - 35, width: 320, height: 260)
            let context = InsetPocketPolicy.ScreenContext(display: display, enabledEdges: both)
            guard let target = policy.update(pointer: pointer, windowFrame: frame,
                    isDraggingWindow: true, shiftHeld: true, screen: context) else {
                expect(false, "a staggered display can receive a Shift pocket"); continue
            }
            let strip = appKit(target.frame), usable = appKit(visible)
            let panel = CGRect(x: strip.minX, y: usable.minY, width: strip.width, height: usable.height)
            let local = strip.offsetBy(dx: -panel.minX, dy: -panel.minY)
            expect(target.displayID == display.id && target.insideCommitBand && target.edge == edge &&
                   target.frame.minY == visible.minY && local.maxY == panel.height &&
                   CGRect(origin: .zero, size: panel.size).contains(local) && quartz(strip) == target.frame,
                   "inset panels and their local strips agree at the upper visible edge")
            expect(policy.shakeTarget(pointer: pointer, windowFrame: frame, edge: edge, screen: context) == target,
                   "Shift and Shake share the exact 8pt and 52pt limits")

            let overTall = display.frame.insetBy(dx: -30, dy: -180)
            let pin = PinControlPolicy.frames(edge: edge, windowAppKit: appKit(overTall), screenAppKit: screen)
            expect([pin.buttonFrame, pin.hiddenFrame, pin.triggerRect, pin.safeRect].allSatisfy {
                !$0.isEmpty && screen.contains($0)
            }, "a pin's resting position, trigger and corridor stay on the owning screen")
            let segment = SeamApproachSegment(id: "rail", displayID: display.id, edge: edge,
                minY: display.frame.minY - 25, maxY: display.frame.maxY + 25)
            for y in [display.frame.minY - 1, display.frame.maxY] {
                expect(!SeamApproachPolicy.contains(pointer: CGPoint(x: bezel, y: y), segment: segment, displays: screens),
                       "vertical bleed cannot start a seam approach from another display")
            }

            for kind: StashOverlayKind in [.outerStrip, .seamBeacon] {
                let clearance: CGFloat = kind == .outerStrip ? 1 : 2
                func onScreenRail(_ rail: CGRect) -> Bool {
                    let inset = edge == .left ? rail.minX - screen.minX : screen.maxX - rail.maxX
                    return screen.contains(rail) && inset == clearance && rail.width == 5
                }
                let marker = StashGeometryPolicy.markerPanelFrame(kind: kind, edge: edge,
                    windowQuartz: overTall, displayAppKit: screen, primaryHeight: primaryHeight)
                let rail = StashGeometryPolicy.visibleRailRect(kind: kind, edge: edge, in: marker)
                expect(onScreenRail(rail) && marker.minY == screen.minY && marker.maxY == screen.maxY,
                       "an oversized window cannot export its marker hit area onto a vertically adjacent display")
                for start in [screen.minY - 240, screen.maxY - 180] {
                    let members = [CGFloat(0), 45].enumerated().map { index, offset in
                        MergeMember(id: String(index), edge: edge, screenFrame: screen,
                            visibleMinY: start + offset, visibleMaxY: start + offset + 360,
                            windowHeight: 360, title: "", railKind: kind)
                    }
                    guard let group = MergeGroupPolicy.groups(from: members).first,
                          let layout = MergeGroupPolicy.layout(group: group, labelWidths: []) else {
                        expect(false, "straddling markers must still form a strip"); continue
                    }
                    let resting = MergeGroupPolicy.presentation(layout: layout, showingLabels: false)
                    let hit = resting.windowFrame
                    let track = resting.trackRect.offsetBy(dx: hit.minX, dy: hit.minY)
                    expect(onScreenRail(track) && layout.panelFrame.contains(hit) &&
                           hit.minY >= screen.minY && hit.maxY <= screen.maxY &&
                           resting.segments.allSatisfy { $0.slotRect.height > 0 &&
                               screen.contains($0.slotRect.offsetBy(dx: hit.minX, dy: hit.minY)) },
                           "merged strips keep five visible points and every segment on its owning display")
                }
            }
        }
    }

    let dockHost = DisplayGeometry(id: "host", frame: center.frame,
        visibleFrame: CGRect(x: 60, y: 0, width: 1380, height: 900))
    expect(DisplayEdgePolicy.blockedDockSide(for: left, in: [left, dockHost], dockSide: "left") == nil &&
           DisplayEdgePolicy.blockedDockSide(for: dockHost, in: [left, dockHost], dockSide: "left") == "left",
           "an observed reservation takes precedence over a guessed outermost parked Dock")
    let second = StashSessionPolicy.nextCaptureRecheck(after: 1, elapsed: 0.05)
    let late = StashSessionPolicy.nextCaptureRecheck(after: 1, elapsed: 0.13)
    expect(second?.attempt == 2 && abs((second?.delay ?? 0) - 0.07) < 0.0001 &&
           late?.attempt == 3 && abs((late?.delay ?? 0) - 0.09) < 0.0001 &&
           StashSessionPolicy.nextCaptureRecheck(after: 1, elapsed: 0.22) == nil &&
           StashSessionPolicy.nextCaptureRecheck(after: 3, elapsed: 0.09) == nil,
           "rechecks use absolute 50/120/220ms offsets and skip stale deadlines")
    expect(StashSessionPolicy.captureRecheckIsFresh(elapsed: 0.225) &&
           !StashSessionPolicy.captureRecheckIsFresh(elapsed: 0.39) &&
           !StashSessionPolicy.captureRecheckIsFresh(elapsed: -.infinity),
           "a late timer cannot revive a drop after its bounded scheduling allowance")
    let hit = StashSessionPolicy.CaptureHit(windowID: 42, pid: 77)
    expect(StashSessionPolicy.captureSessionIndex(hitWindowID: 42, hitPID: 77, sessions: [hit, hit]) == nil &&
           StashSessionPolicy.captureSessionIndex(hitWindowID: 0, hitPID: 77, sessions: [.init(windowID: nil, pid: 77)]) == nil,
           "ambiguous and zero-number clicks cannot select a passive capture")
}
