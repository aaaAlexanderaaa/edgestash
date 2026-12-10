import AppKit
import ApplicationServices
import EdgeStashLogic

final class ExpandedLeaveWatcher {
    typealias FrameSample = (observed: CGRect, placement: CGRect, readAt: Date)
    var leaveTimer: Timer?
    var suspendsLeaveForBorrow = false { didSet { outsideSince = nil } }
    var outsideSince: Date?
    var lastSiblingInteractionAt: Date?
    var diagnosticLeaveReason: String?
    var leaveFrameSample: FrameSample?
    var lastLeaveMouseLocation: CGPoint?
    var lastLeaveSiblingCheckResult = false
    var pendingGeometryDetach: DispatchWorkItem?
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
        lastLeaveSiblingCheckResult = false
    }

    func tearDown() {
        stop()
        pendingGeometryDetach?.cancel()
        pendingGeometryDetach = nil
        externalGeometryWasDragged = false
        lastSiblingInteractionAt = nil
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
        let mouseMoved = lastLeaveMouseLocation != mouse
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
        var pointerInSibling = false
        var siblingFocused = false
        if geometricallyOutside {
            if mouseMoved || outsideSince == nil {
                let mouseQuartz = CGPoint(
                    x: mouse.x,
                    y: StashGeometryPolicy.quartzOriginY(appKitY: mouse.y, height: 0, primaryHeight: primaryHeight)
                )
                lastLeaveSiblingCheckResult = WindowSurfacePolicy.isPointerInSiblingWindow(
                    pid: session.pid,
                    excluding: session.windowID,
                    at: mouseQuartz, in: session.services.surface.onScreenWindows() ?? []
                )
            }
            pointerInSibling = lastLeaveSiblingCheckResult
            if pointerInSibling {
                lastSiblingInteractionAt = now
            } else {
                siblingFocused = isSiblingWindowFocused(session)
            }
        } else {
            lastLeaveSiblingCheckResult = false
        }
        lastLeaveMouseLocation = mouse
        guard LeaveCollapsePolicy.countsAsInside(
            geometricallyOutside: geometricallyOutside,
            pointerInSibling: pointerInSibling,
            siblingFocused: siblingFocused,
            lastSiblingInteractionAt: lastSiblingInteractionAt,
            now: now
        ) else {
            session.diagnoseLeaveGate("outside-dwell")
            if outsideSince == nil { outsideSince = now }
            if LeaveCollapsePolicy.shouldCollapse(outsideSince: outsideSince, now: now) {
                outsideSince = nil
                let accepted = session.collapse(source: .automatic)
                session.diagnose("session.auto-collapse", ["accepted": accepted])
            }
            return
        }
        session.diagnoseLeaveGate(!geometricallyOutside ? "inside-window-or-pin"
            : pointerInSibling ? "sibling-pointer" : siblingFocused ? "sibling-focused" : "sibling-grace")
        outsideSince = nil
    }

    /// The app is frontmost and its focused window is a sibling of the stashed
    /// one: the user is working with the app, so the expanded stash stays out.
    private func isSiblingWindowFocused(_ session: StashSession) -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == session.pid,
              let focused = session.services.control.focusedWindow(of: session.appElement) else {
            return false
        }
        return !session.sameWindow(as: focused)
    }

    func deferGeometry(for session: StashSession) {
        pendingGeometryDetach?.cancel()
        let lifecycle = session.lifecycleGeneration
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let self, let session, session.lifecycleGeneration == lifecycle else { return }
            self.pendingGeometryDetach = nil
            if (NSEvent.pressedMouseButtons & 1) != 0 {
                self.deferGeometry(for: session)
            } else {
                self.reconcileExternalGeometry(session)
            }
        }
        pendingGeometryDetach = work
        session.services.clock.scheduleMain(after: ScreenSetSettlePolicy.geometryDetachDeferral) { work.perform() }
    }

    private func reconcileExternalGeometry(_ session: StashSession) {
        guard !session.environmentGate.state.blocksUserGeometry, !session.awaitingWindowControl, !session.busy else { return }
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
    var lastSiblingInteractionAt: Date? {
        get { leaveWatcher.lastSiblingInteractionAt }
        set { leaveWatcher.lastSiblingInteractionAt = newValue }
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
        presentation = StashSessionPolicy.collapsePresentation(
            at: edge, of: display, windowFrame: frame, in: DisplayCatalog.adjacencyGeometries()
        )
        if presentation == .systemMinimize { refreshSeamSpaceAvailability() }
        rescue.persist(session: self)
        showMarker(windowQuartz: frame)
        refreshPinControl()
        notifyChanged()
    }
}
