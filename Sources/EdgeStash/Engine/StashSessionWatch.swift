import AppKit
import ApplicationServices
import EdgeStashLogic

/// Retained by the installed observer's session and by queued deliveries.
/// A replaced binding never inherits its predecessor's notifications.
final class StashWindowObserverContext {
    weak var session: StashSession?
    let generation: UInt
    init(session: StashSession, generation: UInt) {
        self.session = session
        self.generation = generation
    }
}

extension StashSession {
    func reconcileMinimized(
        now: Date? = nil,
        readAvailability: ((CGDirectDisplayID) -> SeamSpaceAvailability)? = nil
    ) {
        guard !environmentGate.state.blocksUserGeometry, !awaitingWindowControl else { return }
        if reconcilePendingWindowWrites() { return }
        guard !recoveryEpochActive else { return }
        guard usingSharedMinimize, phase == .collapsed, !restoringShared else { return }
        let now = now ?? services.clock.now
        guard now.timeIntervalSince(lastMinimizeCheck) >= 0.5 else { return }
        lastMinimizeCheck = now
        let previousAvailability = seamSpaceAvailability
        refreshSeamSpaceAvailability(read: readAvailability)
        if seamSpaceAvailability != previousAvailability {
            if let restoreFrame { showMarker(windowQuartz: restoreFrame) }
            onChanged?(self)
        }
        // The poll and the AX notification must agree. Adopting "not
        // minimized" during settle is what turned an owned collapse into a
        // false expand and then a session-killing miniaturized event.
        guard SeamSessionDurabilityPolicy.shouldAdoptUnminimizedPoll(
            ownsCollapsedMinimize: usingSharedMinimize,
            elapsedSinceOwnedMinimize: now.timeIntervalSince(lastOwnedMinimizeAt),
            observedMinimized: self.services.control.isMinimized(windowElement)
        ) else { return }
        _ = expand(fromDock: false, source: .system)
    }

