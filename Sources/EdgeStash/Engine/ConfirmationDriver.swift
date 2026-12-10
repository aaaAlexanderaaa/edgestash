import AppKit
import ApplicationServices
import EdgeStashLogic

/// One polling pass advances one outstanding semantic write. The requesting
/// session owns phase transitions; the driver owns the bounded readback.
final class ConfirmationDriver {
    typealias Minimize = (confirmation: WindowWriteConfirmation, next: StashSessionPhase, frame: CGRect, merged: Bool)
    typealias Presentation = (confirmation: WindowWriteConfirmation, phase: StashSessionPhase,
                              presentation: StashCollapsePresentation, frame: CGRect, displayFrame: CGRect, edge: DisplayEdge)
    typealias SeamReveal = (confirmation: WindowWriteConfirmation, windowID: UInt32,
                            displayID: CGDirectDisplayID, spaceID: UInt64, frame: CGRect,
                            displayFrame: CGRect, edge: DisplayEdge, alpha: Float,
                            next: StashSessionPhase, fromDock: Bool, operation: UInt,
                            forRecovery: Bool, recoveryNext: StashCollapsePresentation?, recoveryPinned: Bool)

    enum Tick { case minimizeRelease, seamReveal, minimize, presentation }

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
        if minimizeConfirmation != nil { minimizeConfirmation = nil }
        if presentationConfirmation != nil { presentationConfirmation = nil }
        if seamRevealConfirmation != nil { seamRevealConfirmation = nil }
        if minimizeReleaseConfirmation != nil { minimizeReleaseConfirmation = nil }
    }

    var nextTick: Tick? {
        if minimizeReleaseConfirmation != nil { return .minimizeRelease }
        if seamRevealConfirmation != nil { return .seamReveal }
        if minimizeConfirmation != nil { return .minimize }
        if presentationConfirmation != nil { return .presentation }
        return nil
    }

    func observeMinimize(minimized: Bool?, now: TimeInterval, generation: UInt) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation else { return nil }
        return minimizeConfirmation?.confirmation.observe(matches: minimized == true, now: now)
    }

    func observePresentation(frame: CGRect?, minimized: Bool?, alpha: Float?, now: TimeInterval,
                             generation: UInt) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation, let pending = presentationConfirmation else { return nil }
        let matches = WindowRecoveryPolicy.presentationMatches(
            phase: pending.phase, presentation: pending.presentation, expectedFrame: pending.frame,
            actualFrame: frame, minimized: minimized, alpha: alpha, displayFrame: pending.displayFrame, edge: pending.edge
        )
        return pending.confirmation.observe(matches: matches, now: now)
    }

    func observeSeamReveal(minimized: Bool?, now: TimeInterval, generation: UInt) -> WindowWriteConfirmation.Result? {
        guard self.generation == generation else { return nil }
        return seamRevealConfirmation?.confirmation.observe(matches: minimized == false, now: now)
    }

    // A false read may predate both the original hide and its inverse.
    // Do not sample or clear the release until the full settle bound.
    func observeMinimizeRelease(now: TimeInterval, minimized: () -> Bool?) -> Bool? {
        guard minimizeReleaseConfirmation?.hasSettled(now: now) == true else { return nil }
        let ticket = generation
        let released = minimized() == false
        guard ticket == generation else { return nil }
        minimizeReleaseConfirmation = nil
        return released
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
        if pendingSeamReveal?.forRecovery == true {
            return advancePendingSeamReveal()
        }
        if pendingPresentation != nil {
            return confirmScreenSetPresentation(readWindows: readWindows)
        }
        let minimized = self.services.control.boolResult(windowElement, kAXMinimizedAttribute as String)
        guard let isMinimized = minimized.value else {
            markWindowControlUnavailable()
            return .waitingForControl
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
        let computedNext = StashSessionPolicy.collapsePresentation(at: edge, of: display, windowFrame: rebased, in: displays)
        let next = WindowRecoveryPolicy.effectiveCollapsedPresentation(
            computed: computedNext, expanded: isExpanded,
            currentlyMinimized: isMinimized, ownsMinimize: usingSharedMinimize
        )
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
        let matches = WindowRecoveryPolicy.presentationMatches(
            phase: phase, presentation: next, expectedFrame: isExpanded ? rebased : hidden,
            actualFrame: frameRead.value, minimized: isMinimized, alpha: surface?.alpha,
            displayFrame: display.frame, edge: edge, requiresZeroAlphaReadback: true
        )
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
                if let intent { retainRecoveryIntent(intent) }
                recoveryEpochActive = false
                refreshPinControl()
                return .waitingForPersistence
            }
            finishScreenSetRepair()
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
            if needsSpaceTransaction, let intent = recoveryIntent {
                holdMinimizedRecovery(intent, availability: .unavailable, waiting: false)
                return .blockedSpace
            }
            return .failed
        }
        if needsSpaceTransaction { return repairMinimizedSession(on: display, frame: rebased, next: next) }
        if isExpanded {
            if isMinimized {
                usingSharedMinimize = true
                guard submitMinimize(false) else { return .failed }
            }
            if let windowID, !self.services.surface.setAlpha(windowID: windowID, alpha: 1) { return .failed }
            usingSharedMinimize = false
            guard self.services.control.setFrame(windowElement, rebased) else { return .failed }
        } else {
            guard rehideCollapsed(on: display, next: next) else { return .failed }
            phase = .collapsed
        }
        presentation = next
        presentationRequests.begin(StashPresentationRequest(expanded: isExpanded, source: .recovery))
        busy = true
        pendingPresentation = (WindowWriteConfirmation(now: self.services.clock.uptime),
                               phase, next, isExpanded ? rebased : hidden, display.frame, edge)
        self.services.surface.invalidateRecoverySnapshot()
        return confirmScreenSetPresentation(readWindows: readWindows)
    }

    func confirmScreenSetPresentation(readWindows: () -> [StashRecoverySurface]?) -> ScreenSetApplicationResult {
        guard let pending = pendingPresentation else { return .failed }
        let generation = confirmations.generation
        let observedMinimized = self.services.control.isMinimized(windowElement)
        let observedFrame = self.services.control.frame(of: windowElement)
        let observedSurface = readWindows()?.first { $0.windowID == windowID && $0.pid == pid }
        guard let result = confirmations.observePresentation(
            frame: observedFrame, minimized: observedMinimized, alpha: observedSurface?.alpha,
            now: services.clock.uptime, generation: generation
        ) else { return .waitingForControl }
        let confirmed = result == .confirmed
        diagnose("session.recovery-readback", ["confirmed": confirmed, "minimized": observedMinimized.map { $0 as Any } ?? "unknown",
            "alpha": observedSurface?.alpha.map { Double($0) } ?? -1, "confirmation": String(describing: result),
            "visibleOverlap": observedFrame.map { Double(WindowRecoveryPolicy.visibleOverlapWidth(of: $0, on: pending.displayFrame)) } ?? -1,
            "expectedFrame": [Double(pending.frame.minX), Double(pending.frame.minY), Double(pending.frame.width), Double(pending.frame.height)],
            "observedFrame": observedFrame.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? []])
        switch result {
        case .waiting: return .waitingForControl
        case .expired:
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
            lastSiblingInteractionAt = nil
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
           pendingPresentation != nil || pendingSeamReveal?.forRecovery == true {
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

    func cancelPendingPlacement() {
        recoverySpacePreparation.cancel()
        cancelPresentationConfirmation()
        if pendingSeamReveal?.forRecovery == true {
            pendingSeamReveal = nil
            restoringShared = false
            busy = false
        }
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
            if usingSharedMinimize {
                // An earlier accepted minimize can still be queued in the
                // target app. Always submit the inverse, even on a false read.
                unminimizeOK = releaseOwnedMinimize()
            }
            if let exitDesktop {
                // An expanded window can have a just-dragged frame before AX
                // posts its change. Leave a usable live window exactly as it is.
                let keepLiveFrame = !isFallback && settledExpanded
                    && self.services.control.frame(of: windowElement).map(exitDesktop.contains) == true
                if !keepLiveFrame {
                    let key = windowID.map { ScreenSetWindowKey(windowNumber: $0, bundleID: bundleID) }
                    let landing = restoreFrame.flatMap { exitDesktop.exitFrame($0, key: key, displayID: displayID, edge: edge) }
                    if let landing {
                        // A rejected write to a usable landing keeps the dossier
                        // but consumes this automatic fallback attempt.
                        if isFallback { pendingVisibleFallbackOrigin = nil }
                        positionOK = self.services.control.setFrame(windowElement, landing)
                    } else {
                        positionOK = false
                    }
                }
            } else if let restoreFrame {
                positionOK = self.services.control.setFrame(windowElement, restoreFrame)
            }
        }
        if SessionLifecyclePolicy.shouldRestoreAlpha(for: event), let windowID {
            alphaOK = self.services.surface.belongsToProcess(windowID: windowID, pid: pid)
                && self.services.surface.setAlpha(windowID: windowID, alpha: 1)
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
        guard submitMinimize(false) else { return false }
        if unconfirmedOwnedMinimize {
            pendingMinimizeRelease = WindowWriteConfirmation(now: self.services.clock.uptime)
            return false
        }
        return self.services.control.isMinimized(windowElement) == false
    }

    func rehideCollapsed(on display: DisplayGeometry, next: StashCollapsePresentation) -> Bool {
        guard let edge, let restoreFrame else { return false }
        switch next {
        case .systemMinimize:
            guard let screen = DisplayCatalog.screen(withID: display.id),
                  let cgID = DisplayCatalog.displayID(for: screen) else { return false }
            seamSpaceAvailability = self.services.spaces.availability(for: cgID)
            // Already minimized stashes may retain a disabled beacon while
            // Space information is unavailable. New seam hides require support.
            guard seamSpaceAvailability != .unavailable || usingSharedMinimize else { return false }
            usingSharedMinimize = true
            lastOwnedMinimizeAt = self.services.clock.now
            if self.services.control.isMinimized(windowElement) != true {
                unconfirmedOwnedMinimize = true
                guard submitMinimize(true) else { return false }
            }
            // A minimized window is anchored by displayID; its frame can be
            // written on the confirmed reveal path if AX rejects it while hidden.
            if let windowID, !self.services.surface.setAlpha(windowID: windowID, alpha: 1) { return false }
        case .slideOffscreen:
            let hidden = StashGeometryPolicy.visualHiddenOrigin(
                edge: edge, frame: restoreFrame, display: display.frame, lockedWidth: lockedWidth
            )
            // Hide before deminiaturizing so a topology conversion cannot flash
            // an ordinary window forward. No application activation is involved.
            let alphaSet = windowID.map {
                self.services.surface.setAlpha(windowID: $0, alpha: StashGeometryPolicy.hiddenWindowAlpha)
            } ?? false
            if self.services.control.isMinimized(windowElement) == true {
                guard submitMinimize(false) else { return false }
            }
            guard self.services.control.setFrame(windowElement, CGRect(origin: hidden, size: restoreFrame.size)) else { return false }
            if let observed = self.services.control.frame(of: windowElement),
               WindowRecoveryPolicy.visibleOverlapWidth(of: observed, on: display.frame) > 0.5,
               !alphaSet {
                return false
            }
            usingSharedMinimize = false
        }
        return true
    }

    /// Run by the existing 0.5s observation pass. No additional polling timer
    /// or repeated hide write is created while readback is settling.
    @discardableResult
    func reconcilePendingWindowWrites() -> Bool {
        switch confirmations.nextTick {
        case .minimizeRelease:
            guard let confirmed = confirmations.observeMinimizeRelease(now: services.clock.uptime, minimized: {
                self.services.control.isMinimized(self.windowElement)
            }) else { return true }
            diagnose("session.minimize-release-confirmation", ["confirmed": confirmed])
            // A timeout cannot erase visibility debt or start an unbounded
            // inverse-write loop. Failed release keeps its persisted dossier.
            guard confirmed else {
                if pendingScreenSetRecovery != nil { onControlReady?(self) }
                return true
            }
            unconfirmedOwnedMinimize = false
            if pendingScreenSetRecovery != nil {
                onControlReady?(self)
            } else {
                shutdown(event: .visibleFallback)
            }
            return true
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
