import AppKit
import EdgeStashLogic

final class CaptureGestureController {
    private struct CaptureGesture {
        weak var session: StashSession?
        let initialFrame: CGRect
        let down: CGPoint
    }

    private let inventory: WindowInventoryService
    private let input: InputMonitorService
    private let settings: SettingsRepository
    private let services: PlatformServices
    private var subscription: UUID?
    private var gesture: CaptureGesture?
    private var captureRetryGeneration: UInt = 0
    private var retry: DispatchWorkItem?
    var pocketIsActive: () -> Bool = { false }
    var onMouseUp: (() -> Void)?

    init(inventory: WindowInventoryService, input: InputMonitorService,
         settings: SettingsRepository, services: PlatformServices = .live) {
        self.inventory = inventory
        self.input = input
        self.settings = settings
        self.services = services
    }

    func start() {
        guard subscription == nil else { return }
        subscription = input.subscribe { [weak self] event in
            switch event {
            case .leftDown(let point, _): self?.mouseDown(at: point)
            case .leftUp(let point, _): self?.mouseUp(at: point)
            case .flagsChanged, .resync:
                guard let self, self.gesture?.session?.isIdle == true, self.shiftClaimsCapture else { return }
                self.cancelGesture()
            default: break
            }
        }
    }

    func stop() {
        if let subscription { input.unsubscribe(subscription) }
        subscription = nil
        cancelGesture()
    }

    deinit { stop() }

    private func cancelGesture() {
        captureRetryGeneration &+= 1
        retry?.cancel()
        retry = nil
        gesture = nil
    }

    func claimShakeDrag() {
        guard gesture?.session?.isIdle == true else { return }
        cancelGesture()
    }

    private var shiftClaimsCapture: Bool {
        input.modifierFlags & NSEvent.ModifierFlags.shift.rawValue != 0 && pocketIsActive()
    }

    private func admits(_ session: StashSession) -> Bool {
        let doc = settings.document
        return CaptureScopePolicy.admitsPassiveDrag(bundleID: session.bundleID, scope: doc.captureScope,
            whitelisted: doc.apps[session.bundleID]?.stashOn == true, excluded: doc.excludedBundleIDs.contains(session.bundleID))
    }

    private func mouseDown(at point: CGPoint) {
        cancelGesture()
        let sessions = inventory.sessions
        guard !sessions.isEmpty,
              let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: services.surface.onScreenWindows() ?? []) else { return }
        sessions.filter { $0.pid == hit.pid }.forEach { $0.noteDirectInteraction() }
        let candidates = sessions.filter { $0.isIdle || $0.isExpanded || ($0.awaitingWindowControl && $0.pendingScreenSetRecovery != nil) }
        let hits = candidates.map { StashSessionPolicy.CaptureHit(windowID: $0.windowID, pid: $0.pid) }
        guard let index = StashSessionPolicy.captureSessionIndex(hitWindowID: hit.windowID, hitPID: hit.pid, sessions: hits) else { return }
        let session = candidates[index]
        if session.isIdle && shiftClaimsCapture { return }
        // Existing one-offs still need drag-back and geometry reconciliation.
        guard session.isManaged || session.pendingScreenSetRecovery != nil || admits(session),
              let frame = session.captureGestureFrame else { return }
        session.resolveWindowID(fallback: hit.windowID)
        gesture = CaptureGesture(session: session, initialFrame: frame, down: point)
    }

    private func mouseUp(at point: CGPoint) {
        onMouseUp?()
        guard let gesture, let session = gesture.session,
              StashSessionPolicy.hasDragTranslation(from: gesture.down, to: point),
              inventory.sessions.contains(where: { $0 === session }) else { cancelGesture(); return }
        if session.isManaged {
            cancelGesture()
            session.finishManagedGeometryGesture(from: gesture.initialFrame)
            return
        }
        session.noteFallbackDrag(from: gesture.initialFrame)
        attemptCapture(release: point, attempt: 0, generation: captureRetryGeneration)
    }

    private func attemptCapture(release: CGPoint, attempt: Int, generation: UInt) {
        guard generation == captureRetryGeneration else { return }
        guard let gesture, let session = gesture.session,
              inventory.sessions.contains(where: { $0 === session }), admits(session) else { cancelGesture(); return }
        if session.considerCapture(atQuartz: release, initialFrame: gesture.initialFrame) {
            inventory.remember(session)
            cancelGesture()
            return
        }
        let delays = StashSessionPolicy.captureRecheckDelays()
        guard attempt < delays.count else { cancelGesture(); return }
        // Retry AX geometry against the original release, not a later move.
        retry = services.clock.scheduleMain(after: delays[attempt]) { [weak self] in
            self?.attemptCapture(release: release, attempt: attempt + 1, generation: generation)
        } as? DispatchWorkItem
    }
}