    func beginHoverReveal() {
        guard canBeginHoverReveal() else { return }
        // The marker panel and the seam approach band can both see the same
        // arrival; a pending dwell must not restart or the reveal would lag
        // one extra delay behind every entry.
        if let timer = hoverDelayTimer, timer.isValid { return }
        let delay = TimeInterval(Preferences.shared.revealDelayMS) / 1000
        let revision = presentationRequests.revision
        if delay <= 0 {
            _ = expand(fromDock: false, source: .hover, expectedRevision: revision)
            return
        }
        let lifecycle = lifecycleGeneration
        hoverDelayTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.lifecycleGeneration == lifecycle, self.canBeginHoverReveal() else { return }
            _ = self.expand(fromDock: false, source: .hover, expectedRevision: revision)
        }
    }

    func rearmMarkerHoverAfterMouseUp() {
        if marker.hasPointerInside { beginHoverReveal() }
    }

    func cancelHoverReveal() {
        hoverDelayTimer?.invalidate()
        hoverDelayTimer = nil
    }

    func handleMarkerClick() {
        cancelHoverReveal()
        guard isManaged else { return }
        if !desiredPresentationIsExpanded {
            // A click while the lock is held expands immediately; the lock
            // stays on so the next click collapses again (click toggle).
            _ = expand(fromDock: false, source: .marker)
        } else {
            if collapse(source: .marker) {
                clickCollapseLockActive = true
            }
        }
    }

    func startLeaveWatch() {
        leaveTimer?.invalidate()
        outsideSince = nil
        leaveFrameSample = nil
        lastLeaveMouseLocation = nil
        lastLeaveSiblingCheckResult = false
        leaveTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.checkLeaveToCollapse()
        }
        diagnoseLeaveGate("watch-started")
    }

    func showMarker(windowQuartz: CGRect) {
        guard let edge, !awaitingWindowControl, !markerSuppressed, !markerHiddenForSpace else {
            hideMarker()
            return
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let screen = displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) }
            ?? owningDisplay(for: windowQuartz, screens: screens, primaryHeight: primaryHeight)?.1
            ?? NSScreen.main
        guard let screen else { return }
        let kind: StashOverlayKind
        switch presentation {
        case .systemMinimize:
            // A shared seam must keep EdgeStash's own panel wholly inside the
            // owning display; the stashed window itself is minimized.
            kind = .seamBeacon
        case .slideOffscreen, nil:
            kind = .outerStrip
        }
        let frame = StashGeometryPolicy.markerPanelFrame(
            kind: kind,
            edge: edge,
            windowQuartz: windowQuartz,
            displayAppKit: screen.frame,
            primaryHeight: primaryHeight
        )
        // Glass owns translucency. The stored per-app alpha is unused: the
        // rail is a tinted plate, not a percentage-opacity slab.
        let color = Preferences.shared.stripColor(for: bundleID)
        let name = application.localizedName ?? bundleID
        let markerEnabled = kind != .seamBeacon || canBeginSeamReveal
        let explanation = seamSpaceAvailability == .disabledFullScreen
            ? L10n.seamFullscreenDisabled
            : L10n.seamRevealFailed
        marker.present(
            kind: kind,
            edge: edge,
            color: color,
            material: Preferences.shared.appearance(for: bundleID).resolvedMaterial,
            frame: frame,
            title: name,
            enabled: markerEnabled,
            disabledExplanation: explanation,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    func hideMarker() {
        // The click-collapse lock only makes sense while the marker is visible
        // under a parked pointer; a programmatic hide (Space change, merge
        // suppression) must not strand it.
        clickCollapseLockActive = false
        marker.dismiss(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func owningDisplay(
        for frame: CGRect,
        screens: [NSScreen],
        primaryHeight: CGFloat
    ) -> (DisplayGeometry, NSScreen)? {
        let geometries = DisplayCatalog.adjacencyGeometries(screens: screens)
        guard let display = StashGeometryPolicy.owningDisplay(
            for: frame,
            in: geometries,
            preferredID: displayID
        ) else { return nil }
        guard let screen = DisplayCatalog.screen(withID: display.id, screens: screens) else { return nil }
        return (display, screen)
    }

    func scheduleFocusRelease() {
        guard let ticket = focusReturn.schedule(phase: phase) else { return }
        // Let the reveal animation land and the click interaction settle before
        // handing focus back to the previous app.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.focusReturn.consume(ticket, phase: self.phase, busy: self.busy) else { return }
            let context = self.focusContext?()
            self.focusReturn.release(
                settingsIsKey: context?.settingsIsKey ?? (NSApp.keyWindow != nil),
                collapsedManagedPIDs: context?.collapsedPIDs ?? []
            )
        }
    }

    func noteDirectInteraction() {
        focusReturn.cancel()
    }

    func refreshPinControl() {
        guard !awaitingWindowControl, !markerHiddenForSpace,
              PinControlPolicy.shouldShowControl(isExpanded: isExpanded, isPinned: isPinned, isBusy: busy),
              let restoreFrame,
              let edge else {
            pinWindow.conceal()
            return
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let screen = displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) }
            ?? owningDisplay(for: restoreFrame, screens: screens, primaryHeight: primaryHeight)?.1
        guard let screen else {
            pinWindow.conceal()
            return
        }
        let windowAppKit = StashGeometryPolicy.appKitRect(fromQuartz: restoreFrame, primaryHeight: primaryHeight)
        let frames = PinControlPolicy.frames(
            edge: edge,
            windowAppKit: windowAppKit,
            screenAppKit: screen.frame
        )
        let mouse = NSEvent.mouseLocation
        let visible = PinControlPolicy.shouldReveal(
            isPinned: isPinned,
            mouseInTrigger: frames.triggerRect.contains(mouse),
            mouseInSafe: frames.safeRect.contains(mouse)
        )
        pinWindow.update(
            frames: frames,
            visible: visible,
            pinned: isPinned,
            accent: Preferences.shared.stripColor(for: bundleID),
            material: Preferences.shared.appearance(for: bundleID).resolvedMaterial,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    func installObserver() {
        var observer: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let binding = Unmanaged<StashWindowObserverContext>.fromOpaque(context).takeUnretainedValue()
            guard let session = binding.session else { return }
            let lifecycle = session.lifecycleGeneration
            let name = notification as String
            DispatchQueue.main.async {
                guard WindowRecoveryPolicy.acceptsCallback(
                    binding: binding.generation, currentBinding: session.windowBindingGeneration,
                    lifecycle: lifecycle, currentLifecycle: session.lifecycleGeneration
                ) else {
                    session.diagnose("session.stale-ax-callback", ["notification": name])
                    return
                }
                session.handleNotification(name, element: element)
            }
        }
        let status = AXObserverCreate(pid, callback, &observer)
        guard status == .success, let observer else {
            diagnose("session.observer-create-failed", ["error": status.rawValue])
            return
        }
        let context = StashWindowObserverContext(session: self, generation: windowBindingGeneration)
        observerContext = context
        let refcon = Unmanaged.passUnretained(context).toOpaque()
        for note in [
            kAXUIElementDestroyedNotification as String,
            kAXWindowMiniaturizedNotification as String,
            kAXWindowDeminiaturizedNotification as String,
            kAXMovedNotification as String,
            kAXResizedNotification as String
        ] {
            let result = AXObserverAddNotification(observer, windowElement, note as CFString, refcon)
            if result != .success {
                diagnose("session.observer-notification-failed", ["notification": note, "error": result.rawValue])
            }
        }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .defaultMode)
        self.observer = observer
        self.observerSource = source
    }

    func uninstallObserver() {
        if let observerSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), observerSource, .defaultMode)
        }
        observerSource = nil
        observer = nil
        observerContext = nil
        windowBindingGeneration &+= 1
    }

    private func checkLeaveToCollapse() {
        guard !environmentGate.state.blocksUserGeometry else { diagnoseLeaveGate("environment-quiet"); return }
        guard !awaitingWindowControl, !recoveryEpochActive else { diagnoseLeaveGate("window-control-wait"); return }
        let mouse = NSEvent.mouseLocation
        let mouseMoved = lastLeaveMouseLocation != mouse
        if mouseMoved || isPinned || pinWindow.isVisible {
            refreshPinControl()
        }
        guard phase == .expanded, !busy else { diagnoseLeaveGate("phase-or-busy"); return }
        guard PinControlPolicy.shouldAutoCollapse(isPinned: isPinned) else { diagnoseLeaveGate("pinned"); return }
        if usingSharedMinimize { diagnoseLeaveGate("owned-minimize"); return }
        let now = services.clock.now
        if NSEvent.pressedMouseButtons != 0 {
            diagnoseLeaveGate("mouse-button")
            outsideSince = nil
            lastLeaveMouseLocation = mouse
            return
        }
        let frame: CGRect
        if let sample = leaveFrameSample, sample.placement == restoreFrame,
           now.timeIntervalSince(sample.readAt) < 1.0 {
            frame = sample.observed
        } else {
            guard let live = self.services.control.frame(of: windowElement) ?? restoreFrame else {
                diagnoseLeaveGate("no-frame")
                return
            }
            // A live resize can precede the saved placement update. Hit-test
            // the observed frame on every tick without changing that placement.
            leaveFrameSample = restoreFrame.map { (live, $0, now) }
            frame = live
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let windowAppKit = StashGeometryPolicy.appKitRect(fromQuartz: frame, primaryHeight: primaryHeight)
        let screen = displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) }
            ?? owningDisplay(for: frame, screens: screens, primaryHeight: primaryHeight)?.1
            ?? NSScreen.main
        let pinFrames = PinControlPolicy.frames(
            edge: edge ?? .left,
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
                    pid: pid,
                    excluding: windowID,
                    at: mouseQuartz, in: services.surface.onScreenWindows() ?? []
                )
            }
            pointerInSibling = lastLeaveSiblingCheckResult
            if pointerInSibling {
                lastSiblingInteractionAt = now
            } else {
                siblingFocused = isSiblingWindowFocused()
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
            diagnoseLeaveGate("outside-dwell")
            if outsideSince == nil { outsideSince = now }
            if LeaveCollapsePolicy.shouldCollapse(outsideSince: outsideSince, now: now) {
                outsideSince = nil
                let accepted = collapse(source: .automatic)
                diagnose("session.auto-collapse", ["accepted": accepted])
            }
            return
        }
        diagnoseLeaveGate(!geometricallyOutside ? "inside-window-or-pin"
            : pointerInSibling ? "sibling-pointer" : siblingFocused ? "sibling-focused" : "sibling-grace")
        outsideSince = nil
    }

    /// The app is frontmost and its focused window is a sibling of the stashed
    /// one: the user is working with the app, so the expanded stash stays out.
    private func isSiblingWindowFocused() -> Bool {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let focused = self.services.control.focusedWindow(of: appElement) else {
            return false
        }
        return !sameWindow(as: focused)
    }

    private func handleNotification(_ name: String, element: AXUIElement) {
        if name == kAXUIElementDestroyedNotification as String {
            diagnose("session.ax-destroyed")
            markWindowControlUnavailable(destruction: true)
            return
        }
        if ignoringGeometryNotifications || environmentGate.state.blocksUserGeometry || awaitingWindowControl { return }
        let minimizeNotification: ManagedMinimizeNotification?
        if name == kAXWindowMiniaturizedNotification as String {
            minimizeNotification = .miniaturized
        } else if name == kAXWindowDeminiaturizedNotification as String {
            minimizeNotification = .deminiaturized
        } else {
            minimizeNotification = nil
        }
        if let minimizeNotification {
            // An owned capture may still be waiting for this notification's
            // actual AX state. It must commit before normal lifecycle handling.
            if reconcilePendingWindowWrites() { return }
            // Native minimize on a window we only observe is not a stash event.
            guard ownsWindowPresentation || isTemporary || recoveryEpochActive
                    || pendingScreenSetRecovery != nil else { return }
            let observedMinimized = self.services.control.isMinimized(element)
            guard observedMinimized != nil else { markWindowControlUnavailable(); return }
            // Environment recovery owns presentation until it has verified
            // the saved appearance. A delayed miniaturize cannot release it.
            guard !recoveryEpochActive else { return }
            let action = ManagedMinimizeNotificationPolicy.action(
                for: minimizeNotification,
                phase: phase,
                ownsCollapsedMinimize: usingSharedMinimize,
                revealInFlight: restoringShared,
                observedMinimized: observedMinimized,
                presentation: presentation
            )
            diagnose("session.ax-minimize", ["notification": name, "action": String(describing: action),
                                               "observedMinimized": observedMinimized.map { $0 as Any } ?? "unknown"])
            switch action {
            case .ignore:
                break
            case .releaseSession:
                shutdown(event: .miniaturized)
            case .adoptSystemReveal:
                _ = expand(fromDock: false, source: .system)
            case .recollapse:
                adoptSeamRecollapse()
            }
            return
        }
        if (name == kAXMovedNotification as String || name == kAXResizedNotification as String), !busy, isManaged {
            leaveFrameSample = nil
            if environmentGate.onReconcileUnannouncedTopology?() == true { return }
            externalGeometryWasDragged = externalGeometryWasDragged || (NSEvent.pressedMouseButtons & 1) != 0
            scheduleDeferredGeometryReconciliation()
        }
    }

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

    /// Wait until both the gesture and display enumeration have settled. An
    /// intermediate frame while crossing the desktop is not a detach decision.
    private func scheduleDeferredGeometryReconciliation() {
        pendingGeometryDetach?.cancel()
        let generation = lifecycleGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.lifecycleGeneration == generation else { return }
            self.pendingGeometryDetach = nil
            if (NSEvent.pressedMouseButtons & 1) != 0 {
                self.scheduleDeferredGeometryReconciliation()
                return
            }
            self.reconcileExternalGeometry()
        }
        pendingGeometryDetach = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + ScreenSetSettlePolicy.geometryDetachDeferral,
            execute: work
        )
    }

    private func reconcileExternalGeometry() {
        guard !environmentGate.state.blocksUserGeometry, !awaitingWindowControl, !busy else { return }
        if environmentGate.onReconcileUnannouncedTopology?() == true { return }
        guard let edge, let displayID else { return }
        guard let minimized = self.services.control.isMinimized(windowElement) else {
            markWindowControlUnavailable()
            return
        }
        let wasDragged = externalGeometryWasDragged && !minimized
        externalGeometryWasDragged = false
        if wasDragged { cancelPendingRecovery() }
        if pendingScreenSetRecovery != nil {
            // A late system move must not refresh a blocked seam independently
            // and clear its original expanded/pinned target or retry budget.
            onControlReady?(self)
            return
        }
        // A minimized window need not expose bounds at all. Its saved frame
        // is only an input to the ignore decision, never new desktop geometry.
        let observedFrame = self.services.control.frame(of: windowElement)
        guard let frame = observedFrame ?? (minimized ? restoreFrame : nil) else { return }
        let displays = DisplayCatalog.adjacencyGeometries()
        let action = StashSessionPolicy.externalGeometryAction(
            phase: phase, presentation: presentation, frame: frame,
            displayID: displayID, edge: edge, displays: displays,
            wasDragged: wasDragged, minimized: minimized, isBusy: busy,
            screenSetQuiet: environmentGate.state.blocksUserGeometry,
            recovering: recoveryEpochActive
        )
        diagnose("session.external-geometry", ["action": String(describing: action), "dragged": wasDragged,
                                               "minimized": minimized,
                                               "observedFrame": observedFrame.map {
                                                   [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)]
                                               } ?? []])
        switch action {
        case .ignore:
            break
        case .none:
            if phase == .expanded, frame != restoreFrame,
               let display = displays.first(where: { $0.id == displayID }) {
                adoptExpandedGeometry(frame: frame, display: display)
            }
        case .detach:
            shutdown(event: .detachedFromEdge)
        case .repairHidden:
            if recoveryEpochActive {
                // The existing coordinator owns this target and its budget.
                // A late AXMoved must not bypass it with another write.
                onControlReady?(self)
                return
            }
            if !refreshCollapsePresentation(), !awaitingWindowControl { shutdown(event: .visibleFallback) }
        case let .rebind(destinationID, side):
            guard let display = displays.first(where: { $0.id == destinationID }) else { return }
            adoptExternalPlacement(frame: frame, display: display, edge: side)
        }
    }

}
