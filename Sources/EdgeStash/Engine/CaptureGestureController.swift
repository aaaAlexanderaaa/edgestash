import AppKit
import EdgeStashLogic

final class CaptureGestureController {
    private struct CaptureGesture {
        weak var session: StashSession?
        let initialFrame: CGRect
        let down: CGPoint
        let hitID: UInt32
        let binding: UInt
        let lifecycle: Int
        let managed: Bool
        var recoveryOnly: Bool

        var currentSession: StashSession? {
            guard let session, WindowRecoveryPolicy.acceptsCallback(
                binding: binding, currentBinding: session.windowBindingGeneration,
                lifecycle: lifecycle, currentLifecycle: session.lifecycleGeneration
            ), session.isManaged == managed else { return nil }
            return session
        }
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
                guard let self, self.shiftClaimsCapture else { return }
                self.claimExplicitDrag()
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

    func claimShakeDrag() { claimExplicitDrag() }

    private func hasPendingPlacement(_ session: StashSession) -> Bool {
        session.pendingScreenSetRecovery != nil || session.pendingVisibleFallbackOrigin != nil
    }

    private func claimExplicitDrag() {
        guard let session = gesture?.session, session.isIdle else { return }
        // A pocket owns the drop, not a user's decision to move a visible
        // fallback. Keep only that bookkeeping until this drag ends.
        if retry == nil && hasPendingPlacement(session) { gesture?.recoveryOnly = true }
        else { cancelGesture() }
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
        let recoveryOnly = session.isIdle && shiftClaimsCapture
        if recoveryOnly && !hasPendingPlacement(session) { return }
        // Existing one-offs still need drag-back and geometry reconciliation.
        let binding = session.windowBindingGeneration, lifecycle = session.lifecycleGeneration
        guard session.isManaged || hasPendingPlacement(session) || admits(session),
              let frame = session.captureGestureFrame else { return }
        gesture = CaptureGesture(session: session, initialFrame: frame, down: point,
                                 hitID: hit.windowID, binding: binding, lifecycle: lifecycle,
                                 managed: session.isManaged, recoveryOnly: recoveryOnly)
    }

    private func mouseUp(at point: CGPoint) {
        onMouseUp?()
        guard retry == nil else { return }
        guard let gesture, StashSessionPolicy.hasDragTranslation(from: gesture.down, to: point) else {
            cancelGesture()
            return
        }
        attemptCapture(release: point, started: services.clock.uptime, attempt: 0, generation: captureRetryGeneration)
    }

