import AppKit
import ApplicationServices
import EdgeStashLogic

/// One polling pass advances one outstanding semantic write. The requesting
/// session owns phase transitions; the driver owns the bounded readback.
final class ConfirmationDriver {
    typealias Minimize = (confirmation: WindowWriteConfirmation, next: StashSessionPhase, frame: CGRect, merged: Bool)
    typealias Presentation = (confirmation: WindowWriteConfirmation, phase: StashSessionPhase,
                              presentation: StashCollapsePresentation, frame: CGRect, displayFrame: CGRect, edge: DisplayEdge)
    struct SeamRecovery {
        let presentation: StashCollapsePresentation
        let pinned: Bool
    }

    struct SeamReveal {
        let confirmation: WindowWriteConfirmation
        let windowID: UInt32
        let displayID: CGDirectDisplayID
        let spaceID: UInt64
        let frame: CGRect
        let next: StashSessionPhase
        let fromDock: Bool
        let operation: UInt
        let recovery: SeamRecovery?
        var forRecovery: Bool { recovery != nil }
    }

    enum RevealRoute {
        case outer, system
        case seam(CGDirectDisplayID, UInt64)
    }

    struct Reveal {
        let confirmation: WindowWriteConfirmation
        let operation: UInt
        let route: RevealRoute
        let display: DisplayGeometry
        let edge: DisplayEdge
        let frame: CGRect
        let next: StashSessionPhase
        let fromDock: Bool
        let recovery: SeamRecovery?
    }

    struct Compensation {
        // Nil means a display/binding pause forbids sending the inverse yet.
        let confirmation: WindowWriteConfirmation?
        var sawDeminimize: Bool
    }

    struct OuterPark {
        let confirmation: WindowWriteConfirmation
        let operation: UInt
        let windowID: UInt32
        let display: DisplayGeometry
        let edge: DisplayEdge
        let expanded: CGRect
        let expected: CGRect
        let next: StashSessionPhase
        let merged: Bool
        let placed: Bool
        let alphaSet: Bool
    }

    enum Tick { case minimizeRelease, compensation, reveal, seamReveal, minimize, interruptedHide, outerPark, presentation }

    // Display changes retire coordinates and queued input, but cannot
    // retract an acknowledged minimize that the other process still owns.
    private var interruptedHide: WindowWriteConfirmation? {
        didSet { if oldValue != nil || interruptedHide != nil { changed() } }
    }

    func preserveHideDeadline() {
        guard interruptedHide == nil, unconfirmedOwnedMinimize else { return }
        if let hide = minimizeConfirmation {
            interruptedHide = hide.confirmation
        } else if let repair = presentationConfirmation, repair.phase == .collapsed,
                  repair.presentation == .systemMinimize {
            interruptedHide = repair.confirmation
        }
    }

    func interruptedHideSettled(minimized: Bool?, now: TimeInterval, generation: UInt) -> Bool {
        guard self.generation == generation else { return false }
        guard let interruptedHide else { return true }
        guard interruptedHide.observe(matches: minimized == true, now: now) != .waiting else { return false }
        self.interruptedHide = nil
        if minimized == true { unconfirmedOwnedMinimize = false }
        return true
    }

    var outerPark: OuterPark? {
        didSet { if oldValue != nil || outerPark != nil { changed() } }
    }

    var compensation: Compensation? {
        didSet { if oldValue != nil || compensation != nil { changed() } }
    }
    var reveal: Reveal? {
        didSet { if oldValue != nil || reveal != nil { changed() } }
    }

    var minimizeConfirmation: Minimize? {
        didSet { if oldValue != nil || minimizeConfirmation != nil { changed() } }
    }
    var presentationConfirmation: Presentation? {
        didSet { if oldValue != nil || presentationConfirmation != nil { changed() } }
    }
    var seamRevealConfirmation: SeamReveal? {
        didSet { if oldValue != nil || seamRevealConfirmation != nil { changed() } }
    }
    var minimizeReleaseConfirmation: WindowWriteConfirmation? {
        didSet { if oldValue != nil || minimizeReleaseConfirmation != nil { changed() } }
    }
    var unconfirmedOwnedMinimize = false
    var lastMinimizeCheck = Date.distantPast
    var lastOwnedMinimizeAt = Date.distantPast
    var onPendingWriteChanged: (() -> Void)?
    private(set) var generation: UInt = 0

    private func changed() {
        generation &+= 1
        onPendingWriteChanged?()
    }

    func cancelAll() {
        generation &+= 1
        interruptedHide = nil
        outerPark = nil
        compensation = nil
        reveal = nil
        if minimizeConfirmation != nil { minimizeConfirmation = nil }
        if presentationConfirmation != nil { presentationConfirmation = nil }
        if seamRevealConfirmation != nil { seamRevealConfirmation = nil }
        if minimizeReleaseConfirmation != nil { minimizeReleaseConfirmation = nil }
    }

    var nextTick: Tick? {
        if minimizeReleaseConfirmation != nil { return .minimizeRelease }
        if compensation != nil { return .compensation }
        if interruptedHide != nil { return .interruptedHide }
        if reveal != nil { return .reveal }
        if seamRevealConfirmation != nil { return .seamReveal }
        if minimizeConfirmation != nil { return .minimize }
        if outerPark != nil { return .outerPark }
        if presentationConfirmation != nil { return .presentation }
        return nil
    }

