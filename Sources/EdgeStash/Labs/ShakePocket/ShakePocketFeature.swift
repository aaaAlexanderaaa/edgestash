import AppKit
import EdgeStashLogic

@MainActor
final class ShakePocketFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let inset: () -> InsetPocketFeature?
    private let now: () -> TimeInterval
    private let claimDrag: () -> Void
    private weak var context: EngineFeatureContext?
    private weak var attached: InsetPocketFeature?
    private var detector = ShakeGesturePolicy()
    private var deadline: TimeInterval?
    private var expiry: FeatureTimerToken?
    private var closest: CGFloat = .infinity
    private var previousPoint: CGPoint?
    private static let idleLimit: TimeInterval = 1.2

    init(spec: FeatureSpec, inset: @escaping () -> InsetPocketFeature?,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         claimDrag: @escaping () -> Void = {}) {
        self.spec = spec
        self.inset = inset
        self.now = now
        self.claimDrag = claimDrag
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        attached = inset()
        attached?.shake = self
    }

    func deactivate() {
        attached?.detachShake(self)
        end()
        attached = nil
        context = nil
    }

    func begin(at pointer: CGPoint) {
        end()
        detector.begin(x: Double(pointer.x), at: now())
    }

    func recognizes(_ point: CGPoint, windowMoved: Bool) -> Bool {
        context?.isCurrent == true && detector.sample(x: Double(point.x), at: now(), windowMoved: windowMoved)
    }

    func didArm(at point: CGPoint, target: CGRect, cancel: @escaping () -> Void) {
        guard context?.isCurrent == true else { return }
        claimDrag()
        closest = abs(point.x - target.midX)
        previousPoint = point
        deadline = now() + Self.idleLimit
        scheduleExpiry(cancel)
    }

    private func scheduleExpiry(_ cancel: @escaping () -> Void) {
        guard let deadline, let context, context.isCurrent else { return }
        let remaining = deadline - now()
        guard remaining > 0 else { cancel(); return }
        expiry = context.schedule(after: remaining) { [weak self] in
            self?.expiry = nil
            self?.scheduleExpiry(cancel)
        }
    }

    var acceptsRelease: Bool { context?.isCurrent == true && deadline.map { now() < $0 } == true }

    func advance(_ point: CGPoint, toward target: CGRect) -> Bool {
        guard acceptsRelease else { return false }
        let distance = abs(point.x - target.midX)
        guard distance <= closest + InsetPocketPolicy.approachThreshold else { return false }
        closest = min(closest, distance)
        if point != previousPoint {
            previousPoint = point
            deadline = now() + Self.idleLimit
        }
        return true
    }

    func end() {
        detector.end()
        if let expiry { context?.cancel(expiry) }
        expiry = nil
        deadline = nil
        previousPoint = nil
    }
}
