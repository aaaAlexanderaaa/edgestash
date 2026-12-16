import ApplicationServices
import CoreVideo
import EdgeStashLogic
import Foundation

/// Executes one presentation plan of a foreign window along the display link.
///
/// Everything that describes the motion rides in a single `Slide` value, so
/// the animator only keeps pacing state: when the next write may go out, how
/// far apart refresh ticks arrive, how much clock the target's slow writes
/// have consumed, and the highest fraction already presented. The link
/// callback only wakes the main queue; every AX write and the completion run
/// there, so a slide cannot race session teardown. All motion math — spans,
/// easing, write budgets, stall refunds — lives in StashMotionPolicy.
final class StashAnimator {
    /// Endpoints are immutable. An unreflected opacity write can select
    /// the equivalent full-distance slide once, without restarting its clock.
    struct Slide {
        let target: AXUIElement
        let span: TimeInterval
        /// Refund blocked-write time against the span via
        /// `StashMotionPolicy.stallPause`. Merged strips switch without it:
        /// switching latency matters more there than a finished glide.
        let refundsClock: Bool
        var plan: StashPresentationPlan
        let windowID: UInt32?
        let services: PlatformServices
        let pid: pid_t?

        init(
            target: AXUIElement,
            span: TimeInterval,
            refundsClock: Bool,
            plan: StashPresentationPlan,
            windowID: UInt32?, services: PlatformServices = .live, pid: pid_t? = nil
        ) {
            self.target = target
            self.span = span
            self.refundsClock = refundsClock
            self.plan = plan
            self.windowID = windowID
            self.services = services
            self.pid = pid
        }
    }

    // Core Video owns the callback block; each run gets its own identity.
    // Only the main queue reads the weak reference and the current run.
    private final class LinkProxy {
        weak var animator: StashAnimator?
        init(_ animator: StashAnimator) { self.animator = animator }

        func enqueue() {
            DispatchQueue.main.async { [self] in
                guard let animator, animator.linkProxy === self else { return }
                animator.wake()
            }
        }
    }

    private var linkProxy: LinkProxy?
    private var link: CVDisplayLink?
    private var active: Slide?
    private var beganAt: CFAbsoluteTime = 0
    private var clockCredit: TimeInterval = 0
    private var nextWriteAt: CFAbsoluteTime = 0
    private var lastWakeAt: CFAbsoluteTime = 0
    private var wakeGap: TimeInterval = 0
    private var presentedFraction: CGFloat = 0
    private var writes = 0
    private var settled: ((Bool) -> Void)?
    private var finalPlacementSucceeded = false
    private var testedOpacity = false

    deinit { abort() }

