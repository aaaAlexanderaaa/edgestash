import AppKit
import ApplicationServices
import EdgeStashLogic

enum ScreenSetApplicationResult: Equatable {
    case succeeded, waitingForControl, waitingForPersistence, blockedSpace, failed
}

final class StashSession {
    let services: PlatformServices
    let environmentGate: EnvironmentGate
    let rescue: StashRescue
    let interactsWithWorkspace: Bool

    let binding: WindowBinding
    let confirmations = ConfirmationDriver()
    let seamTransport: SeamTransportExecutor
    let chrome = SessionChromePresenter()
    let leaveWatcher = ExpandedLeaveWatcher()
    private(set) var sessionAlias: String?
    private var identity: (generation: UInt, title: String?, document: String?)?
    var visualState: WindowVisualState {
        switch phase {
        case .idle, .captured: return .idle
        case .collapsed: return .stashed
        case .expanded: return isPinned ? .pinned : .peeking
        }
    }
    func invalidateSnapshotMetadata() { identity = nil }
    func snapshotMetadata() -> (title: String?, document: String?)? {
        guard !awaitingWindowControl else { return nil }
        if identity?.generation != windowBindingGeneration {
            identity = (windowBindingGeneration, binding.readWindowTitle(), binding.readDocumentName())
        }
        return identity.map { ($0.title, $0.document) }
    }
    func setAlias(_ alias: String?) {
        let value = FourStateSessionPolicy.sessionAlias(alias, in: visualState)
        guard sessionAlias != value else { return }
        sessionAlias = value
        notifyChanged()
    }
    var preferredOrder: UInt64 = 0
    var recoveryEpochActive = false
    var pendingScreenSetRecovery: ScreenSetRecoveryIntent?
    var pendingVisibleFallbackOrigin: CGPoint?
    var onControlUnavailable: ((StashSession) -> Void)?
    var onControlReady: ((StashSession) -> Void)?
    lazy var applicationIcon = application.icon

    var phase: StashSessionPhase = .idle {
        willSet { dispatchPrecondition(condition: .onQueue(.main)) }
        didSet {
            if phase != oldValue { invalidateSnapshotMetadata() }
            if phase == .idle { sessionAlias = nil }
        }
    }
    var edge: DisplayEdge?
    var rescueVisibleFrame: CGRect?
    var rescueDisplayFrame: CGRect?
    var isPinned = false
    var isTemporary = false

    var isIdle: Bool { phase == .idle }
    var isCollapsed: Bool { phase == .collapsed }
    var isExpanded: Bool { phase == .expanded }
    var isManaged: Bool { phase != .idle }
    /// Watching an ordinary window does not own its opacity, position, or a
    /// dossier left by a previous process. A failed release can still own all
    /// three after its phase becomes idle.
    var ownsWindowPresentation: Bool {
        isManaged || restoreFrame != nil || rescueVisibleFrame != nil || usingSharedMinimize
            || unconfirmedOwnedMinimize || pendingMinimizeRelease != nil || pendingVisibleFallbackOrigin != nil
    }
    var screenSetSlot: StoredScreenSetSlot? {
        guard isManaged, let windowID, let displayID, let edge else { return nil }
        let size = preferredSize ?? restoreFrame?.size
        return StoredScreenSetSlot(windowNumber: windowID, bundleID: bundleID, displayID: displayID,
                                   edge: edge.rawValue, preferredWidth: size?.width,
                                   preferredHeight: size?.height, relativeY: preferredRelativeY)
    }
    let mergeID = UUID().uuidString
    var onEnded: ((StashSession, SessionLifecyclePolicy.Event) -> Void)?
    var onChanged: ((StashSession) -> Void)?
    var onCollapsed: ((StashSession) -> Void)?
    var onExpanded: ((StashSession) -> Void)?
    var onPresentationRequested: ((StashSession, StashPresentationRequest) -> Void)?
    var onSeamMarkerActivity: ((StashSession) -> Void)?
    var focusContext: (() -> (settingsIsKey: Bool, collapsedPIDs: Set<pid_t>))?

