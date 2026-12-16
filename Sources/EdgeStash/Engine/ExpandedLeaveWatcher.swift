import AppKit
import ApplicationServices
import EdgeStashLogic

final class ExpandedLeaveWatcher {
    typealias FrameSample = (observed: CGRect, placement: CGRect, readAt: Date)
    var leaveTimer: Timer?
    var suspendsLeaveForBorrow = false { didSet { outsideSince = nil } }
    var outsideSince: Date?
    var diagnosticLeaveReason: String?
    var leaveFrameSample: FrameSample?
    var lastLeaveMouseLocation: CGPoint?
    private var coverSample: (point: CGPoint, time: Date, covered: Bool)?
    var pendingGeometryDetach: DispatchWorkItem?
    private var geometryRevision: UInt = 0
    var externalGeometryWasDragged = false
    var ignoringGeometryNotifications = false

    func start(for session: StashSession) {
        stop()
        guard session.isExpanded, !session.isPinned, !session.busy else { return }
        leaveTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self, weak session] timer in
            guard let self, let session, self.leaveTimer === timer else { timer.invalidate(); return }
            self.checkLeaveToCollapse(session)
        }
        session.diagnoseLeaveGate("watch-started")
    }

    func stop() {
        leaveTimer?.invalidate()
        leaveTimer = nil
        outsideSince = nil
        leaveFrameSample = nil
        lastLeaveMouseLocation = nil
        coverSample = nil
    }

    func tearDown() {
        stop()
        pendingGeometryDetach?.cancel()
        pendingGeometryDetach = nil
        externalGeometryWasDragged = false
    }

    func updatePinForLeave(at mouse: CGPoint, needsRefresh: Bool, refresh: () -> Void) -> Bool {
        if lastLeaveMouseLocation != mouse || needsRefresh { refresh() }
        guard suspendsLeaveForBorrow else { return true }
        lastLeaveMouseLocation = mouse
        outsideSince = nil
        return false
    }

    private func checkLeaveToCollapse(_ session: StashSession) {
        guard !session.environmentGate.state.blocksUserGeometry else { session.diagnoseLeaveGate("environment-quiet"); return }
        guard !session.awaitingWindowControl, !session.recoveryEpochActive else { session.diagnoseLeaveGate("window-control-wait"); return }
        let mouse = NSEvent.mouseLocation
        guard updatePinForLeave(at: mouse, needsRefresh: session.isPinned || session.pinWindow.isVisible,
                                refresh: session.refreshPinControl) else { return }
        guard session.phase == .expanded, !session.busy else { session.diagnoseLeaveGate("phase-or-busy"); return }
        guard PinControlPolicy.shouldAutoCollapse(isPinned: session.isPinned) else { session.diagnoseLeaveGate("pinned"); return }
        if session.usingSharedMinimize { session.diagnoseLeaveGate("owned-minimize"); return }
        let now = session.services.clock.now
        if NSEvent.pressedMouseButtons != 0 {
            session.diagnoseLeaveGate("mouse-button")
            outsideSince = nil
            lastLeaveMouseLocation = mouse
            return
        }
        let frame: CGRect
        if let sample = leaveFrameSample, sample.placement == session.restoreFrame,
           now.timeIntervalSince(sample.readAt) < 1.0 {
            frame = sample.observed
        } else {
            guard let live = session.services.control.frame(of: session.windowElement) ?? session.restoreFrame else {
                session.diagnoseLeaveGate("no-frame")
                return
            }
            // A live resize can precede the saved placement update. Hit-test
            // the observed frame on every tick without changing that placement.
            leaveFrameSample = session.restoreFrame.map { (live, $0, now) }
            frame = live
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let windowAppKit = StashGeometryPolicy.appKitRect(fromQuartz: frame, primaryHeight: primaryHeight)
        let screen = session.displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) }
            ?? session.owningDisplay(for: frame, screens: screens, primaryHeight: primaryHeight)?.1
            ?? NSScreen.main
        let pinFrames = PinControlPolicy.frames(
            edge: session.edge ?? .left,
            windowAppKit: windowAppKit,
            screenAppKit: screen?.frame ?? windowAppKit
        )
        let geometricallyOutside = !PinControlPolicy.pointerBlocksAutoCollapse(
            mouseAppKit: mouse,
            windowAppKit: windowAppKit,
            gateSpanX: Preferences.shared.gateSpanX,
            gateSpanY: Preferences.shared.gateSpanY,
            triggerRect: pinFrames.triggerRect,
            safeRect: pinFrames.safeRect
        )
        // A sibling can cover this window even while the pointer remains
        // inside its rectangle. Avoid a window-list read outside the window,
        // in the pin corridor, or on every stationary timer tick.
        var covered = false
        if windowAppKit.contains(mouse), !pinFrames.triggerRect.contains(mouse),
           !pinFrames.safeRect.contains(mouse), let id = session.windowID {
            if let sample = coverSample, sample.point == mouse, now.timeIntervalSince(sample.time) < 0.25 {
                covered = sample.covered
            } else {
                let point = CGPoint(x: mouse.x, y: StashGeometryPolicy.quartzOriginY(
                    appKitY: mouse.y, height: 0, primaryHeight: primaryHeight))
                if let top = WindowSurfacePolicy.frontmostWindow(
                    at: point, in: session.services.surface.onScreenWindows() ?? []) {
                    covered = top.pid != session.pid || top.windowID != id
                }
                coverSample = (mouse, now, covered)
            }
        } else {
            coverSample = nil
        }
        lastLeaveMouseLocation = mouse
        guard geometricallyOutside || covered else {
            outsideSince = nil
            session.diagnoseLeaveGate("inside-window-or-pin")
            return
        }
        session.diagnoseLeaveGate(covered ? "covered-window" : "outside-dwell")
        if outsideSince == nil { outsideSince = now }
        if LeaveCollapsePolicy.shouldCollapse(outsideSince: outsideSince, now: now) {
            outsideSince = nil
            let accepted = session.collapse(source: .automatic)
            session.diagnose("session.auto-collapse", ["accepted": accepted])
        }
    }

    func deferGeometry(for session: StashSession) {
        pendingGeometryDetach?.cancel()
        geometryRevision &+= 1
        let revision = geometryRevision
        let lifecycle = session.lifecycleGeneration
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, session.lifecycleGeneration == lifecycle else { return }
            self.pendingGeometryDetach = nil
            if (NSEvent.pressedMouseButtons & 1) != 0 {
                self.deferGeometry(for: session)
            } else {
                let deferred = session.services.control.deferWhileAXBusy(pid: session.pid, owner: self) { [weak self, weak session] in
                    guard let self, let session, session.lifecycleGeneration == lifecycle,
                          self.geometryRevision == revision else { return }
                    if NSEvent.pressedMouseButtons & 1 != 0 { self.deferGeometry(for: session) }
                    else { self.reconcileExternalGeometry(session) }
                }
                if deferred { return }
                self.reconcileExternalGeometry(session)
            }
        }
        pendingGeometryDetach = work
        session.services.clock.scheduleMain(after: ScreenSetSettlePolicy.geometryDetachDeferral) { work.perform() }
    }

    private func reconcileExternalGeometry(_ session: StashSession) {
        guard !session.environmentGate.state.blocksUserGeometry, !session.awaitingWindowControl,
              !session.busy, session.confirmations.compensation == nil else { return }
        if session.environmentGate.onReconcileUnannouncedTopology?() == true { return }
        guard let edge = session.edge, let displayID = session.displayID else { return }
        guard let minimized = session.services.control.isMinimized(session.windowElement) else {
            session.markWindowControlUnavailable()
            return
        }
        let wasDragged = externalGeometryWasDragged && !minimized
        externalGeometryWasDragged = false
        if wasDragged { session.cancelPendingRecovery() }
        if session.pendingScreenSetRecovery != nil {
            // A late system move must not refresh a blocked seam independently
            // and clear its original expanded/pinned target or retry budget.
            session.onControlReady?(session)
            return
        }
        // A minimized window need not expose bounds at all. Its saved frame
        // is only an input to the ignore decision, never new desktop geometry.
        let observedFrame = session.services.control.frame(of: session.windowElement)
        guard let frame = observedFrame ?? (minimized ? session.restoreFrame : nil) else { return }
        let displays = DisplayCatalog.adjacencyGeometries()
        if !wasDragged, !minimized, session.isCollapsed, session.presentation == .slideOffscreen,
           let source = displays.first(where: { $0.id == displayID }), let saved = session.restoreFrame {
            if session.recoveryEpochActive { session.onControlReady?(session); return }
            let surface = session.windowID.flatMap {
                session.services.surface.recoverySurface(windowID: $0, pid: session.pid)
            }
            let expected = CGRect(origin: StashGeometryPolicy.visualHiddenOrigin(edge: edge, frame: saved,
                display: source.frame, lockedWidth: saved.width), size: saved.size)
            let park = OuterParkPolicy.observe(axFrame: frame, surfaceFrame: surface?.frame, minimized: minimized,
                expected: expected, display: source.frame, others: displays.filter { $0.id != displayID }.map(\.frame),
                edge: edge, frameWritten: true, alphaSet: true, observedAlpha: surface?.alpha, settled: true)
            guard case let .failed(reason) = park else { return }
            let overlap = WindowRecoveryPolicy.visibleOverlapWidth(of: frame, on: source.frame)
            if overlap > 0.5, overlap < frame.width - 0.5, reason != .bledOntoNeighbor, reason != .frameUnreadable,
               session.upgradeOuterPark(reason, on: source, merged: false, details: [
                   "stage": "lateClamp", "display": source.id, "edge": edge == .left ? "left" : "right",
                   "visibleOverlap": String(format: "%.1f", Double(overlap)),
                   "observedAlpha": surface?.alpha.map { String(format: "%.2f", Double($0)) } ?? "n/a"
               ], late: true) { return }
            // Never rebind to the neighbor because of a system clamp. An
            // acknowledged minimize that lost control already has a retry owner.
            if !session.awaitingWindowControl, !session.presentationRequests.hasOutstandingRequest,
               !session.refreshCollapsePresentation(), !session.awaitingWindowControl {
                session.shutdown(event: .visibleFallback)
            }
            return
        }
        let action = StashSessionPolicy.externalGeometryAction(
            phase: session.phase, presentation: session.presentation, frame: frame,
            displayID: displayID, edge: edge, displays: displays,
            wasDragged: wasDragged, minimized: minimized, isBusy: session.busy,
            screenSetQuiet: session.environmentGate.state.blocksUserGeometry,
            recovering: session.recoveryEpochActive
        )
        session.diagnose("session.external-geometry", ["action": String(describing: action), "dragged": wasDragged,
                                               "minimized": minimized,
                                               "observedFrame": observedFrame.map {
                                                   [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)]
                                               } ?? []])
        switch action {
        case .ignore:
            break
        case .none:
            if session.phase == .expanded, frame != session.restoreFrame,
               let display = displays.first(where: { $0.id == displayID }) {
                session.adoptExpandedGeometry(frame: frame, display: display)
            }
        case .detach:
            session.shutdown(event: .detachedFromEdge)
        case .repairHidden:
            if session.recoveryEpochActive {
                // The existing coordinator owns this target and its budget.
                // A late AXMoved must not bypass it with another write.
                session.onControlReady?(session)
                return
            }
            if !session.refreshCollapsePresentation(), !session.awaitingWindowControl { session.shutdown(event: .visibleFallback) }
        case let .rebind(destinationID, side):
            guard let display = displays.first(where: { $0.id == destinationID }) else { return }
            session.adoptExternalPlacement(frame: frame, display: display, edge: side)
        }
    }
}