    /// Starts a slide, replacing any run in flight. A zero span (reduced
    /// motion) places the window directly and settles immediately.
    func begin(_ requested: Slide, onSettled: @escaping (Bool) -> Void) {
        abort()
        var slide = requested
        testedOpacity = false
        finalPlacementSucceeded = false
        if slide.plan.changesOpacity && !slide.plan.collapsing {
            guard writeOpacity(0, slide: &slide),
                  perform(Array(slide.plan.preparation.dropFirst()), slide: slide) else {
                onSettled(false)
                return
            }
        }
        if slide.span <= 0 {
            onSettled(perform(slide.plan.completion, slide: slide))
            return
        }
        active = slide
        settled = onSettled
        beganAt = ProcessInfo.processInfo.systemUptime
        clockCredit = 0
        nextWriteAt = 0
        lastWakeAt = 0
        wakeGap = 0
        presentedFraction = 0
        writes = 0

        var created: CVDisplayLink?
        guard CVDisplayLinkCreateWithActiveCGDisplays(&created) == kCVReturnSuccess, let created else {
            finalPlacementSucceeded = perform(slide.plan.completion, slide: slide)
            finish()
            return
        }
        link = created
        let proxy = LinkProxy(self)
        linkProxy = proxy
        let installed = CVDisplayLinkSetOutputHandler(created) { _, _, _, _, _ in
            proxy.enqueue()
            return kCVReturnSuccess
        }
        guard installed == kCVReturnSuccess, CVDisplayLinkStart(created) == kCVReturnSuccess else {
            finalPlacementSucceeded = perform(slide.plan.completion, slide: slide)
            finish()
            return
        }
        // A link can start but stop delivering frames when its display
        // disappears. The same run identity and normal completion still apply.
        let deadline = slide.span * (1 + StashMotionPolicy.stallFraction) + 1.0 / 30
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak proxy] in proxy?.enqueue() }
    }

    /// Drops the run in flight without settling: the completion belongs to a
    /// session that is already going away.
    func cancel() {
        abort()
    }

    /// Main-queue tick. Refresh ticks arrive irregularly across displays, so
    /// the gap between them is averaged into the period the write budget is
    /// derived from.
    private func wake() {
        guard active != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if lastWakeAt > 0 {
            let gap = now - lastWakeAt
            wakeGap = wakeGap == 0 ? gap : (wakeGap + gap) / 2
        }
        lastWakeAt = now
        if advance(now: now) {
            finish()
        }
    }

    /// Presents the next frame; true once the slide has reached its end.
    private func advance(now: CFAbsoluteTime) -> Bool {
        guard var slide = active else { return true }
        let healthy = max(0, now - beganAt - clockCredit)
        let fraction = max(
            StashMotionPolicy.progress(elapsed: healthy, span: slide.span),
            presentedFraction
        )
        presentedFraction = fraction
        let finished = fraction >= 1

        if finished {
            // Elapsed time is not evidence that AX accepted the destination.
            // Size first, position last: a resize can itself adjust position.
            finalPlacementSucceeded = perform(slide.plan.completion, slide: slide)
            return true
        }

        let budget = StashMotionPolicy.writeInterval(linkPeriod: wakeGap > 0 ? wakeGap : nil)
        if !finished && now < nextWriteAt { return false }
        nextWriteAt = now + budget

        let writeBegan = ProcessInfo.processInfo.systemUptime
        if slide.plan.changesOpacity {
            let alpha = slide.plan.sample(fraction).alpha
            if testedOpacity || slide.plan.needsOpacityCheck(at: alpha) {
                guard writeOpacity(alpha, slide: &slide) else { return true }
                active = slide
            }
        }
        if slide.plan.movesDuringAnimation {
            let status = slide.services.control.setPositionStatus(slide.target, slide.plan.sample(fraction).position)
            if StashAX.transportFailed(status) {
                // A stalled position must not immediately trigger a size RPC
                // and a backlog of animation samples. Keep only the checked
                // destination, at the original end of the run.
                nextWriteAt = .infinity
                return false
            }
        }
        let writeSeconds = ProcessInfo.processInfo.systemUptime - writeBegan
        if slide.refundsClock {
            clockCredit += StashMotionPolicy.stallPause(
                writeSeconds: writeSeconds,
                budget: budget,
                pausedSoFar: clockCredit,
                span: slide.span
            )
        }
        if slide.plan.movesDuringAnimation && StashMotionPolicy.shouldWriteSize(writeIndex: writes, finished: finished) {
            _ = slide.services.control.setSize(slide.target, slide.plan.size)
        }
        writes += 1
        return finished
    }

    private func writeOpacity(_ alpha: CGFloat, slide: inout Slide) -> Bool {
        guard let id = slide.windowID, let pid = slide.pid,
              perform([.alpha(alpha)], slide: slide) else { return false }
        guard !testedOpacity else { return true }
        testedOpacity = true
        guard let surface = slide.services.surface.recoverySurface(windowID: id, pid: pid) else { return false }
        slide.plan = slide.plan.resolvingOpacity(requested: alpha, observed: surface.alpha)
        return slide.plan.changesOpacity || perform([.alpha(1)], slide: slide)
    }

    private func finish() {
        haltLink()
        active = nil
        let handler = settled
        settled = nil
        handler?(finalPlacementSucceeded)
    }

    private func perform(_ writes: [StashPresentationPlan.Write], slide: Slide) -> Bool {
        StashPresentationPlan.perform(writes) { write in
            switch write {
            case let .frame(frame): return slide.services.control.setFrame(slide.target, frame)
            case let .position(point): return slide.services.control.setPositionStatus(slide.target, point) == .success
            case let .alpha(alpha):
                guard let windowID = slide.windowID, let pid = slide.pid,
                      slide.services.surface.belongsToProcess(windowID: windowID, pid: pid) else { return false }
                return slide.services.surface.setAlpha(windowID: windowID, alpha: Float(alpha))
            }
        }
    }

    private func abort() {
        haltLink()
        active = nil
        settled = nil
    }

    private func haltLink() {
        linkProxy = nil
        if let link {
            if CVDisplayLinkIsRunning(link) { CVDisplayLinkStop(link) }
            self.link = nil
        }
    }
}