    var presentation: StashCollapsePresentation?
    var lockedWidth: CGFloat = 0
    var restoreFrame: CGRect?
    var preferredSize: CGSize?
    var preferredRelativeY: CGFloat?
    var displayID: String?
    var usingSharedMinimize = false
    static func withSharedRecoverySnapshot<T>(_ body: () -> T) -> T {
        StashSurface.withSharedRecoverySnapshot(body)
    }
    var busy = false
    let animator = StashAnimator()
    lazy var focusReturn = StashFocusReturn(source: application) { [weak self] window in
        self?.sameWindow(as: window) == true
    }
    var presentationRequests = StashPresentationCoordinator()
    var desiredPresentationIsExpanded: Bool { presentationRequests.desiredExpanded(phase: phase) }
    var acceptsPresentationRequests: Bool { isManaged && !awaitingWindowControl && !environmentGate.state.blocksUserGeometry }
    var lifecycleGeneration = 0
    var needsScreenSetRepair = false

    init(application: NSRunningApplication, appElement: AXUIElement, windowElement: AXUIElement, windowID: UInt32?, bundleID: String,
         initialWidth: CGFloat = 0, services: PlatformServices = .live, environmentGate: EnvironmentGate = EnvironmentGate(),
         rescue: StashRescue? = nil, interactsWithWorkspace: Bool = true) {
        self.services = services
        self.rescue = rescue ?? StashRescue(services: services)
        self.interactsWithWorkspace = interactsWithWorkspace
        self.environmentGate = environmentGate
        dispatchPrecondition(condition: .onQueue(.main))
        binding = WindowBinding(application: application, appElement: appElement, windowElement: windowElement,
                                windowID: windowID, bundleID: bundleID, services: services)
        seamTransport = SeamTransportExecutor(spaces: services.spaces)
        lockedWidth = initialWidth
        connectChrome()
        configureWindowBinding()
        diagnose("session.discovered")
    }

    deinit {
        animator.cancel()
        leaveWatcher.tearDown()
        chrome.tearDown()
    }

    func markTemporary() { isTemporary = true }

    func releaseToDesktop() {
        guard !awaitingWindowControl, !environmentGate.state.blocksUserGeometry, ownsWindowPresentation,
              !isIdle || !hasPendingWriteConfirmation else { return }
        if let windowID { environmentGate.onForgetPlacement?(windowID, bundleID, false) }
        shutdown(event: .visibleFallback)
    }

    func toggleFromShortcut() {
        guard isManaged else { return }
        setPresentation(expanded: !desiredPresentationIsExpanded, source: .shortcut)
    }

    func expandFromDock(source: StashRequestSource = .dock) {
        setPresentation(expanded: true, source: source)
    }

    func setPresentation(expanded: Bool, source: StashRequestSource, commandID: UInt? = nil) {
        guard acceptsPresentationRequests else {
            diagnose("session.presentation-rejected", ["source": source.rawValue, "targetExpanded": expanded,
                                                       "reason": "unavailable", "command": commandID ?? 0])
            return
        }
        if !expanded, source == .shortcut { isPinned = false }
        _ = requestPresentation(StashPresentationRequest(expanded: expanded, fromDock: expanded,
                                                        source: source, commandID: commandID))
    }
    @discardableResult
    private func requestPresentation(_ request: StashPresentationRequest, expectedRevision: UInt? = nil) -> Bool {
        let before = presentationRequests.revision
        let decision = presentationRequests.submit(request, phase: phase, busy: busy,
            available: acceptsPresentationRequests, pinned: isPinned, expectedRevision: expectedRevision)
        diagnose("session.presentation-request", ["source": request.source.rawValue, "targetExpanded": request.expanded,
            "decision": decision.rawValue, "revisionBefore": before, "command": request.commandID ?? 0])
        guard decision.accepted else { return false }
        let operation = presentationRequests.operation
        if !request.source.isPassive { cancelHoverReveal() }
        onPresentationRequested?(self, request)
        guard decision == .start else { return true }
        return performPresentation(request, operation: operation)
    }

    private func performPresentation(_ request: StashPresentationRequest, operation: UInt) -> Bool {
        guard presentationRequests.owns(operation: operation) else {
            diagnose("session.presentation-execution-dropped", ["operation": operation, "reason": "superseded-before-write"])
            return false
        }
        guard acceptsPresentationRequests, request.expanded || !isPinned else {
            presentationRequests.cancel()
            diagnose("session.presentation-execution-dropped", ["operation": operation, "reason": "unavailable-or-pinned"])
            return false
        }
        busy = true
        let accepted = request.expanded
            ? performExpand(fromDock: request.fromDock, merged: request.merged)
            : performCollapse(merged: request.merged)
        // A synchronous native refusal must release the target it admitted,
        // but cannot erase a newer operation begun by a completion callback.
        if !accepted, presentationRequests.owns(operation: operation) {
            presentationRequests.cancel()
            busy = false
            if !request.expanded, isExpanded, !isPinned, !awaitingWindowControl,
               leaveWatcher.leaveTimer == nil {
                startLeaveWatch()
                refreshPinControl()
            }
        }
        diagnose("session.presentation-execution", ["source": request.source.rawValue, "targetExpanded": request.expanded,
            "accepted": accepted, "operation": operation, "command": request.commandID ?? 0])
        return accepted
    }

