import EdgeStashLogic

func runShakeGestureTests(_ expect: (Bool, String) -> Void) {
    func hits(_ xs: [Double], times: [Double]) -> [Int] {
        var p = ShakeGesturePolicy()
        p.begin(x: xs[0], at: times[0])
        return (1..<xs.count).filter { p.sample(x: xs[$0], at: times[$0]) }
    }
    let fast = [0.0, 0.075, 0.150, 0.225, 0.300]
    expect(hits([0, 700, 1400, 2100, 2800], times: fast).isEmpty, "a smooth multi-monitor drag is not a shake")
    expect(hits([0, 4, 0, 4, 0, 4, 0], times: [0, 0.04, 0.08, 0.12, 0.16, 0.20, 0.24]).isEmpty,
           "small tremors do not count as reversals")
    expect(hits([0, 40, 0, 40, 0], times: fast) == [4], "three deliberate reversals offer the pocket exactly once")
    expect(hits([0, -24, 0, -24, 0], times: [0, 0.1, 0.2, 0.3, 0.45]) == [4],
           "minimum horizontal amplitude and the 450ms deadline are inclusive")
    expect(hits([0, 260, 0, 260, 0], times: fast) == [4], "maximum allowed travel is inclusive")
    expect(hits([0, 261, 0, 261, 0], times: fast).isEmpty, "broad desk sweeps exceed the amplitude cap")
    expect(hits([0, 40, 0, 40, 0], times: [0, 0.12, 0.24, 0.36, 0.451]).isEmpty,
           "reversals outside the sliding time window do not trigger")
    expect(hits([0, 40, 38, 41, 0, 40, 0], times: [0, 0.04, 0.06, 0.09, 0.12, 0.16, 0.20]) == [6],
           "tiny interruptions do not split intentional strokes")
    expect(hits([0, 40, 0, 40, 0, 40, 0], times: [0, 0.2, 0.4, 0.5, 0.6, 0.7, 0.8]) == [6],
           "recent valid turns are recognized even after a slower approach")
    var p = ShakeGesturePolicy()
    expect(!p.sample(x: 100, at: 0), "pointer traffic without a window drag is ignored")
    p.begin(x: 0, at: 0)
    let pattern = [40.0, 0, 40, 0]
    func stroke(_ start: Double) -> Bool {
        var fired = false
        for (index, x) in pattern.enumerated() {
            if p.sample(x: x, at: start + Double(index + 1) * 0.05) { fired = true }
        }
        return fired
    }
    expect(stroke(0), "a valid drag arms its pocket")
    p.end()
    expect(!p.sample(x: -300, at: 0.22), "mouse-up ends collection immediately")
    p.begin(x: 0, at: 0.3)
    expect(!stroke(0.3), "the 1.2s cooldown survives a second mouse-down")
    p.end()
    p.begin(x: 0, at: 1.4)
    expect(stroke(1.4), "a new deliberate shake can trigger after cooldown")

    var lagged = ShakeGesturePolicy()
    lagged.begin(x: 0, at: 0)
    let unverified = pattern.enumerated().map { index, x in
        lagged.sample(x: x, at: fast[index + 1], windowMoved: false)
    }
    expect(!unverified.contains(true), "an unconfirmed window cannot claim a shake or consume its cooldown")
    lagged.begin(x: 0, at: 0.4)
    let verified = pattern.enumerated().map { index, x in
        lagged.sample(x: x, at: 0.4 + fast[index + 1], windowMoved: index > 0)
    }
    expect(verified == [false, false, false, true],
           "a delayed first window frame does not erase the first stroke of a real drag")
}
