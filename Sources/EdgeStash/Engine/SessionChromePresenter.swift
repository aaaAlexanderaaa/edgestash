import AppKit
import ApplicationServices
import EdgeStashLogic

/// A point-in-time input to the marker, pin and slide sheen.
struct SessionChromeState {
    let edge: DisplayEdge?
    let displayID: String?
    let restoreFrame: CGRect?
    let presentation: StashCollapsePresentation?
    let railKind: StashOverlayKind
    let bundleID: String
    let appName: String
    let isExpanded: Bool
    let isPinned: Bool
    let isBusy: Bool
    let awaitingWindowControl: Bool
    let markerHiddenForSpace: Bool
    let canBeginSeamReveal: Bool
    let seamSpaceAvailability: SeamSpaceAvailability
}

final class SessionChromePresenter {
    let marker = StashMarkerWindow()
    let pinWindow = StashPinWindow()
    let effects = StashEffectOverlay()
    var prefersRosterHover = false {
        didSet { if prefersRosterHover && !oldValue { cancelHover() } }
    }
    var markerSuppressed = false
    var windowHiddenForSpace = false
    var clickCollapseLockActive = false
    var hoverDelayTimer: Timer?
    private(set) var markerFrame: CGRect?
    private var seamMarker = false

    var onHoverReveal: (() -> Void)?
    var onMarkerClick: (() -> Void)?
    var onPinToggle: (() -> Void)?
    var onSeamMarkerActivity: (() -> Void)?

    init() {
        marker.onHoverEntered = { [weak self] in
            guard let self else { return }
            if self.seamMarker { self.onSeamMarkerActivity?() }
            else if !self.clickCollapseLockActive { self.onHoverReveal?() }
        }
        marker.onHoverExited = { [weak self] in
            guard let self else { return }
            self.clickCollapseLockActive = false
            if self.seamMarker { self.onSeamMarkerActivity?() }
            else { self.cancelHover() }
        }
        marker.onClicked = { [weak self] in self?.onMarkerClick?() }
        pinWindow.onToggle = { [weak self] in self?.onPinToggle?() }
    }

