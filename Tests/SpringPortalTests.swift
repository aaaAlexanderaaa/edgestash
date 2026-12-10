import EdgeStashLogic

func runSpringPortalTests(_ expect: (Bool, String) -> Void) {
    typealias Portal = SpringPortalPolicy
    var portal = Portal()
    func returnAt(_ time: Double, outside: Bool = true, eligible: Bool = true) -> Portal.Action? {
        portal.returnIfDue(sessionID: "a", now: time, pointerOutside: outside, canCollapse: eligible)
    }
    func opened() -> Portal {
        var state = Portal()
        state.hover(sessionID: "a", payload: .file, now: 0)
        _ = state.springIfDue(sessionID: "a", now: 0.45)
        return state
    }
    for invalid in [Portal.Payload.window, .unsupported] {
        portal.hover(sessionID: "a", payload: invalid, now: 0)
        expect(portal.state == .idle, "window drags and unknown payloads cannot arm the portal")
    }
    portal.hover(sessionID: "a", payload: .file, now: 0)
    expect(portal.springIfDue(sessionID: "a", now: 0.2) == nil, "short file hover does not spring")
    portal.leave(sessionID: "a")
    expect(portal.springIfDue(sessionID: "a", now: 0.5) == nil, "stale timer after rail exit cannot peek")
    portal.hover(sessionID: "a", payload: .image, now: 1)
    portal.hover(sessionID: "b", payload: .text, now: 1.2)
    portal.leave(sessionID: "a")
    expect(portal.springIfDue(sessionID: "a", now: 1.6) == nil &&
           portal.springIfDue(sessionID: "b", now: 1.6) == nil, "moving to a new rail restarts continuous dwell")
    portal.hover(sessionID: "b", payload: .text, now: 1.6)
    expect(portal.springIfDue(sessionID: "b", now: 1.2 + 0.45) == .peek("b"),
           "repeated updates preserve the new rail's exact 450ms deadline")
    expect(portal.springIfDue(sessionID: "b", now: 2) == nil, "spring sends at most one peek")
    portal.leave(sessionID: "b")
    expect(portal.state == .sprungOpen("b"), "leaving the strip to drop does not begin early return")
    portal.release(now: 10, autoReturn: false)
    expect(portal.state == .idle, "opting out of return leaves the target open")

    portal = opened()
    portal.release(now: 10, autoReturn: true)
    portal.release(now: 11, autoReturn: true)
    portal.interact(sessionID: "b")
    expect(returnAt(11.59) == nil && portal.state == .awaitingReturn("a", releaseAt: 10),
           "duplicate release and unrelated interaction preserve the original grace period")
    expect(portal.returnIfDue(sessionID: "b", now: 12, pointerOutside: true, canCollapse: true) == nil,
           "a stale return timer cannot select a different window")
    expect(returnAt(11.6) == .collapse("a") && returnAt(12) == nil, "outside the window a full grace period collapses exactly once")

    portal = opened()
    portal.release(now: 0.5, autoReturn: true)
    portal.interact(sessionID: "a")
    expect(returnAt(3) == nil && portal.state == .idle, "in-window interaction during grace cancels auto-return")
    for (outside, eligible) in [(false, true), (true, false)] {
        portal = opened()
        portal.release(now: 0.5, autoReturn: true)
        expect(returnAt(3, outside: outside, eligible: eligible) == nil && portal.state == .idle,
               "pointer inside, a pinned target, or lost eligibility suppresses late collapse")
    }
    portal = opened()
    portal.release(now: 1, autoReturn: true)
    portal.cancel()
    expect(returnAt(4) == nil && portal.state == .idle, "Escape, Space change and disable discard return ownership")
    portal.hover(sessionID: "a", payload: .image, now: 1)
    portal.release(now: 1.2, autoReturn: true)
    expect(portal.springIfDue(sessionID: "a", now: 1.5) == nil, "early mouse-up cancels pending image spring")
    portal.hover(sessionID: "a", payload: .file, now: 2)
    portal.hover(sessionID: "a", payload: .window, now: 2.1)
    expect(portal.state == .idle, "a title drag cannot inherit an earlier payload's dwell")
    expect(Portal.springDelay(0.01) == 0.3 && Portal.springDelay(20) == 0.8 &&
           Portal.springDelay(.nan) == 0.45, "spring delay honors configured bounds and default")
    expect(Portal.returnDelay(0) == 1 && Portal.returnDelay(10) == 3 &&
           Portal.returnDelay(.infinity) == 1.6, "grace honors configured bounds and default")
}
