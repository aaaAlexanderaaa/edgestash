import Foundation
import EdgeStashLogic

func runInsetPocketTests(_ expect: (Bool, String) -> Void) {
    let frame = CGRect(x: -1000, y: 100, width: 1000, height: 700)
    let usable = CGRect(x: -1000, y: 126, width: 1000, height: 640)
    let source = DisplayGeometry(id: "source", frame: frame, visibleFrame: usable)
    let both = DisplayEdgeSelection(leftEnabled: true, rightEnabled: true)
    let window = CGRect(x: -220, y: 90, width: 440, height: 500)
    func policy(_ selection: DisplayEdgeSelection = both, dock: DisplayEdge? = nil) -> InsetPocketPolicy {
        InsetPocketPolicy(display: source, enabledEdges: selection, dockEdge: dock)
    }
    func point(_ x: CGFloat, y: CGFloat = 140) -> CGPoint { CGPoint(x: x, y: y) }
    func move(_ p: inout InsetPocketPolicy, _ x: CGFloat, y: CGFloat = 140,
              shift: Bool = true, dragging: Bool = true) -> InsetPocketPolicy.Target? {
        p.update(pointer: point(x, y: y), windowFrame: window, isDraggingWindow: dragging, shiftHeld: shift)
    }
    func up(_ p: inout InsetPocketPolicy, _ x: CGFloat, shift: Bool = true, dragging: Bool = true) -> DisplayEdge? {
        p.mouseUp(pointer: point(x), windowFrame: window, isDraggingWindow: dragging, shiftHeld: shift)
    }

    var p = policy()
    expect(move(&p, -25, shift: false) == nil, "a drag without Shift never opens the pocket")
    expect(up(&p, -25) == nil, "a later mouse-up cannot revive an unarmed drag")
    p = policy()
    expect(move(&p, -25, dragging: false) == nil, "a Shift-drag of something other than a window is ignored")
    p = policy()
    expect(move(&p, -73) == nil, "the pocket is hidden beyond 72 points")
    let approach = move(&p, -72)
    expect(approach?.displayID == source.id && approach?.edge == .right, "the threshold belongs to the original display")
    expect(approach?.frame == CGRect(x: -40, y: 126, width: 32, height: 464),
           "the 32-point pocket is inset inside the source seam and aligned to the usable window span")
    expect(approach?.insideCommitBand == false, "showing the rail does not by itself arm a commit")
    expect(move(&p, -52)?.insideCommitBand == true && move(&p, -8)?.insideCommitBand == true,
           "the inner release band spans 44 points")
    expect(move(&p, -7)?.insideCommitBand == false && up(&p, -2) == nil, "the native bezel strip is never a drop target")
    p = policy()
    _ = move(&p, -70)
    expect(up(&p, -24) == .right && up(&p, -24) == nil, "mouse-up rechecks its point and commits once")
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
    p = policy()
    _ = move(&p, -26)
    expect(move(&p, 2) == nil && move(&p, -26) == nil && up(&p, -26) == nil,
           "crossing the shared seam neither flips displays nor re-arms a cancelled gesture")
    p = policy()
    _ = move(&p, -26)
    expect(move(&p, -80) == nil && up(&p, -26) == nil, "exiting the approach cancels the drop")
    p = policy(.init(leftEnabled: true, rightEnabled: false))
    expect(move(&p, -22) == nil, "a disabled edge is never a target")
    p = policy(dock: .right)
    expect(move(&p, -22) == nil, "an explicitly known Dock edge stays clear even when auto-hidden")
    let docked = DisplayGeometry(id: "dock", frame: frame, visibleFrame: usable.insetBy(dx: 30, dy: 0))
    p = InsetPocketPolicy(display: docked, enabledEdges: both)
    expect(move(&p, -40) == nil, "a reserved side Dock prevents the pocket on that edge")
    p = policy()
    expect(move(&p, -22, y: 115) == nil && move(&p, -22, y: 600) == nil,
           "the menu bar and space beyond the window's vertical span are not targets")
    p = policy()
    let left = move(&p, -980)
    expect(left?.edge == .left && left?.frame.minX == -992 && up(&p, -980) == .left,
           "left-side geometry mirrors the right on a negative-origin display")
}