    private func attemptCapture(release: CGPoint, started: TimeInterval, attempt: Int, generation: UInt) {
        guard generation == captureRetryGeneration else { return }
        guard let gesture, let session = gesture.currentSession,
              inventory.sessions.contains(where: { $0 === session }) else { cancelGesture(); return }
        guard let number = session.resolveCaptureWindowID(matching: gesture.hitID) else {
            if !scheduleRecheck(release: release, started: started, attempt: attempt, generation: generation) { cancelGesture() }
            return
        }
        guard number == gesture.hitID else { cancelGesture(); return }
        if session.isManaged {
            cancelGesture()
            session.finishManagedGeometryGesture(from: gesture.initialFrame)
            return
        }
        session.noteFallbackDrag(from: gesture.initialFrame)
        guard !gesture.recoveryOnly, session.isIdle, admits(session) else { cancelGesture(); return }
        if session.considerCapture(atQuartz: release, initialFrame: gesture.initialFrame) {
            inventory.remember(session)
            cancelGesture()
            return
        }
        if !scheduleRecheck(release: release, started: started, attempt: attempt, generation: generation) {
            let screens = NSScreen.screens
            let displays = DisplayCatalog.adjacencyGeometries(screens: screens)
            if let current = services.control.frame(of: session.windowElement),
               StashSessionPolicy.isWindowDrag(from: gesture.initialFrame, to: current),
               let display = StashGeometryPolicy.owningDisplay(for: current, in: displays),
               current.minX <= display.frame.minX + StashGeometryPolicy.captureBand
                   || current.maxX >= display.frame.maxX - StashGeometryPolicy.captureBand {
                let nearLeft = current.minX <= display.frame.minX + StashGeometryPolicy.captureBand
                let nearRight = current.maxX >= display.frame.maxX - StashGeometryPolicy.captureBand
                let isStandard = services.control.isStandardWindow(session.windowElement)
                let minimized = services.control.isMinimized(session.windowElement)
                let fullScreen = services.control.isFullScreen(session.windowElement)
                let reason: String
                if session.awaitingWindowControl { reason = "awaitingWindowControl" }
                else if session.usingSharedMinimize { reason = "pendingMinimizeOwnership" }
                else if session.busy { reason = "sessionBusy" }
                else if session.environmentGate.state.blocksUserGeometry { reason = "environmentBlocked" }
                else if !isStandard { reason = "nonStandardWindow" }
                else if fullScreen == true { reason = "fullScreenWindow" }
                else if fullScreen == nil { reason = "fullScreenUnreadable" }
                else if minimized != false { reason = minimized == true ? "minimizedWindow" : "minimizedUnreadable" }
                else if session.windowID == nil { reason = "missingWindowNumber" }
                else if let screen = DisplayCatalog.screen(withID: display.id, screens: screens) {
                    let selection = Preferences.shared.displayEdgeSelection(
                        for: ConnectedDisplay(
                            id: display.id,
                            name: screen.localizedName,
                            frame: screen.frame,
                            isMain: DisplayCatalog.displayID(for: screen).map { CGDisplayIsMain($0) != 0 } ?? false
                        ),
                        screens: screens
                    )
                    let snapSide = Preferences.shared.snapPreference(for: session.bundleID)
                    let dockSide = DisplayEdgePolicy.blockedDockSide(
                        for: display,
                        in: displays,
                        dockSide: Preferences.shared.resolvedDockSide()
                    )
                    if let edge = StashGeometryPolicy.preferredCaptureEdge(
                        windowFrame: current, display: display, snapSide: snapSide,
                        blockedDockSide: dockSide, selection: selection
                    ) {
                        reason = StashGeometryPolicy.pointerAllowsEdgeCapture(
                            mouse: release, edge: edge, displayFrame: display.frame, windowFrame: current
                        ) ? "captureCommitFailed" : "pointerOutside"
                    } else {
                        let touched: [DisplayEdge] = (nearLeft ? [.left] : []) + (nearRight ? [.right] : [])
                        if touched.allSatisfy({ !selection.isEnabled($0) }) {
                            reason = "edgeDisabledOnDisplay"
                        } else if touched.allSatisfy({ !StashSessionPolicy.snapSideAllows(edge: $0, snapSide: snapSide) }) {
                            reason = "appSnapSideDisallowed"
                        } else if touched.allSatisfy({
                            ($0 == .left && dockSide == "left") || ($0 == .right && dockSide == "right")
                        }) {
                            reason = "blockedByDock"
                        } else {
                            reason = "edgeDisallowed"
                        }
                    }
                } else {
                    reason = "edgeDisallowedOrPointerOutside"
                }
                StashDiagnostics.recordFailure(
                    category: .captureRejected,
                    event: "capture.drag-rejected",
                    reason: reason,
                    appBundleID: session.bundleID,
                    details: ["display": display.id]
                )
            }
            cancelGesture()
            return
        }
    }

    private func scheduleRecheck(release: CGPoint, started: TimeInterval, attempt: Int, generation: UInt) -> Bool {
        guard generation == captureRetryGeneration, let next = StashSessionPolicy.nextCaptureRecheck(
            after: attempt, elapsed: services.clock.uptime - started
        ) else { return false }
        // Retry AX identity and geometry against the original release, not a later move.
        retry = services.clock.scheduleMain(after: next.delay) { [weak self] in
            self?.attemptCapture(release: release, started: started, attempt: next.attempt, generation: generation)
        } as? DispatchWorkItem
        return true
    }
}