    /// Invalidate callbacks carrying pre-change coordinates before waiting for
    /// display enumeration. The settled transaction will restore presentation.
    func prepareForScreenSetChange(invalidateSpacePreparation: Bool = true) {
        // Re-entering the same pending target cannot invalidate the callback
        // whose completion is the only event able to resume its control wait.
        if !invalidateSpacePreparation,
           recoverySpacePreparation.state == .pending || pendingSeamReveal?.forRecovery == true { return }
        if invalidateSpacePreparation {
            if recoverySpacePreparation.state == .pending { onControlReady?(self) }
            if pendingPresentation != nil || pendingSeamReveal?.forRecovery == true { onControlReady?(self) }
            recoverySpacePreparation.cancel()
            cancelPresentationConfirmation()
        }
        pendingMinimize = nil
        pendingSeamReveal = nil
        diagnose("session.environment-pause")
        recoveryEpochActive = isManaged || pendingScreenSetRecovery != nil
        externalGeometryWasDragged = false
        needsScreenSetRepair = needsScreenSetRepair || busy || restoringShared || phase == .captured
        cancelHoverReveal()
        leaveWatcher.stop()
        outsideSince = nil
        lastSiblingInteractionAt = nil
        pendingGeometryDetach?.cancel()
        pendingGeometryDetach = nil
        animator.cancel()
        presentationRequests.cancel()
        lifecycleGeneration += 1
        focusReturn.cancel()
        spaceRevealGeneration += 1
        restoringShared = false
        busy = false
    }

    func resumeAfterScreenSetChange() {
        guard !awaitingWindowControl, pendingScreenSetRecovery == nil else { return }
        recoveryEpochActive = false
        leaveStashIfFullScreened()
        // A quiet increment can skip every AX write and still needs to resume
        // the watcher paused during enumeration.
        if isExpanded, !isPinned, leaveTimer?.isValid != true {
            lastSiblingInteractionAt = nil
            startLeaveWatch()
        }
        diagnose("session.environment-resume")
    }

    /// Full-screening a window that is open on an edge ends the stash and
    /// leaves the window where the system put it.
    func leaveStashIfFullScreened() {
        guard isManaged, !awaitingWindowControl, phase == .expanded || phase == .captured else { return }
        guard services.control.isFullScreen(windowElement) == true else { return }
        shutdown(event: .detachedFromEdge)
    }

    func mergeReveal(source: StashRequestSource = .mergeClick, expectedRevision: UInt? = nil) {
        guard !isPinned else { return }
        _ = expand(fromDock: false, merged: true, source: source, expectedRevision: expectedRevision)
    }

    func mergeHide() {
        guard !isPinned else { return }
        _ = collapse(merged: true, source: .mergeClick)
    }

    func togglePin() {
        guard !awaitingWindowControl, !busy,
              let next = FourStateSessionPolicy.transition(from: visualState, action: isPinned ? .unpin : .pin),
              isExpanded else { return }
        cancelPendingRecovery()
        presentationRequests.discardPending()
        focusReturn.cancel()
        isPinned = next.isPinned
        if isPinned { leaveWatcher.stop() } else { startLeaveWatch() }
        refreshPinControl()
        notifyChanged()
    }