    func observeMinimize(minimized: Bool?, now: TimeInterval, generation: UInt) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation else { return nil }
        return minimizeConfirmation?.confirmation.observe(matches: minimized == true, now: now)
    }

    func observePresentation(frame: CGRect?, surfaceFrame: CGRect?, minimized: Bool?, alpha: Float?, now: TimeInterval,
                             generation: UInt, otherDisplays: [CGRect] = []) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation, let pending = presentationConfirmation else { return nil }
        let matches = WindowRecoveryPolicy.presentationAgrees(
            phase: pending.phase, presentation: pending.presentation, expectedFrame: pending.frame,
            actualFrame: frame, surfaceFrame: surfaceFrame, minimized: minimized, alpha: alpha,
            displayFrame: pending.displayFrame, edge: pending.edge,
            otherDisplayFrames: otherDisplays
        )
        return pending.confirmation.observe(matches: matches, now: now)
    }

    func observeSeamReveal(minimized: Bool?, now: TimeInterval, generation: UInt) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation else { return nil }
        return seamRevealConfirmation?.confirmation.observe(matches: minimized == false, now: now)
    }

    enum MinimizeReleaseResult: Equatable {
        case pending, confirmedVisible, stillMinimized, unreadable
    }

    // A false read may predate both the original hide and its inverse.
    // Do not sample or clear the release until the full settle bound.
    func observeMinimizeRelease(now: TimeInterval, minimized: () -> Bool?) -> MinimizeReleaseResult {
        guard minimizeReleaseConfirmation?.hasSettled(now: now) == true else { return .pending }
        let ticket = generation
        let state = minimized()
        guard ticket == generation else { return .pending }
        minimizeReleaseConfirmation = nil
        guard let state else { return .unreadable }
        return state ? .stillMinimized : .confirmedVisible
    }
}

extension StashSession {
    var hasPendingWriteConfirmation: Bool { confirmations.nextTick != nil }
    var pendingMinimize: ConfirmationDriver.Minimize? {
        get { confirmations.minimizeConfirmation }
        set { confirmations.minimizeConfirmation = newValue }
    }
    var pendingPresentation: ConfirmationDriver.Presentation? {
        get { confirmations.presentationConfirmation }
        set { confirmations.presentationConfirmation = newValue }
    }
    var pendingSeamReveal: ConfirmationDriver.SeamReveal? {
        get { confirmations.seamRevealConfirmation }
        set { confirmations.seamRevealConfirmation = newValue }
    }
    var hasPendingSeamRecovery: Bool {
        pendingSeamReveal?.forRecovery == true || confirmations.reveal?.recovery != nil
    }
    var pendingMinimizeRelease: WindowWriteConfirmation? {
        get { confirmations.minimizeReleaseConfirmation }
        set { confirmations.minimizeReleaseConfirmation = newValue }
    }
    var unconfirmedOwnedMinimize: Bool {
        get { confirmations.unconfirmedOwnedMinimize }
        set { confirmations.unconfirmedOwnedMinimize = newValue }
    }
    var lastMinimizeCheck: Date {
        get { confirmations.lastMinimizeCheck }
        set { confirmations.lastMinimizeCheck = newValue }
    }
    var lastOwnedMinimizeAt: Date {
        get { confirmations.lastOwnedMinimizeAt }
        set { confirmations.lastOwnedMinimizeAt = newValue }
    }
    var onPendingWriteChanged: (() -> Void)? {
        get { confirmations.onPendingWriteChanged }
        set { confirmations.onPendingWriteChanged = newValue }
    }

    /// Keep the same display and side while rebasing actual desktop geometry.
    @discardableResult
    func refreshCollapsePresentation() -> Bool {
        let result = reconcileScreenSetPresentation()
        if result == .waitingForControl {
            // Geometry refreshes outside a screen transaction need the same
            // retry owner to consume their asynchronous readback completion.
            environmentGate.onRequestWaitForControl?(self)
            return true
        }
        return result == .succeeded
    }