extension StashSession {
    var leaveTimer: Timer? {
        get { leaveWatcher.leaveTimer }
        set { leaveWatcher.leaveTimer = newValue }
    }
    var outsideSince: Date? {
        get { leaveWatcher.outsideSince }
        set { leaveWatcher.outsideSince = newValue }
    }
    var diagnosticLeaveReason: String? {
        get { leaveWatcher.diagnosticLeaveReason }
        set { leaveWatcher.diagnosticLeaveReason = newValue }
    }
    var leaveFrameSample: ExpandedLeaveWatcher.FrameSample? {
        get { leaveWatcher.leaveFrameSample }
        set { leaveWatcher.leaveFrameSample = newValue }
    }
    var pendingGeometryDetach: DispatchWorkItem? {
        get { leaveWatcher.pendingGeometryDetach }
        set { leaveWatcher.pendingGeometryDetach = newValue }
    }
    var externalGeometryWasDragged: Bool {
        get { leaveWatcher.externalGeometryWasDragged }
        set { leaveWatcher.externalGeometryWasDragged = newValue }
    }
    var ignoringGeometryNotifications: Bool {
        get { leaveWatcher.ignoringGeometryNotifications }
        set { leaveWatcher.ignoringGeometryNotifications = newValue }
    }

    func startLeaveWatch() { leaveWatcher.start(for: self) }
    func scheduleDeferredGeometryReconciliation() { leaveWatcher.deferGeometry(for: self) }