    func shutdown(event: SessionLifecyclePolicy.Event,
                  desktop: (() -> RescueDesktop)? = nil) {
        let desktop = desktop ?? { self.environmentGate.releaseDesktop() }
        diagnose("session.shutdown", ["reason": String(describing: event)])
        let owned = ownsWindowPresentation
        let settledExpanded = isExpanded && !busy && !usingSharedMinimize
        let hadUnconfirmedMinimize = unconfirmedOwnedMinimize
        confirmations.cancelAll()
        let preservingRecovery = environmentGate.state.isApplying && (event == .miniaturized || event == .visibleFallback)
            && pendingScreenSetRecovery != nil
        if !preservingRecovery {
            if event == .visibleFallback { cancelPendingPlacement() }
            else { cancelPendingRecovery() }
        }
        focusReturn.cancel()
        presentationRequests.cancel()
        lifecycleGeneration += 1
        spaceRevealGeneration += 1
        pendingGeometryDetach?.cancel()
        pendingGeometryDetach = nil
        ignoringGeometryNotifications = true
        animator.cancel()
        busy = false
        restoringShared = false
        clickCollapseLockActive = false
        outsideSince = nil
        lastSiblingInteractionAt = nil
        cancelHoverReveal()
        leaveWatcher.stop()
        let needsExitLanding = event == .appQuitting || event == .appDisabled
            || event == .visibleFallback || event == .accessibilityLost
        let exitDesktop = owned && needsExitLanding && !awaitingWindowControl ? desktop() : nil
        let undo = undoPresentation(for: event, owned: owned, exitDesktop: exitDesktop, settledExpanded: settledExpanded)
        let restorationSettled = SessionLifecyclePolicy.shouldClearRescueRecords(
            for: event,
            restorePositionSucceeded: undo.position,
            restoreAlphaSucceeded: undo.alpha,
            restoreUnminimizeSucceeded: undo.unminimized,
            ownsPresentation: owned
        ) && (!needsExitLanding || windowID.map {
            rescue.isVisiblyRestored(windowElement, windowID: $0, pid: pid, on: (exitDesktop ?? desktop()).displays)
        } == true)
        if restorationSettled {
            rescue.clear(processID: pid, windowNumber: windowID)
        }
        hideMarker()
        pinWindow.conceal()
        effects.stop()
        if SessionLifecyclePolicy.shouldUninstallObservers(for: event) {
            uninstallObserver()
        }
        phase = .idle
        needsScreenSetRepair = preservingRecovery
        recoveryEpochActive = preservingRecovery
        edge = nil
        presentation = nil
        usingSharedMinimize = !undo.unminimized
        lastOwnedMinimizeAt = .distantPast
        isPinned = false
        if restorationSettled, SessionLifecyclePolicy.shouldClearDisplayBinding(for: event) {
            displayID = nil
            restoreFrame = nil
            rescueVisibleFrame = nil
            rescueDisplayFrame = nil
            if !preservingRecovery {
                preferredSize = nil
                preferredRelativeY = nil
            }
        }
        if !environmentGate.state.isApplying {
            switch event {
            case .detachedFromEdge, .windowDestroyed, .appDisabled, .appTerminated:
                if let windowID {
                    environmentGate.onForgetPlacement?(windowID, bundleID, event != .detachedFromEdge)
                }
            case .miniaturized, .visibleFallback, .appQuitting, .accessibilityLost:
                break
            }
        }
        if isTemporary, !preservingRecovery, restorationSettled || !owned {
            if binding.observer != nil { uninstallObserver() }
            isTemporary = false
            ignoringGeometryNotifications = false
            onEnded?(self, event)
            return
        }
        if SessionLifecyclePolicy.shouldRemoveManagerSession(for: event) {
            onEnded?(self, event)
        }
        ignoringGeometryNotifications = false
        if hadUnconfirmedMinimize, SessionLifecyclePolicy.shouldRestoreVisibility(for: event),
           !awaitingWindowControl, pendingMinimizeRelease == nil {
            // Fresh binding validation must finish release before the dossier
            // can be removed. The current read may predate both queued writes.
            markWindowControlUnavailable()
        }
        diagnose("session.shutdown-result", ["reason": String(describing: event),
                                             "positionOK": undo.position, "alphaOK": undo.alpha,
                                             "unminimizeOK": undo.unminimized, "rescueCleared": restorationSettled])
        notifyChanged()
    }

    private func expandedFrame(_ frame: CGRect, edge: DisplayEdge, display: DisplayGeometry) -> CGRect {
        CGRect(origin: StashGeometryPolicy.expandedOrigin(edge: edge, frame: frame, display: display.frame,
                                                          lockedWidth: lockedWidth),
               size: CGSize(width: lockedWidth, height: frame.height))
    }