    func beginHover(after delay: TimeInterval, reveal: @escaping () -> Void) {
        guard hoverDelayTimer?.isValid != true else { return }
        guard delay > 0 else { reveal(); return }
        hoverDelayTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] timer in
            guard let self, self.hoverDelayTimer === timer else { return }
            self.hoverDelayTimer = nil
            reveal()
        }
    }

    func cancelHover() {
        hoverDelayTimer?.invalidate()
        hoverDelayTimer = nil
    }

    func tearDown() {
        cancelHover()
        hideMarker()
        marker.orderOut(nil)
        pinWindow.conceal()
        effects.stop()
    }

    private func screen(for frame: CGRect, preferredID: String?, screens: [NSScreen]) -> NSScreen? {
        if let id = preferredID, let screen = DisplayCatalog.screen(withID: id, screens: screens) { return screen }
        let displays = DisplayCatalog.adjacencyGeometries(screens: screens)
        guard let display = StashGeometryPolicy.owningDisplay(for: frame, in: displays, preferredID: preferredID) else {
            return nil
        }
        return DisplayCatalog.screen(withID: display.id, screens: screens)
    }

    func showMarker(_ state: SessionChromeState, windowQuartz: CGRect) {
        guard let edge = state.edge, !state.awaitingWindowControl, !markerSuppressed, !state.markerHiddenForSpace else {
            hideMarker()
            return
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        guard let screen = screen(for: windowQuartz, preferredID: state.displayID, screens: screens) ?? NSScreen.main else { return }
        let kind = state.railKind
        seamMarker = kind == .seamBeacon
        let frame = StashGeometryPolicy.markerPanelFrame(
            kind: kind, edge: edge, windowQuartz: windowQuartz, displayAppKit: screen.frame, primaryHeight: primaryHeight
        )
        markerFrame = frame
        marker.present(
            kind: kind, edge: edge, color: Preferences.shared.stripColor(for: state.bundleID),
            material: Preferences.shared.appearance(for: state.bundleID).resolvedMaterial, frame: frame,
            title: state.appName, enabled: state.isExpanded || state.presentation != .systemMinimize || state.canBeginSeamReveal,
            disabledExplanation: state.seamSpaceAvailability == .disabledFullScreen
                ? L10n.seamFullscreenDisabled : L10n.seamRevealFailed,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
    }

    func hideMarker() {
        markerFrame = nil
        clickCollapseLockActive = false
        cancelHover()
        marker.dismiss(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func refreshPin(_ state: SessionChromeState) {
        guard !state.awaitingWindowControl, !state.markerHiddenForSpace,
              PinControlPolicy.shouldShowControl(isExpanded: state.isExpanded, isPinned: state.isPinned, isBusy: state.isBusy),
              let restoreFrame = state.restoreFrame, let edge = state.edge else {
            pinWindow.conceal()
            return
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        guard let screen = screen(for: restoreFrame, preferredID: state.displayID, screens: screens) else {
            pinWindow.conceal()
            return
        }
        let appKit = StashGeometryPolicy.appKitRect(fromQuartz: restoreFrame, primaryHeight: primaryHeight)
        let frames = PinControlPolicy.frames(edge: edge, windowAppKit: appKit, screenAppKit: screen.frame)
        let mouse = NSEvent.mouseLocation
        let visible = PinControlPolicy.shouldReveal(isPinned: state.isPinned, mouseInTrigger: frames.triggerRect.contains(mouse),
                                                   mouseInSafe: frames.safeRect.contains(mouse))
        pinWindow.update(frames: frames, visible: visible, pinned: state.isPinned,
                         accent: Preferences.shared.stripColor(for: state.bundleID),
                         material: Preferences.shared.appearance(for: state.bundleID).resolvedMaterial,
                         reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    func playEffects(_ state: SessionChromeState, collapsing: Bool, merged: Bool, frame: CGRect, primaryHeight: CGFloat) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard StashMotionPolicy.shouldEmitVisualEffects(
            enabled: Preferences.shared.decoratesSlides,
            reduceMotion: reduceMotion,
            mergedLocked: merged || markerSuppressed
        ), let edge = state.edge else {
            return
        }
        let screens = NSScreen.screens
        let screen = state.displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) } ?? NSScreen.main
        guard let screen else { return }
        let appKit = StashGeometryPolicy.appKitRect(fromQuartz: frame, primaryHeight: primaryHeight)
        let point = CGPoint(
            x: edge == .left ? screen.frame.minX : screen.frame.maxX,
            y: appKit.midY
        )
        let color = Preferences.shared.stripColor(for: state.bundleID)
        let material = Preferences.shared.appearance(for: state.bundleID).resolvedMaterial
        if collapsing {
            effects.playCollapse(edge: edge, point: point, color: color, material: material, screen: screen)
        } else {
            effects.playExpand(edge: edge, point: point, color: color, material: material, screen: screen)
        }
    }
}

extension StashSession {
    func makeSnapshot() -> SessionSnapshot { makeSnapshot(includeMetadata: false) }

    func makeSnapshot(includeMetadata: Bool) -> SessionSnapshot {
        let metadata = includeMetadata ? snapshotMetadata() : nil
        return SessionSnapshot(id: mergeID, pid: pid, bundleID: bundleID, appName: application.localizedName ?? bundleID,
                               windowID: windowID, windowTitle: metadata?.title,
                               documentName: metadata?.document,
                               sessionAlias: sessionAlias, visualState: visualState, displayID: displayID, edge: edge,
                               presentation: presentation, railKind: railKind, restoreFrame: restoreFrame, markerFrame: chrome.markerFrame,
                               isTemporaryOneOff: isTemporary, isControllable: !awaitingWindowControl,
                               tint: Preferences.shared.stripColor(for: bundleID),
                               material: Preferences.shared.appearance(for: bundleID).resolvedMaterial)
    }

    private var chromeState: SessionChromeState {
        SessionChromeState(edge: edge, displayID: displayID, restoreFrame: restoreFrame, presentation: presentation,
                           railKind: railKind, bundleID: bundleID, appName: application.localizedName ?? bundleID,
                           isExpanded: isExpanded, isPinned: isPinned, isBusy: busy,
                           awaitingWindowControl: awaitingWindowControl, markerHiddenForSpace: markerHiddenForSpace,
                           canBeginSeamReveal: canBeginSeamReveal, seamSpaceAvailability: seamSpaceAvailability)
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

    func connectChrome() {
        chrome.onHoverReveal = { [weak self] in self?.beginHoverReveal() }
        chrome.onMarkerClick = { [weak self] in self?.handleMarkerClick() }
        chrome.onPinToggle = { [weak self] in self?.togglePin() }
        chrome.onSeamMarkerActivity = { [weak self] in
            guard let self else { return }
            self.onSeamMarkerActivity?(self)
        }
    }

    func showMarker(windowQuartz: CGRect) { chrome.showMarker(chromeState, windowQuartz: windowQuartz) }
    func refreshPinControl() { chrome.refreshPin(chromeState) }
    func hideMarker() { chrome.hideMarker() }
    func cancelHoverReveal() { chrome.cancelHover() }
    private func playEffects(collapsing: Bool, merged: Bool, frame: CGRect, primaryHeight: CGFloat) {
        chrome.playEffects(chromeState, collapsing: collapsing, merged: merged, frame: frame, primaryHeight: primaryHeight)
    }

    func beginHoverReveal() {
        guard canBeginHoverReveal() else { return }
        let revision = presentationRequests.revision
        let lifecycle = lifecycleGeneration
        chrome.beginHover(after: TimeInterval(Preferences.shared.revealDelayMS) / 1000) { [weak self] in
            guard let self, self.lifecycleGeneration == lifecycle, self.canBeginHoverReveal() else { return }
            _ = self.expand(fromDock: false, source: .hover, expectedRevision: revision)
        }
    }

    var marker: StashMarkerWindow { chrome.marker }
    var pinWindow: StashPinWindow { chrome.pinWindow }
    var effects: StashEffectOverlay { chrome.effects }
    var markerSuppressed: Bool {
        get { chrome.markerSuppressed }
        set { chrome.markerSuppressed = newValue }
    }
    var clickCollapseLockActive: Bool {
        get { chrome.clickCollapseLockActive }
        set { chrome.clickCollapseLockActive = newValue }
    }
    var windowHiddenForSpace: Bool {
        get { chrome.windowHiddenForSpace }
        set { chrome.windowHiddenForSpace = newValue }
    }
    var hoverDelayTimer: Timer? {
        get { chrome.hoverDelayTimer }
        set { chrome.hoverDelayTimer = newValue }
    }
    var markerHiddenForSpace: Bool {
        windowHiddenForSpace && SpaceChangePolicy.shouldHideMarkerDuringSpaceTransition(
            presentation: presentation, isCollapsed: isCollapsed
        )
    }

    func rearmMarkerHoverAfterMouseUp() {
        // Shared beacons have already entered the single seam arbitration
        // pass. A panel hit must not bypass its cancellation or suppression.
        if railKind == .outerStrip && marker.hasPointerInside { beginHoverReveal() }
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

    func setMarkerSuppressed(_ suppressed: Bool) {
        guard markerSuppressed != suppressed else { return }
        markerSuppressed = suppressed
        if suppressed {
            hideMarker()
        } else if isManaged, let restoreFrame {
            showMarker(windowQuartz: restoreFrame)
        }
    }

    var mergeMember: MergeMember? {
        guard isManaged, !awaitingWindowControl, !markerHiddenForSpace,
              let edge, let restoreFrame else { return nil }
        // A disabled seam beacon must remain independently visible and
        // clickable for its explanation; it cannot disappear into an enabled
        // merged strip.
        if presentation == .systemMinimize, isCollapsed, !canBeginSeamReveal {
            return nil
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let screen = displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: screens) }
            ?? owningDisplay(for: restoreFrame, screens: screens, primaryHeight: primaryHeight)?.1
        guard let screen else { return nil }
        let appKit = StashGeometryPolicy.appKitRect(fromQuartz: restoreFrame, primaryHeight: primaryHeight)
        return MergeMember(
            id: mergeID,
            edge: edge,
            screenFrame: screen.frame,
            visibleMinY: appKit.minY,
            visibleMaxY: appKit.maxY,
            windowHeight: appKit.height,
            title: application.localizedName ?? bundleID,
            railKind: railKind
        )
    }

    /// Marker and merged hover share admission and revision ownership. The
    /// merged rail owns its own suppression and per-visit click lock.
    func canBeginHoverReveal(merged: Bool = false) -> Bool {
        !chrome.prefersRosterHover && acceptsPresentationRequests && !recoveryEpochActive && !presentationRequests.hasOutstandingRequest
            && HoverRevealPolicy.shouldBegin(phase: phase, isBusy: busy,
                markerSuppressed: !merged && markerSuppressed, clickLocked: !merged && clickCollapseLockActive,
                buttonPressed: NSEvent.pressedMouseButtons != 0)
            && (presentation != .systemMinimize || canBeginSeamReveal)
    }

    func hideMarkerForSpaceChange() {
        windowHiddenForSpace = true
        hideMarker()
        pinWindow.conceal()
    }

    /// Rebuild after a Space switch has settled. A collapsed seam beacon is
    /// display-anchored and remains visible, enabled only when that display's
    /// current Space is an ordinary user Space. Expanded and slide-stashed
    /// windows show a marker only on the Space that contains the real window.
    func refreshMarkerAfterSpaceChange(
        isOnScreen: (UInt32, pid_t) -> Bool
    ) {
        guard isManaged, !awaitingWindowControl, let restoreFrame else {
            hideMarker()
            return
        }
        let onActiveSpace: Bool
        if presentation == .systemMinimize, isCollapsed {
            // A collapsed seam's beacon is display-anchored, independent of
            // its minimized window's presence in the on-screen window list.
            onActiveSpace = true
        } else if let windowID {
            onActiveSpace = isOnScreen(windowID, pid)
        } else {
            // The window number was never resolved; keep the marker reachable
            // rather than hiding a stash the user cannot verify.
            onActiveSpace = true
        }
        windowHiddenForSpace = !SpaceChangePolicy.shouldShowMarker(
            presentation: presentation,
            windowOnActiveSpace: onActiveSpace,
            isCollapsed: isCollapsed
        )
        if presentation == .systemMinimize, isCollapsed {
            refreshSeamSpaceAvailability()
        }
        if markerHiddenForSpace {
            hideMarker()
        } else {
            showMarker(windowQuartz: restoreFrame)
        }
        refreshPinControl()
    }

    func beginOuterCollapse(next: StashSessionPhase, frame: CGRect, expanded: CGRect, display: DisplayGeometry,
                            edge: DisplayEdge, merged: Bool, primaryHeight: CGFloat, operation: UInt) {
        usingSharedMinimize = false
        guard let windowID else { markWindowControlUnavailable(); return }
        let hidden = StashGeometryPolicy.visualHiddenOrigin(
            edge: edge, frame: expanded, display: display.frame, lockedWidth: expanded.width)
        let start = frame.size == expanded.size && frame.minY == expanded.minY
            && display.frame.intersects(frame) ? frame.origin : expanded.origin
        playEffects(collapsing: true, merged: merged, frame: expanded, primaryHeight: primaryHeight)
        slide(from: start, to: hidden, size: expanded.size, collapsing: true, merged: merged) { [weak self] placed in
            guard let self, self.presentationRequests.owns(operation: operation) else { return }
            guard self.windowID == windowID, self.services.surface.belongsToProcess(windowID: windowID, pid: self.pid) else {
                self.markWindowControlUnavailable()
                return
            }
            let written = self.services.surface.setAlpha(windowID: windowID, alpha: StashGeometryPolicy.hiddenWindowAlpha)
            self.confirmations.outerPark = .init(
                confirmation: WindowWriteConfirmation(now: self.services.clock.uptime),
                operation: operation, windowID: windowID, display: display, edge: edge, expanded: expanded,
                expected: CGRect(origin: hidden, size: expanded.size), next: next, merged: merged,
                placed: placed, alphaSet: written)
            self.confirmOuterPark()
        }
    }

    /// No repeated animation, frame or alpha writes while AX and WindowServer settle.
    func confirmOuterPark() {
        guard let pending = confirmations.outerPark else { return }
        guard presentationRequests.owns(operation: pending.operation) else {
            confirmations.outerPark = nil
            return
        }
        let displays = DisplayCatalog.adjacencyGeometries()
        guard windowID == pending.windowID, displayID == pending.display.id, edge == pending.edge,
              displays.first(where: { $0.id == displayID })?.frame == pending.display.frame else {
            markWindowControlUnavailable()
            return
        }
        let ticket = confirmations.generation
        let frame = services.control.frame(of: windowElement)
        let minimized = services.control.isMinimized(windowElement)
        let surface = services.surface.recoverySurface(windowID: pending.windowID, pid: pid)
        guard ticket == confirmations.generation, presentationRequests.owns(operation: pending.operation) else { return }
        let observation = OuterParkPolicy.observe(
            axFrame: frame, surfaceFrame: surface?.frame, minimized: minimized,
            expected: pending.expected, display: pending.display.frame,
            others: displays.filter { $0.id != pending.display.id }.map(\.frame), edge: pending.edge,
            frameWritten: pending.placed, alphaSet: pending.alphaSet, observedAlpha: surface?.alpha,
            settled: pending.confirmation.hasSettled(now: services.clock.uptime))
        let overlap = (surface?.frame ?? frame).map {
            WindowRecoveryPolicy.visibleOverlapWidth(of: $0, on: pending.display.frame)
        }
        diagnose("session.outer-park-observed", [
            "placed": pending.placed, "confirmed": observation == .parked, "alphaSet": pending.alphaSet,
            "observedAlpha": surface?.alpha.map { Double($0) } ?? -1,
            "visibleOverlap": overlap.map { Double($0) } ?? -1, "observation": String(describing: observation)
        ])
        guard observation != .waiting else { return }
        confirmations.outerPark = nil
        switch observation {
        case .waiting: return
        case .parked:
            finishCollapse(next: pending.next, frame: pending.expanded, merged: pending.merged)
        case let .failed(reason):
            let details = [
                "edge": pending.edge == .left ? "left" : "right",
                "motion": Preferences.shared.appearance(for: bundleID).resolvedMotion.rawValue,
                "placed": String(pending.placed), "alphaSet": String(pending.alphaSet),
                "observedAlpha": surface?.alpha.map { String(format: "%.2f", Double($0)) } ?? "n/a",
                "visibleOverlap": overlap.map { String(format: "%.1f", Double($0)) } ?? "unreadable",
                "expected": NSStringFromRect(pending.expected), "observed": frame.map(NSStringFromRect) ?? "none",
                "surfaceFrame": surface?.frame.map(NSStringFromRect) ?? "none"
            ]
            if reason != .frameUnreadable,
               upgradeOuterPark(reason, on: pending.display, merged: pending.merged, details: details) { return }
            StashDiagnostics.recordFailure(category: .outerParkRejected, event: "session.outer-park-rejected",
                reason: reason.rawValue, appBundleID: bundleID, details: details)
            if reason == .frameUnreadable { markWindowControlUnavailable() }
            else if !awaitingWindowControl { shutdown(event: .visibleFallback) }
        }
    }

    /// An outer rail keeps its geometry and hover semantics. Only its
    /// transport changes, subject to all the normal display-Space checks.
    func outerMinimizeAvailability(on display: DisplayGeometry,
                                   reason: OuterParkFailureReason) -> SeamSpaceAvailability? {
        guard Preferences.shared.fallbackToMinimizeWhenClamped,
              let screen = DisplayCatalog.screen(withID: display.id),
              let id = DisplayCatalog.displayID(for: screen) else { return nil }
        let availability = services.spaces.availability(for: id)
        guard OuterParkPolicy.shouldFallbackToMinimize(reason: reason, fallbackEnabled: true,
            canMinimize: services.control.canSetMinimized(windowElement), spaceAvailability: availability) else { return nil }
        return availability
    }

    func upgradeOuterPark(_ reason: OuterParkFailureReason, on display: DisplayGeometry, merged: Bool,
                          details: [String: String], late: Bool = false) -> Bool {
        guard let edge, let frame = restoreFrame, let windowID,
              let availability = outerMinimizeAvailability(on: display, reason: reason),
              services.surface.belongsToProcess(windowID: windowID, pid: pid) else { return false }
        if late {
            guard !presentationRequests.hasOutstandingRequest, rescue.persist(session: self) else { return false }
            presentationRequests.begin(StashPresentationRequest(expanded: false, source: .recovery))
        }
        guard services.surface.setAlpha(windowID: windowID, alpha: 1) else {
            if late { presentationRequests.cancel() }
            return false
        }
        seamSpaceAvailability = availability
        presentation = .systemMinimize
        outerMinimizeFallbackAnchor = (display.id, edge)
        StashDiagnostics.recordFailure(category: .outerParkFallbackMinimize, event: "session.outer-park-fallback",
            reason: reason.rawValue, appBundleID: bundleID, details: details)
        return beginOwnedMinimize(next: .collapsed, expanded: frame, merged: merged)
    }

    func beginOuterExpand(next: StashSessionPhase, frame restoreFrame: CGRect, fromDock: Bool, merged: Bool, operation: UInt) -> Bool {
        guard let windowID, services.surface.belongsToProcess(windowID: windowID, pid: pid) else {
            markWindowControlUnavailable()
            return false
        }
        if fromDock && ownsRevealFocus { focusReturn.rememberPreviousApp() }
        let current = self.services.control.frame(of: windowElement) ?? restoreFrame
        let motion = Preferences.shared.appearance(for: bundleID).resolvedMotion
        let usesOpacity = motion != .slide && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !usesOpacity {
            // Leave refusal cleanup (including focus) to performPresentation.
            guard self.services.surface.setAlpha(windowID: windowID, alpha: 1) else { return false }
        }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        playEffects(collapsing: false, merged: merged, frame: restoreFrame, primaryHeight: primaryHeight)
        slide(
            from: current.origin,
            to: restoreFrame.origin,
            size: restoreFrame.size,
            collapsing: false,
            merged: merged
        ) { [weak self] placed in
            guard let self, self.presentationRequests.owns(operation: operation) else { return }
            guard placed else {
                self.failOuterReveal()
                return
            }
            self.awaitRevealPlacement(.outer, next: next, frame: restoreFrame, fromDock: fromDock,
                                      operation: operation)
        }
        return true
    }

    func failOuterReveal() {
        relinquishRevealFocus()
        focusReturn.cancel()
        presentationRequests.cancel()
        busy = false
        if !refreshCollapsePresentation(), !awaitingWindowControl { shutdown(event: .visibleFallback) }
    }

    private func slide(
        from start: CGPoint,
        to end: CGPoint,
        size: CGSize,
        collapsing: Bool,
        merged: Bool,
        completion: @escaping (Bool) -> Void
    ) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let plan = StashPresentationPlan(
            motion: Preferences.shared.appearance(for: bundleID).resolvedMotion,
            origin: start, destination: end, size: size, collapsing: collapsing,
            edge: edge ?? .left, reduceMotion: reduceMotion, canSetOpacity: windowID != nil
        )
        busy = true
        animator.begin(
            StashAnimator.Slide(
                target: windowElement,
                span: StashMotionPolicy.span(reduceMotion: reduceMotion, collapsing: collapsing, merged: merged),
                refundsClock: !merged,
                plan: plan,
                windowID: windowID, services: services, pid: pid
            ),
            onSettled: completion
        )
    }
}
