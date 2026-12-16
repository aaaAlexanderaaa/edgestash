import Foundation

/// A release still decides whether to stash; this detector only signals a pocket opening.
public struct ShakeGesturePolicy {
    private struct Point {
        let x: Double
        let time: TimeInterval
    }

    private static let minimumLeg = 24.0
    private static let maximumLeg = 260.0
    private static let interval = 0.450
    private static let cooldown = 1.2

    private var low: Point?
    private var high: Point?
    private var direction = 0
    private var turns: [Point] = []
    private var lastSample: TimeInterval?
    private var lastTrigger: TimeInterval?

    public init() {}

    public mutating func begin(x: Double, at time: TimeInterval) {
        end()
        guard x.isFinite, time.isFinite else { return }
        low = Point(x: x, time: time)
        high = low
        lastSample = time
    }

    public mutating func end() {
        low = nil
        high = nil
        turns.removeAll(keepingCapacity: true)
        lastSample = nil
        direction = 0
    }

    public mutating func sample(x: Double, at time: TimeInterval, windowMoved: Bool = true) -> Bool {
        guard let previous = lastSample, let lo = low, let hi = high else { return false }
        guard x.isFinite, time.isFinite else { end(); return false }
        guard time >= previous, time <= previous + Self.interval else {
            begin(x: x, at: time)
            return false
        }
        lastSample = time
        let point = Point(x: x, time: time)
        if direction == 0 {
            if x - lo.x >= Self.minimumLeg {
                turns = [lo]
                direction = 1
                high = point
            } else if hi.x - x >= Self.minimumLeg {
                turns = [hi]
                direction = -1
                low = point
            } else {
                if x <= lo.x { low = point }
                if x >= hi.x { high = point }
            }
            return false
        }

        // Only a full opposing leg confirms a reversal; tiny excursions do not split a stroke.
        let extreme = direction > 0 ? hi : lo
        let retreat = Double(direction) * (extreme.x - x)
        if retreat <= 0 {
            if direction > 0 { high = point } else { low = point }
            return false
        }
        guard retreat >= Self.minimumLeg else { return false }
        if turns.count == 4 { turns.removeFirst() }
        turns.append(extreme)
        direction = -direction
        if direction > 0 { high = point } else { low = point }

        // Keep the original stroke if WindowServer lags an early sample.
        // Only a verified window move may trigger or consume the cooldown.
        guard windowMoved, turns.count == 4, time <= turns[0].time + Self.interval,
              lastTrigger.map({ time >= $0 + Self.cooldown }) ?? true else { return false }
        let path = turns + [point]
        for (a, b) in zip(path, path.dropFirst()) {
            guard (Self.minimumLeg...Self.maximumLeg).contains(abs(b.x - a.x)) else { return false }
        }
        begin(x: x, at: time)
        lastTrigger = time
        return true
    }
}