    func capture(
        edge: DisplayEdge,
        frame: CGRect,
        display: DisplayGeometry,
        screen _: NSScreen,
        primaryHeight _: CGFloat
    ) -> Bool {
        diagnose("session.capture-request", ["targetDisplay": display.id, "targetEdge": edge.rawValue])
        guard !environmentGate.state.blocksUserGeometry, !awaitingWindowControl,
              FourStateSessionPolicy.transition(from: visualState, action: .stash) == .stashed,
              StashSessionPolicy.phase(after: .capture, from: phase) == .captured else { return false }
        cancelPendingRecovery()
        windowHiddenForSpace = false
        self.edge = edge
        self.displayID = display.id
        self.rescueDisplayFrame = display.frame
        lockedWidth = frame.width
        let expanded = expandedFrame(frame, edge: edge, display: display)
        restoreFrame = expanded
        preferredSize = expanded.size
        preferredRelativeY = StashGeometryPolicy.relativeY(of: expanded, in: display.visibleFrame)
        rescueVisibleFrame = restoreFrame
        phase = .captured
        if collapse(source: .capture) { return true }
        restoreFrame = frame
        shutdown(event: .visibleFallback)
        return false
    }

    @discardableResult
    func collapse(merged: Bool = false, source: StashRequestSource = .explicit) -> Bool {
        requestPresentation(StashPresentationRequest(expanded: false, merged: merged, source: source))
    }

    private func performCollapse(merged: Bool) -> Bool {
        let operation = presentationRequests.operation
        diagnose("session.collapse-request", ["merged": merged])
        guard let next = StashSessionPolicy.phase(after: .collapse, from: phase),
              let edge,
              let frame = services.control.frame(of: windowElement) ?? restoreFrame else {
            return false
        }
        cancelPendingRecovery()
        focusReturn.beginOperation()
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        let cgDisplays = DisplayCatalog.adjacencyGeometries(screens: screens)
        let intersectionID = owningDisplay(for: frame, screens: screens, primaryHeight: primaryHeight)?.0.id
        guard let display = StashSessionPolicy.displayForCollapse(
            sessionDisplayID: displayID,
            intersectionDisplayID: intersectionID,
            displays: cgDisplays
        ) else {
            return false
        }
        let presentation = StashSessionPolicy.collapsePresentation(at: edge, of: display, windowFrame: frame, in: cgDisplays)
        if presentation == .systemMinimize {
            guard let screen = DisplayCatalog.screen(withID: display.id, screens: screens),
                  let cgDisplayID = DisplayCatalog.displayID(for: screen) else {
                return false
            }
            seamSpaceAvailability = services.spaces.availability(for: cgDisplayID)
            guard canBeginSeamReveal else { return false }
        }
        self.presentation = presentation
        lockedWidth = frame.width > 0 ? frame.width : lockedWidth
        let expanded = expandedFrame(frame, edge: edge, display: display)
        restoreFrame = expanded
        preferredSize = preferredSize ?? expanded.size
        if preferredRelativeY == nil {
            preferredRelativeY = StashGeometryPolicy.relativeY(of: expanded, in: display.visibleFrame)
        }
        rescueVisibleFrame = expanded
        rescueDisplayFrame = display.frame
        windowID = windowID ?? services.control.windowID(of: windowElement)
        guard rescue.persist(session: self) else { return false }
        leaveWatcher.stop()
        pinWindow.conceal()
        switch presentation {
        case .systemMinimize:
            return beginSeamCollapse(next: next, frame: frame, expanded: expanded,
                                                display: display, edge: edge, merged: merged)
        case .slideOffscreen:
            beginOuterCollapse(next: next, frame: frame, expanded: expanded, display: display,
                               edge: edge, merged: merged, primaryHeight: primaryHeight, operation: operation)
            return true
        }
    }

    @discardableResult
    func expand(fromDock: Bool, merged: Bool = false, source: StashRequestSource = .explicit,
                expectedRevision: UInt? = nil) -> Bool {
        requestPresentation(StashPresentationRequest(expanded: true, fromDock: fromDock, merged: merged, source: source),
                            expectedRevision: expectedRevision)
    }

    private func performExpand(fromDock: Bool, merged: Bool) -> Bool {
        let operation = presentationRequests.operation
        diagnose("session.expand-request", ["fromDock": fromDock, "merged": merged])
        guard let next = StashSessionPolicy.phase(after: .expand, from: phase),
              let restoreFrame else {
            return false
        }
        cancelPendingRecovery()
        focusReturn.beginOperation()
        busy = true
        cancelHoverReveal()
        windowHiddenForSpace = false
        if usingSharedMinimize {
            return prepareAndExpandSharedMinimize(next: next, restoreFrame: restoreFrame, fromDock: fromDock)
        }
        return beginOuterExpand(next: next, frame: restoreFrame, fromDock: fromDock,
                                merged: merged, operation: operation)
    }

