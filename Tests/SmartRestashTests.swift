import EdgeStashLogic

func runSmartRestashTests(_ expect: (Bool, String) -> Void) {
    typealias Policy = SmartRestashPolicy
    var hold = Policy.Hold()
    expect(!hold.begin(sessionID: "seam", presentation: .systemMinimize),
           "momentary hold never races an unconfirmed seam reveal")
    expect(!hold.begin(sessionID: "unknown", presentation: nil), "unknown presentation is not borrowed")
    expect(hold.begin(sessionID: "first", presentation: .slideOffscreen), "outer stash is borrowed")
    expect(!hold.begin(sessionID: "second", presentation: .slideOffscreen), "repeat cannot replace the borrowed target")
    hold.interact(sessionID: "second", focusGuardEnabled: true)
    expect(hold.state == .holding("first"), "a click in another window does not promote the held peek")
    expect(hold.release(focusGuardEnabled: true) == .collapse("first") && hold.state == .returning("first"),
           "immediate release returns the exact peeked window")
    expect(hold.release(focusGuardEnabled: true) == nil, "duplicate release does not send a second collapse")
    hold.finishReturn(sessionID: "second")
    expect(hold.state == .returning("first"), "an unrelated completion cannot finish the return")
    hold.finishReturn(sessionID: "first")
    expect(hold.state == .idle, "owned return ends the hold")

    _ = hold.begin(sessionID: "first", presentation: .slideOffscreen)
    hold.interact(sessionID: "first", focusGuardEnabled: true)
    expect(hold.state == .promotedByInteraction("first"), "interaction promotes the held window when focus guard is on")
    expect(hold.release(focusGuardEnabled: true) == nil && hold.state == .idle,
           "promoted release leaves the window open without retaining a hold")
    _ = hold.begin(sessionID: "first", presentation: .slideOffscreen)
    hold.interact(sessionID: "first", focusGuardEnabled: false)
    expect(hold.release(focusGuardEnabled: false) == .collapse("first"), "disabled guard does not promote interaction")
    hold.reset()
    _ = hold.begin(sessionID: "first", presentation: .slideOffscreen)
    hold.interact(sessionID: "first", focusGuardEnabled: true)
    expect(hold.release(focusGuardEnabled: false) == .collapse("first"), "a revoked guard cannot keep its hold open")
    hold.reset()
    expect(hold.release(focusGuardEnabled: true) == nil, "release after teardown is inert")

    func allows(_ state: WindowVisualState = .peeking, pressed: Bool = false,
                blocked: Bool = false, elapsed: Double? = Policy.focusLossDelay) -> Bool {
        Policy.shouldAutoRestashOnFocusLoss(visualState: state, mouseButtonPressed: pressed,
                                            hasBlockingPanel: blocked, focusLostFor: elapsed)
    }
    for state in WindowVisualState.allCases {
        expect(allows(state) == (state == .peeking), "only an unpinned peek can restash after focus loss")
    }
    expect(!allows(pressed: true), "an active drag blocks even a fully debounced focus loss")
    expect(!allows(blocked: true), "a same-app blocking panel prevents restash")
    expect(!allows(elapsed: 0.150) && !allows(elapsed: nil), "a 150ms loss followed by focus return is canceled")
    expect(!allows(elapsed: 0.349) && allows(elapsed: 0.350), "a new uninterrupted loss needs its full 350ms")
}