    func reconcileScreenSetPresentation(
        inspectFirst: Bool = false,
        readWindows: (() -> [StashRecoverySurface]?)? = nil
    ) -> ScreenSetApplicationResult {
        let readWindows = readWindows ?? self.services.surface.recoverySnapshot
        guard isManaged, let edge, let displayID else { return .failed }
        guard !awaitingWindowControl else { return .waitingForControl }
        if isExpanded, self.services.control.isFullScreen(windowElement) == true {
            // The settled callback releases this user-owned full-screen
            // transition outside the coordinator guard. Never reframe it.
            cancelPendingRecovery()
            diagnose("session.recovery-yielded-fullscreen")
            return .succeeded
        }
        let displays = DisplayCatalog.adjacencyGeometries()
        guard let display = displays.first(where: { $0.id == displayID }) else { return .failed }
        if confirmations.compensation != nil { return .waitingForControl }
        if pendingSeamReveal?.forRecovery == true {
            return advancePendingSeamReveal()
        }
        if confirmations.reveal?.recovery != nil {
            return confirmRevealPlacement()
        }
        if pendingPresentation != nil {
            return confirmScreenSetPresentation(readWindows: readWindows)
        }
        // A disabled beacon is a temporary hold, not a successful restore.
        // A second same-layout wake may inspect directly instead of applying
        // the retry slot. Reinstall the original expanded target in that case.
        if isCollapsed, usingSharedMinimize, let intent = pendingScreenSetRecovery,
           intent.expanded, screenSetSlot?.sameAnchor(as: intent.placement) == true {
            return applyScreenSetSlot(displayID: displayID, edge: edge, intent: intent)
        }
        let ticket = confirmations.generation
        let minimized = self.services.control.boolResult(windowElement, kAXMinimizedAttribute as String)
        guard confirmations.interruptedHideSettled(minimized: minimized.value, now: services.clock.uptime,
                                                   generation: ticket) else { return .waitingForControl }
        guard let isMinimized = minimized.value else {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        if isMinimized, !usingSharedMinimize, presentation != .systemMinimize {
            // A yellow-button minimize may arrive while AX notifications
            // are paused. A stored outer slot does not own that minimize.
            cancelPendingRecovery()
            diagnose("session.recovery-yielded-minimize")
            shutdown(event: .miniaturized)
            return .succeeded
        }
        let frameRead = self.services.control.frameResult(of: windowElement)
        // Minimized windows need not export a usable frame. Their saved
        // visible geometry and display identity remain authoritative.
        guard frameRead.value != nil || (isMinimized && restoreFrame != nil) else {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        let frame = restoreFrame ?? frameRead.value!
        let rebased = StashGeometryPolicy.screenSetFrame(
            frame: frame, previousDisplay: rescueDisplayFrame, display: display.frame,
            visibleDisplay: display.visibleFrame, edge: edge,
            preferredSize: preferredSize, relativeY: preferredRelativeY
        )
        let computedNext = classifyEdge(edge, on: display, frame: rebased, in: displays)
        let next = WindowRecoveryPolicy.effectiveCollapsedPresentation(
            computed: isExpanded && outerMinimizeFallbackAnchor != nil ? .systemMinimize : computedNext, expanded: isExpanded,
            currentlyMinimized: isMinimized, ownsMinimize: usingSharedMinimize
        )
        if !isExpanded, next == .slideOffscreen,
           !OuterParkPolicy.canPark(rebased, at: edge, on: display, in: displays) {
            diagnose("session.recovery-destination-overlap")
            return .failed
        }
        let needsSpaceTransaction = WindowRecoveryPolicy.requiresSpacePreparation(
            expanded: isExpanded, minimized: isMinimized, previous: presentation,
            next: next, ownsMinimize: usingSharedMinimize)
        let hidden = CGRect(origin: StashGeometryPolicy.visualHiddenOrigin(
            edge: edge, frame: rebased, display: display.frame, lockedWidth: rebased.width
        ), size: rebased.size)
        let windows = readWindows()
        let surface = windows?.first { $0.windowID == windowID && $0.pid == pid }
        diagnose("session.recovery-observed", [
            "minimized": isMinimized, "frameReadable": frameRead.value != nil,
            "ownerObserved": surface != nil, "alpha": surface?.alpha.map { Double($0) } ?? -1,
            "observedFrame": frameRead.value.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? [],
            "computedPresentation": String(describing: computedNext),
            "effectivePresentation": String(describing: next)
        ])
        let neighbors = displays.filter { $0.id != display.id }.map(\.frame)
        let matches: Bool
        if !isExpanded, next == .slideOffscreen {
            matches = OuterParkPolicy.observe(axFrame: frameRead.value, surfaceFrame: surface?.frame,
                minimized: isMinimized, expected: hidden, display: display.frame, others: neighbors, edge: edge,
                frameWritten: true, alphaSet: true, observedAlpha: surface?.alpha, settled: true) == .parked
        } else {
            matches = surface != nil && WindowRecoveryPolicy.presentationAgrees(
                phase: phase, presentation: next, expectedFrame: isExpanded ? rebased : hidden,
                actualFrame: frameRead.value, surfaceFrame: surface?.frame, minimized: isMinimized, alpha: surface?.alpha,
                displayFrame: display.frame, edge: edge, otherDisplayFrames: neighbors)
        }
        // A settled healthy wake is a read-only presentation check. In
        // particular it must not rewrite every already-minimized seam window.
        if inspectFirst && matches {
            let intent = recoveryIntent
            let rescueChanged = rescueVisibleFrame != rebased || rescueDisplayFrame != display.frame
            restoreFrame = rebased
            lockedWidth = rebased.width
            rescueVisibleFrame = rebased
            rescueDisplayFrame = display.frame
            presentation = next
            usingSharedMinimize = !isExpanded && next == .systemMinimize
            if !isExpanded { phase = .collapsed }
            if rescueChanged, !rescue.persist(session: self) {
                // Keep the already healthy physical presentation. Persistence
                // failure cannot claim completion, or open a hidden window via
                // the generic visible fallback just to retry its journal.
                cancelSeamRecoveryOperation()
                if let intent { retainRecoveryIntent(intent) }
                recoveryEpochActive = false
                refreshPinControl()
                return .waitingForPersistence
            }
            // The system may have restored this window during migration.
            // No new native write is needed, but the operation still owns
            // the newest explicit request until the coordinator commits.
            let completedMove = recoverySpacePreparation.state != .idle
            let request = completedMove ? presentationRequests.complete() : nil
            let revision = presentationRequests.revision
            if completedMove { busy = false }
            if request?.source == .shortcut { isPinned = false }
            finishScreenSetRepair()
            deferPendingPresentation(request, revision: revision)
            diagnose("session.recovery-unchanged")
            return .succeeded
        }
        // Missing metadata is not permission to mutate an unverified numeric
        // surface. The normal discovery pass will resume this target later.
        guard surface != nil, surface?.alpha != nil else {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        restoreFrame = rebased
        lockedWidth = rebased.width
        rescueVisibleFrame = rebased
        rescueDisplayFrame = display.frame
        ignoringGeometryNotifications = true
        defer { ignoringGeometryNotifications = false }
        guard rescue.persist(session: self) else {
            cancelSeamRecoveryOperation()
            if needsSpaceTransaction, let intent = recoveryIntent {
                holdMinimizedRecovery(intent, availability: .unavailable, waiting: false)
                return .blockedSpace
            }
            return .failed
        }
        if needsSpaceTransaction { return repairMinimizedSession(on: display, frame: rebased, next: next) }
        var effectiveNext = next
        if !isExpanded, effectiveNext == .slideOffscreen, outerMinimizeFallbackAnchor != nil {
            if outerMinimizeAvailability(on: display, reason: .clampedBeyondTolerance) != nil {
                effectiveNext = .systemMinimize
            } else {
                outerMinimizeFallbackAnchor = nil
            }
        }
        var frameWritten = true, alphaSet = true
        if isExpanded {
            guard !isMinimized else { return .failed }
            if let windowID, !services.surface.setAlpha(windowID: windowID, alpha: 1) { return .failed }
            usingSharedMinimize = false
            guard services.control.setFrame(windowElement, rebased) else { return .failed }
        } else {
            switch effectiveNext {
            case .systemMinimize:
                guard rehideMinimized(on: display, alreadyMinimized: isMinimized) else { return .failed }
            case .slideOffscreen:
                // Never unminimize directly during an outer reflow. Restores
                // of an owned system hide go through the Space transaction.
                guard !isMinimized, let windowID else { return .failed }
                alphaSet = services.surface.setAlpha(windowID: windowID, alpha: StashGeometryPolicy.hiddenWindowAlpha)
                frameWritten = services.control.setFrame(windowElement, hidden)
                usingSharedMinimize = false
            }
            phase = .collapsed
        }
        presentation = effectiveNext
        if recoverySpacePreparation.state != .idle {
            // The Dock unminimized during migration. Only placement is left;
            // the original recovery operation still owns its queued input.
            recoverySpacePreparation.cancel()
            if presentationRequests.pending?.source == .shortcut { isPinned = false }
        } else {
            presentationRequests.begin(StashPresentationRequest(expanded: isExpanded, source: .recovery))
        }
        busy = true
        pendingPresentation = (WindowWriteConfirmation(now: self.services.clock.uptime),
                               phase, effectiveNext, isExpanded ? rebased : hidden, display.frame, edge)
        self.services.surface.invalidateRecoverySnapshot()
        return confirmScreenSetPresentation(readWindows: readWindows, frameWritten: frameWritten,
                                            alphaSet: alphaSet, beforeWrite: surface)
    }

    func confirmScreenSetPresentation(readWindows: () -> [StashRecoverySurface]?,
                                      frameWritten: Bool = true, alphaSet: Bool = true,
                                      beforeWrite: StashRecoverySurface? = nil) -> ScreenSetApplicationResult {
        guard let pending = pendingPresentation else { return .failed }
        let generation = confirmations.generation
        let observedMinimized = self.services.control.isMinimized(windowElement)
        let observedFrame = self.services.control.frame(of: windowElement)
        let observedSurface = readWindows()?.first { $0.windowID == windowID && $0.pid == pid }
        let displays = DisplayCatalog.adjacencyGeometries()
        guard let home = displays.first(where: { $0.id == displayID }), home.frame == pending.displayFrame else {
            cancelPresentationConfirmation()
            return .failed
        }
        guard generation == confirmations.generation else { return .waitingForControl }
        let neighbors = displays.filter { $0.id != home.id }.map(\.frame)
        let result: WindowWriteConfirmation.Result
        if pending.phase == .collapsed, pending.presentation == .slideOffscreen {
            let observed = OuterParkPolicy.observe(axFrame: observedFrame, surfaceFrame: observedSurface?.frame,
                minimized: observedMinimized, expected: pending.frame, display: home.frame, others: neighbors,
                edge: pending.edge, frameWritten: frameWritten, alphaSet: alphaSet, observedAlpha: observedSurface?.alpha,
                settled: pending.confirmation.hasSettled(now: services.clock.uptime))
            switch observed {
            case .parked: result = .confirmed
            case .waiting: result = .waiting
            case let .failed(reason):
                // An unchanged synchronous snapshot can predate the alpha
                // write. Give it the next read-only pass, never a second write.
                if reason == .alphaIneffective, frameWritten, alphaSet, let beforeWrite,
                   beforeWrite.frame == observedSurface?.frame, beforeWrite.alpha == observedSurface?.alpha {
                    return .waitingForControl
                }
                if reason != .frameUnreadable, reason != .bledOntoNeighbor,
                   outerMinimizeAvailability(on: home, reason: reason) != nil,
                   rehideMinimized(on: home, alreadyMinimized: false) {
                    outerMinimizeFallbackAnchor = (home.id, pending.edge)
                    presentation = .systemMinimize
                    pendingPresentation = (WindowWriteConfirmation(now: services.clock.uptime),
                        .collapsed, .systemMinimize, pending.frame, home.frame, pending.edge)
                    StashDiagnostics.recordFailure(category: .outerParkFallbackMinimize,
                        event: "session.outer-park-fallback", reason: reason.rawValue, appBundleID: bundleID,
                        details: ["stage": "recovery", "display": home.id, "edge": pending.edge == .left ? "left" : "right",
                            "observedAlpha": observedSurface?.alpha.map { String(format: "%.2f", Double($0)) } ?? "n/a"])
                    services.surface.invalidateRecoverySnapshot()
                    return confirmScreenSetPresentation(readWindows: readWindows)
                }
                result = .expired
            }
        } else {
            guard let observed = confirmations.observePresentation(
                frame: observedFrame, surfaceFrame: observedSurface?.frame,
                minimized: observedSurface == nil ? nil : observedMinimized,
                alpha: observedSurface?.alpha, now: services.clock.uptime, generation: generation,
                otherDisplays: neighbors) else { return .waitingForControl }
            result = observed
        }
        let confirmed = result == .confirmed
        diagnose("session.recovery-readback", ["confirmed": confirmed, "minimized": observedMinimized.map { $0 as Any } ?? "unknown",
            "alpha": observedSurface?.alpha.map { Double($0) } ?? -1, "confirmation": String(describing: result),
            "visibleOverlap": observedFrame.map { Double(WindowRecoveryPolicy.visibleOverlapWidth(of: $0, on: pending.displayFrame)) } ?? -1,
            "expectedFrame": [Double(pending.frame.minX), Double(pending.frame.minY), Double(pending.frame.width), Double(pending.frame.height)],
            "observedFrame": observedFrame.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? []])
        switch result {
        case .waiting: return .waitingForControl
        case .expired:
            let overlap = observedFrame.map {
                WindowRecoveryPolicy.visibleOverlapWidth(of: $0, on: pending.displayFrame)
            }
            let overlapText = overlap.map { String(format: "%.1f", Double($0)) } ?? "unreadable"
            StashDiagnostics.recordFailure(
                category: .recoveryFailed,
                event: "session.recovery-readback-expired",
                reason: "presentationConfirmationExpired",
                appBundleID: bundleID,
                details: [
                    "phase": String(describing: pending.phase),
                    "presentation": String(describing: pending.presentation),
                    "minimized": observedMinimized.map { $0 ? "true" : "false" } ?? "unknown",
                    "visibleOverlap": overlapText
                ]
            )
            cancelPresentationConfirmation()
            return .failed
        case .confirmed:
            let completedOperation = presentationRequests.operation
            let request = presentationRequests.complete()
            let revision = presentationRequests.revision
            pendingPresentation = nil
            busy = false
            phase = pending.phase
            presentation = pending.presentation
            if pending.phase == .expanded, let observedFrame, WindowRecoveryPolicy.isUsableFrame(observedFrame) {
                restoreFrame = observedFrame
                lockedWidth = observedFrame.width
            }
            unconfirmedOwnedMinimize = false
            finishScreenSetRepair()
            diagnose("session.presentation-complete", ["boundary": "recovery", "completedOperation": completedOperation])
            deferPendingPresentation(request, revision: revision)
            return .succeeded
        }
    }

    func cancelPresentationConfirmation() {
        guard pendingPresentation != nil else { return }
        pendingPresentation = nil
        busy = false
        presentationRequests.cancel()
    }

    func deferPendingPresentation(_ request: StashPresentationRequest?, revision: UInt) {
        guard let request else { return }
        // Confirmation can finish inside the coordinator's synchronous write
        // guard. Replay after it commits; a newer action or cancellation wins
        // through the same revision check used by animation completions.
        let generation = confirmations.generation
        services.clock.asyncMain { [weak self] in
            guard let self, self.confirmations.generation == generation else { return }
            self.runPendingPresentation(request, revision: revision)
        }
    }

    func finishScreenSetRepair() {
        cancelPresentationConfirmation()
        unconfirmedOwnedMinimize = false
        recoverySpacePreparation.cancel()
        pendingScreenSetRecovery = nil
        pendingVisibleFallbackOrigin = nil
        recoveryEpochActive = false
        needsScreenSetRepair = false
        if presentation == .systemMinimize { refreshSeamSpaceAvailability() }
        if let restoreFrame { showMarker(windowQuartz: restoreFrame) }
        if isExpanded, !isPinned {
            startLeaveWatch()
        }
        refreshPinControl()
        notifyChanged()
    }

    /// Screen-set restores finish inside the coordinator's write guard. A
    /// visible fallback keeps the original appearance separate from idle.
    func applyScreenSetSlot(
        displayID: String, edge: DisplayEdge, intent: ScreenSetRecoveryIntent? = nil
    ) -> ScreenSetApplicationResult {
        guard DisplayCatalog.screen(withID: displayID) != nil else { return .failed }
        guard !awaitingWindowControl else { return .waitingForControl }
        guard pendingMinimizeRelease == nil else { return .waitingForControl }
        if self.displayID == displayID, self.edge == edge,
           pendingPresentation != nil || hasPendingSeamRecovery || confirmations.compensation != nil {
            // A read-only confirmation must not reinstall the pre-rebase
            // intent frame, reset phase, or cancel a newer named request.
            return reconcileScreenSetPresentation(inspectFirst: true)
        }
        cancelPresentationConfirmation()
        if let intent { recoverySpacePreparation.select(intent.placement) }
        prepareForScreenSetChange(invalidateSpacePreparation: false)
        if let intent {
            restoreFrame = intent.frame ?? restoreFrame
            rescueDisplayFrame = intent.displayFrame ?? rescueDisplayFrame
            preferredSize = intent.preferredSize ?? intent.placement.preferredSize ?? preferredSize
            preferredRelativeY = intent.relativeY ?? intent.placement.relativeY ?? preferredRelativeY
            pendingScreenSetRecovery = intent
        } else if phase == .idle {
            restoreFrame = self.services.control.frame(of: windowElement) ?? restoreFrame
        }
        isPinned = intent?.pinned ?? false
        pinWindow.conceal()
        if self.displayID != displayID || self.edge != edge {
            outerMinimizeFallbackAnchor = nil
        }
        self.edge = edge
        self.displayID = displayID
        phase = intent?.expanded == true ? .expanded : .captured
        windowHiddenForSpace = false
        return reconcileScreenSetPresentation(inspectFirst: true)
    }

    var recoveryIntent: ScreenSetRecoveryIntent? {
        if let pendingScreenSetRecovery { return pendingScreenSetRecovery }
        guard let slot = screenSetSlot else { return nil }
        return ScreenSetRecoveryIntent(placement: slot, expanded: isExpanded, pinned: isPinned,
                                       frame: restoreFrame, displayFrame: rescueDisplayFrame,
                                       preferredSize: preferredSize ?? slot.preferredSize,
                                       relativeY: preferredRelativeY ?? slot.relativeY)
    }

    func retainRecoveryIntent(_ intent: ScreenSetRecoveryIntent) {
        pendingScreenSetRecovery = intent
        needsScreenSetRepair = true
        recoveryEpochActive = true
    }

    func cancelPendingRecovery() {
        pendingVisibleFallbackOrigin = nil
        cancelPendingPlacement()
    }

    private func cancelSeamRecoveryOperation() {
        let interrupted = hasPendingSeamRecovery || recoverySpacePreparation.state != .idle
        recoverySpacePreparation.cancel()
        guard interrupted else { return }
        pendingSeamReveal = nil
        confirmations.reveal = nil
        presentationRequests.cancel()
        restoringShared = false
        busy = false
    }

    func cancelPendingPlacement() {
        cancelSeamRecoveryOperation()
        cancelPresentationConfirmation()
        pendingScreenSetRecovery = nil
        recoveryEpochActive = false
        needsScreenSetRepair = false
        environmentGate.onCancelRestoration?(self)
    }

    func leaveStash(to origin: CGPoint, maxSize: CGSize? = nil, preservingRecovery intent: ScreenSetRecoveryIntent? = nil,
                    on desktop: RescueDesktop? = nil) {
        pendingScreenSetRecovery = intent
        ignoringGeometryNotifications = true
        let rawSize = restoreFrame?.size
            ?? self.services.control.frame(of: windowElement)?.size
            ?? CGSize(width: max(lockedWidth, 100), height: 400)
        let size: CGSize
        if let maxSize, maxSize.width > 0, maxSize.height > 0 {
            size = CGSize(
                width: min(rawSize.width, max(100, maxSize.width)),
                height: min(rawSize.height, max(100, maxSize.height))
            )
        } else {
            size = rawSize
        }
        restoreFrame = CGRect(origin: origin, size: size)
        if awaitingWindowControl {
            // A genuine display departure can supersede a suspended stash.
            // Keep its usable landing point without writing through an
            // unverified reference. Discovery completes this fallback first.
            pendingVisibleFallbackOrigin = origin
            phase = .idle
            edge = nil
            presentation = nil
            isPinned = false
            hideMarker()
            pinWindow.conceal()
            ignoringGeometryNotifications = false
            diagnose("session.fallback-waits-for-control")
            return
        }
        shutdown(event: .visibleFallback, desktop: { desktop ?? self.environmentGate.releaseDesktop() })
    }

    func completePendingVisibleFallback() {
        guard let origin = pendingVisibleFallbackOrigin, !awaitingWindowControl else { return }
        leaveStash(to: origin, preservingRecovery: pendingScreenSetRecovery)
    }

    func restoreExitPlacement(on desktop: RescueDesktop, fallback: Bool) -> Bool {
        let key = windowID.map { ScreenSetWindowKey(windowNumber: $0, bundleID: bundleID) }
        guard let restoreFrame,
              let landing = desktop.exitFrame(restoreFrame, key: key, displayID: displayID, edge: edge) else { return false }
        // A rejected write to a valid landing consumes this automatic attempt.
        if fallback { pendingVisibleFallbackOrigin = nil }
        return services.control.setFrame(windowElement, landing)
    }

    func undoPresentation(
        for event: SessionLifecyclePolicy.Event, owned: Bool, exitDesktop: RescueDesktop?, settledExpanded: Bool
    ) -> (position: Bool, alpha: Bool, unminimized: Bool) {
        guard owned else { return (true, true, true) }
        if event == .detachedFromEdge, !awaitingWindowControl, let liveFrame = self.services.control.frame(of: windowElement) {
            // Keep the user's actual landing frame for a failed visibility
            // undo; a later retry must not return a deliberate drag to the edge.
            restoreFrame = liveFrame
        }
        let shouldRestore = SessionLifecyclePolicy.shouldRestoreVisibility(for: event)
        let isFallback = event == .visibleFallback
        if isFallback, let restoreFrame {
            pendingVisibleFallbackOrigin = restoreFrame.origin
        }
        var positionOK = true
        var alphaOK = true
        var unminimizeOK = true
        if shouldRestore && awaitingWindowControl {
            // Quit/disable/trust loss must not send AX writes through a
            // disputed binding. Preserve the rescue dossier for later help.
            positionOK = false
            unminimizeOK = !usingSharedMinimize
        } else if shouldRestore {
            if usingSharedMinimize, event != .miniaturized {
                // An earlier accepted minimize can still be queued in the
                // target app. Always submit the inverse, even on a false read.
                unminimizeOK = releaseOwnedMinimize()
            }
            if let exitDesktop {
                // An expanded window can have a just-dragged frame before AX
                // posts its change. Leave a usable live window exactly as it is.
                let keepLiveFrame = !isFallback && settledExpanded
                    && self.services.control.frame(of: windowElement).map(exitDesktop.contains) == true
                if !keepLiveFrame { positionOK = restoreExitPlacement(on: exitDesktop, fallback: isFallback) }
            } else if let restoreFrame {
                positionOK = self.services.control.setFrame(windowElement, restoreFrame)
            }
        }
        if SessionLifecyclePolicy.shouldRestoreAlpha(for: event), let windowID {
            alphaOK = self.services.surface.belongsToProcess(windowID: windowID, pid: pid)
                && self.services.surface.setAlpha(windowID: windowID, alpha: 1)
            if alphaOK, event == .detachedFromEdge {
                alphaOK = (services.surface.recoverySurface(windowID: windowID, pid: pid)?.alpha ?? 0) >= 0.99
            }
        }
        if event == .detachedFromEdge, usingSharedMinimize, !awaitingWindowControl {
            unminimizeOK = releaseOwnedMinimize()
        } else if event == .detachedFromEdge, usingSharedMinimize {
            unminimizeOK = false
        }
        return (positionOK, alphaOK, unminimizeOK)
    }

    func submitMinimize(_ minimized: Bool) -> Bool {
        services.control.requestMinimized(windowElement, minimized)
            || services.control.isMinimized(windowElement) == minimized
    }

    /// A false read immediately after reversing an unconfirmed hide can still
    /// predate both writes. Keep its dossier through the existing settle bound.
    func releaseOwnedMinimize() -> Bool {
        let submitted = services.control.requestMinimized(windowElement, false)
        if submitted, !unconfirmedOwnedMinimize, services.control.isMinimized(windowElement) == false {
            return true
        }
        // A rejection can also be a lost reply. Rebinding is not a reason to
        // submit another inverse. Observe this attempt once through settle.
        pendingMinimizeRelease = WindowWriteConfirmation(now: services.clock.uptime)
        return false
    }

    private func rehideMinimized(on display: DisplayGeometry, alreadyMinimized: Bool) -> Bool {
        guard let windowID, let screen = DisplayCatalog.screen(withID: display.id),
              let cgID = DisplayCatalog.displayID(for: screen) else { return false }
        seamSpaceAvailability = services.spaces.availability(for: cgID)
        // Preserve an existing system hide across unavailable Spaces; never
        // create a new one that cannot be restored from this display.
        if !alreadyMinimized {
            guard canBeginSeamReveal, services.control.canSetMinimized(windowElement) else { return false }
        }
        guard services.surface.setAlpha(windowID: windowID, alpha: 1) else { return false }
        usingSharedMinimize = true
        if !alreadyMinimized {
            lastOwnedMinimizeAt = services.clock.now
            unconfirmedOwnedMinimize = true
            guard submitMinimize(true) else { return false }
        }
        return true
    }

    /// Run by the existing 0.5s observation pass. No additional polling timer
    /// or repeated hide write is created while readback is settling.
    @discardableResult
    func reconcilePendingWindowWrites() -> Bool {
        switch confirmations.nextTick {
        case .interruptedHide:
            let ticket = confirmations.generation
            let minimized = services.control.isMinimized(windowElement)
            if confirmations.interruptedHideSettled(minimized: minimized, now: services.clock.uptime,
                                                     generation: ticket) {
                onControlReady?(self)
            }
            return true
        case .outerPark:
            confirmOuterPark()
            return true
        case .compensation:
            confirmCompensation()
            return true
        case .reveal:
            if confirmations.reveal?.recovery != nil { onControlReady?(self) }
            else { _ = confirmRevealPlacement() }
            return true
        case .minimizeRelease:
            let outcome = confirmations.observeMinimizeRelease(now: services.clock.uptime, minimized: {
                self.services.control.isMinimized(self.windowElement)
            })
            guard outcome != .pending else { return true }
            diagnose("session.minimize-release-confirmation", ["confirmed": outcome == .confirmedVisible,
                                                               "outcome": String(describing: outcome)])
            switch outcome {
            case .pending:
                return true
            case .confirmedVisible:
                unconfirmedOwnedMinimize = false
                usingSharedMinimize = false
                _ = reconcileIdleVisibilityDebt()
                if pendingScreenSetRecovery != nil { onControlReady?(self) }
                return true
            case .unreadable:
                // An AX timeout cannot silently abandon an idle minimize release.
                // Re-validate control so recovery converges once AX answers again.
                if pendingScreenSetRecovery != nil {
                    onControlReady?(self)
                } else {
                    markWindowControlUnavailable()
                }
                return true
            case .stillMinimized:
                // Keep ownership and rescue dossier without an unbounded inverse loop.
                if pendingScreenSetRecovery != nil { onControlReady?(self) }
                return true
            }
        case .seamReveal:
            if pendingSeamReveal?.forRecovery == true {
                onControlReady?(self)
            } else {
                _ = advancePendingSeamReveal()
            }
            return true
        case .minimize:
            confirmOwnedMinimize()
            return true
        case .presentation:
            onControlReady?(self)
            return true
        case nil:
            return false
        }
    }

    /// The old reveal is cancelled. This independent, bounded observation owns
    /// its inverse. No notification may perform a second placement in the gap.
    private func confirmCompensation() {
        guard let pending = confirmations.compensation else { return }
        guard let confirmation = pending.confirmation else {
            guard !environmentGate.state.blocksUserGeometry, !awaitingWindowControl else { return }
            guard let windowID, services.surface.belongsToProcess(windowID: windowID, pid: pid) else {
                markWindowControlUnavailable()
                return
            }
            if !seamTransport.compensate(self) { shutdown(event: .visibleFallback) }
            return
        }
        let generation = confirmations.generation
        let minimized = services.control.isMinimized(windowElement)
        guard generation == confirmations.generation else { return }
        let settled = confirmation.hasSettled(now: services.clock.uptime)
        if minimized == true && (pending.sawDeminimize || settled) {
            confirmations.compensation = nil
            unconfirmedOwnedMinimize = false
            let request = presentationRequests.complete()
            let revision = presentationRequests.revision
            diagnose("session.compensation-confirmed")
            if let request {
                runPendingPresentation(request, revision: revision)
            } else if pendingScreenSetRecovery != nil && recoveryEpochActive {
                onControlReady?(self)
            }
            return
        }
        guard settled else {
            if minimized == false && !pending.sawDeminimize { confirmations.compensation?.sawDeminimize = true }
            return
        }
        confirmations.compensation = nil
        if minimized == false, presentationRequests.pending?.source == .system {
            // The system has already revealed the exact thumbnail. No migration
            // or activation of an already visible window is warranted.
            unconfirmedOwnedMinimize = false
            let request = presentationRequests.complete()
            runPendingPresentation(request, revision: presentationRequests.revision)
            return
        }
        diagnose("session.compensation-expired")
        if let slot = screenSetSlot, pendingScreenSetRecovery == nil {
            retainRecoveryIntent(ScreenSetRecoveryIntent(placement: slot,
                expanded: desiredPresentationIsExpanded, frame: restoreFrame, displayFrame: rescueDisplayFrame))
        }
        markWindowControlUnavailable()
    }

    @discardableResult
    func awaitRevealPlacement(_ route: ConfirmationDriver.RevealRoute, next: StashSessionPhase,
                              frame: CGRect, fromDock: Bool, operation: UInt,
                              recovery: ConfirmationDriver.SeamRecovery? = nil) -> ScreenSetApplicationResult {
        guard presentationRequests.owns(operation: operation) else { return .failed }
        guard let edge, let home = DisplayCatalog.adjacencyGeometries().first(where: { $0.id == displayID }) else {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        confirmations.reveal = .init(confirmation: WindowWriteConfirmation(now: services.clock.uptime),
            operation: operation, route: route, display: home, edge: edge, frame: frame, next: next, fromDock: fromDock,
            recovery: recovery)
        return confirmRevealPlacement()
    }

    /// An AX acknowledgement may precede the application moving its window.
    /// Never submit a second position write while collecting readback.
    @discardableResult
    private func confirmRevealPlacement() -> ScreenSetApplicationResult {
        guard let pending = confirmations.reveal, presentationRequests.owns(operation: pending.operation) else {
            confirmations.reveal = nil
            return .failed
        }
        let displays = DisplayCatalog.adjacencyGeometries()
        guard let windowID, let home = displays.first(where: { $0.id == displayID }),
              home.id == pending.display.id, home.frame == pending.display.frame else {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        let generation = confirmations.generation
        let actual = services.control.frame(of: windowElement)
        let minimized = services.control.isMinimized(windowElement)
        services.surface.invalidateRecoverySnapshot()
        let surface = services.surface.recoverySurface(windowID: windowID, pid: pid)
        let alpha = surface?.alpha
        let matches = surface != nil && WindowRecoveryPolicy.presentationAgrees(
            phase: pending.next, presentation: pending.recovery?.presentation ?? presentation ?? .slideOffscreen,
            expectedFrame: pending.frame, actualFrame: actual, surfaceFrame: surface?.frame,
            minimized: minimized, alpha: alpha,
            displayFrame: home.frame, edge: pending.edge, otherDisplayFrames: displays.filter { $0.id != home.id }.map(\.frame))
        let result = pending.confirmation.observe(matches: matches, now: services.clock.uptime)
        var destinationOK = true
        if case let .seam(display, space) = pending.route {
            destinationOK = services.spaces.confirmsDestination(windowID: windowID, displayID: display, targetSpaceID: space)
        }
        guard confirmations.generation == generation, presentationRequests.owns(operation: pending.operation) else {
            return .failed
        }
        diagnose("session.reveal-readback", ["matches": matches, "destinationOK": destinationOK,
            "confirmation": String(describing: result), "alpha": alpha.map { Double($0) } ?? -1])
        if destinationOK && result == .waiting { return .waitingForControl }
        if surface == nil, !services.surface.belongsToProcess(windowID: windowID, pid: pid) {
            markWindowControlUnavailable()
            return .waitingForControl
        }
        confirmations.reveal = nil
        guard destinationOK, result == .confirmed, let actual else {
            switch pending.route {
            case .seam:
                let details = [
                    "destinationOK": destinationOK ? "true" : "false",
                    "confirmation": String(describing: result),
                    "observedAlpha": alpha.map { String(format: "%.2f", Double($0)) } ?? "n/a",
                    "minimized": minimized.map { $0 ? "true" : "false" } ?? "unknown",
                    "frameReadable": actual != nil ? "true" : "false",
                    "surfaceFrameReadable": surface?.frame != nil ? "true" : "false"
                ]
                if pending.recovery != nil {
                    diagnose("session.seam-frame-rejected", details)
                    StashDiagnostics.recordFailure(category: .seamRevealFailed, event: "session.seam-frame-rejected",
                        reason: "recoveryPlacementFailed", appBundleID: bundleID, details: details)
                    return endFailedSeamRecovery(keptMinimized: seamTransport.compensate(self))
                }
                failSharedRevealAfterDeminimize(stage: "revealPlacementFailed", details: details)
            case .system:
                shutdown(event: .visibleFallback)
            case .outer:
                failOuterReveal()
            }
            return .failed
        }
        usingSharedMinimize = false
        restoringShared = false
        if let recovery = pending.recovery {
            let request = presentationRequests.complete()
            let revision = presentationRequests.revision
            phase = pending.next
            busy = false
            presentation = recovery.presentation
            isPinned = recovery.pinned && request?.source != .shortcut
            if isExpanded {
                restoreFrame = actual
                lockedWidth = actual.width
            }
            finishScreenSetRepair()
            deferPendingPresentation(request, revision: revision)
            return .succeeded
        }
        restoreFrame = actual
        lockedWidth = actual.width
        let activate: Bool
        if case .system = pending.route { activate = false } else { activate = true }
        finishExpand(next: pending.next, frame: actual, fromDock: pending.fromDock, activatesApp: activate)
        return .succeeded
    }

    func confirmOwnedMinimize() {
        guard let pending = pendingMinimize else { return }
        let generation = confirmations.generation
        let observed = services.control.isMinimized(windowElement)
        guard let result = confirmations.observeMinimize(minimized: observed, now: services.clock.uptime,
                                                        generation: generation) else { return }
        diagnose("session.minimize-confirmation", ["result": String(describing: result),
            "observed": observed.map { $0 as Any } ?? "unknown"])
        switch result {
        case .waiting:
            break
        case .confirmed:
            pendingMinimize = nil
            unconfirmedOwnedMinimize = false
            finishCollapse(next: pending.next, frame: pending.frame, merged: pending.merged)
        case .expired:
            StashDiagnostics.recordFailure(
                category: .recoveryFailed,
                event: "session.minimize-confirmation-expired",
                reason: "ownedMinimizeExpired",
                appBundleID: bundleID,
                details: [
                    "observed": observed.map { $0 ? "true" : "false" } ?? "unknown"
                ]
            )
            pendingMinimize = nil
            // Do not convert an unconfirmed owned hide into an ordinary idle
            // window. Existing control validation/recovery retains its rescue.
            if let slot = screenSetSlot {
                retainRecoveryIntent(ScreenSetRecoveryIntent(placement: slot,
                                                              expanded: desiredPresentationIsExpanded,
                                                              frame: pending.frame,
                                                              displayFrame: rescueDisplayFrame))
            }
            markWindowControlUnavailable()
        }
    }
}