    func finishExpand(next: StashSessionPhase, frame: CGRect, fromDock: Bool, activatesApp: Bool = true) {
        let completedOperation = presentationRequests.operation
        let pending = presentationRequests.complete()
        let requestRevision = presentationRequests.revision
        phase = next
        busy = false
        if activatesApp { activateApp() }
        showMarker(windowQuartz: frame)
        startLeaveWatch()
        lastSiblingInteractionAt = nil
        diagnose("session.presentation-complete", ["boundary": "expand", "completedOperation": completedOperation])
        refreshPinControl()
        if FocusReturnPolicy.shouldReleaseAfterExpand(fromDock: fromDock) {
            scheduleFocusRelease()
        }
        onExpanded?(self)
        notifyChanged()
        runPendingPresentation(pending, revision: requestRevision)
    }
    func finishCollapse(next: StashSessionPhase, frame: CGRect, merged: Bool) {
        let completedOperation = presentationRequests.operation
        let pending = presentationRequests.complete()
        let requestRevision = presentationRequests.revision
        phase = next
        busy = false
        rescue.persist(session: self)
        showMarker(windowQuartz: frame)
        diagnose("session.presentation-complete", ["boundary": "collapse", "completedOperation": completedOperation])
        refreshPinControl()
        if !merged {
            scheduleFocusRelease()
        }
        notifyChanged()
        onCollapsed?(self)
        runPendingPresentation(pending, revision: requestRevision)
    }

    func runPendingPresentation(_ request: StashPresentationRequest?, revision: UInt) {
        guard request != nil else { return }
        guard acceptsPresentationRequests, !busy,
              let replay = presentationRequests.resume(revision: revision, phase: phase) else {
            diagnose("session.presentation-replay-dropped", ["expectedRevision": revision])
            return
        }
        diagnose("session.presentation-replay", ["expectedRevision": revision, "source": replay.source.rawValue,
                                                 "command": replay.commandID ?? 0])
        _ = performPresentation(replay, operation: presentationRequests.operation)
    }

    func notifyChanged() {
        diagnose("session.changed")
        onChanged?(self)
    }

    func diagnose(_ event: String, _ fields: @autoclosure () -> [String: Any] = [:]) {
        guard StashDiagnostics.isEnabled else { return }
        var row = fields()
        row.merge([
            "app": bundleID, "session": mergeID, "pid": pid, "subjectLaunch": processLaunchDate?.timeIntervalSince1970 ?? -1,
            "window": windowID ?? 0, "ax": String(CFHash(windowElement)), "phase": String(describing: phase),
            "display": displayID ?? "none", "edge": edge?.rawValue ?? 0, "presentation": presentation.map { String(describing: $0) } ?? "none",
            "pinned": isPinned, "busy": busy, "desiredExpanded": desiredPresentationIsExpanded,
            "requestRevision": presentationRequests.revision, "presentationOperation": presentationRequests.operation
        ]) { _, current in current }
        for (name, request) in [("active", presentationRequests.active), ("pending", presentationRequests.pending),
                                ("deferred", presentationRequests.deferred)] {
            row[name + "Request"] = request.map { ["expanded": $0.expanded, "source": $0.source.rawValue,
                                                  "command": $0.commandID ?? 0] as [String: Any] } ?? [:]
        }
        row.merge([
            "restoringShared": restoringShared, "usingSharedMinimize": usingSharedMinimize, "leaveWatch": leaveTimer?.isValid == true, "needsRepair": needsScreenSetRepair,
            "quiet": environmentGate.state.blocksUserGeometry,
            "restoreFrame": restoreFrame.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? [],
            "awaitingControl": awaitingWindowControl, "bindingGeneration": windowBindingGeneration, "lifecycleGeneration": lifecycleGeneration,
            "recoveryPending": pendingScreenSetRecovery != nil, "minimizeConfirmationPending": pendingMinimize != nil,
            "presentationConfirmationPending": pendingPresentation != nil, "seamRevealPending": pendingSeamReveal != nil,
            "minimizeReleaseConfirmationPending": pendingMinimizeRelease != nil, "unconfirmedOwnedMinimize": unconfirmedOwnedMinimize
        ]) { _, current in current }
        StashDiagnostics.record(event, row)
    }

    func diagnoseLeaveGate(_ reason: String) {
        guard StashDiagnostics.isEnabled, diagnosticLeaveReason != reason else { return }
        diagnosticLeaveReason = reason
        diagnose("session.leave-gate", ["reason": reason])
    }
}