    func finishManagedGeometryGesture(from initialFrame: CGRect) {
        guard isManaged, let frame = captureGestureFrame,
              StashSessionPolicy.isWindowDrag(from: initialFrame, to: frame) else { return }
        if awaitingWindowControl {
            // Pointer ownership and fresh WindowServer geometry identify a drag
            // even while the old AX wrapper is unreadable.
            restoreFrame = frame
            shutdown(event: .detachedFromEdge)
            return
        }
        externalGeometryWasDragged = true
        scheduleDeferredGeometryReconciliation()
    }

    func noteFallbackDrag(from initialFrame: CGRect) {
        guard pendingScreenSetRecovery != nil || pendingVisibleFallbackOrigin != nil, isIdle,
              let frame = captureGestureFrame,
              StashSessionPolicy.isWindowDrag(from: initialFrame, to: frame) else { return }
        restoreFrame = frame
        cancelPendingRecovery()
        if let windowID {
            environmentGate.onForgetPlacement?(windowID, bundleID, false)
        }
        diagnose("session.recovery-cancelled-by-drag")
    }

    func adoptExternalPlacement(frame: CGRect, display: DisplayGeometry, edge: DisplayEdge) {
        if self.displayID != display.id || self.edge != edge {
            outerMinimizeFallbackAnchor = nil
        }
        self.edge = edge
        displayID = display.id
        restoreFrame = frame
        rescueDisplayFrame = display.frame
        lockedWidth = frame.width
        preferredSize = frame.size
        preferredRelativeY = StashGeometryPolicy.relativeY(of: frame, in: display.visibleFrame)
        if !refreshCollapsePresentation(), !awaitingWindowControl { shutdown(event: .visibleFallback) }
    }

    func adoptExpandedGeometry(frame: CGRect, display: DisplayGeometry) {
        guard let edge, frame.width > 0, frame.height > 0 else { return }
        // AX has already accepted this geometry. Update signals and rescue
        // without issuing another frame write back to the app.
        restoreFrame = frame
        lockedWidth = frame.width
        preferredSize = frame.size
        preferredRelativeY = StashGeometryPolicy.relativeY(of: frame, in: display.visibleFrame)
        rescueVisibleFrame = frame
        rescueDisplayFrame = display.frame
        let natural = classifyEdge(edge, on: display, frame: frame, in: DisplayCatalog.adjacencyGeometries())
        presentation = outerMinimizeFallbackAnchor == nil ? natural : .systemMinimize
        if presentation == .systemMinimize { refreshSeamSpaceAvailability() }
        rescue.persist(session: self)
        showMarker(windowQuartz: frame)
        refreshPinControl()
        notifyChanged()
    }
}
