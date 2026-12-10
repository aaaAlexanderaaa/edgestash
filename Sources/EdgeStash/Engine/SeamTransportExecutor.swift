import AppKit
import ApplicationServices
import EdgeStashLogic

/// Owns the Space transaction; the session commits its phase only after a successful handoff.
final class SeamTransportExecutor {
    let spaces: SpaceTransportPort
    var seamSpaceAvailability: SeamSpaceAvailability = .unavailable
    var restoringShared = false
    var spaceRevealGeneration = 0
    var recoverySpacePreparation = SeamRecoveryPreparation()

    init(spaces: SpaceTransportPort) { self.spaces = spaces }

    func prepareRecovery(for session: StashSession, intent: ScreenSetRecoveryIntent,
                         windowID: UInt32, displayID: CGDirectDisplayID) -> SeamRecoveryPreparation.State {
        recoverySpacePreparation.select(intent.placement)
        let availability = spaces.availability(for: displayID)
        guard case let .ready(current) = availability else {
            recoverySpacePreparation.cancel()
            return .refused(availability)
        }
        switch recoverySpacePreparation.state {
        case .pending:
            session.holdMinimizedRecovery(intent, availability: .unavailable, waiting: true)
            return .pending
        case let .refused(reason):
            recoverySpacePreparation.cancel()
            return .refused(reason)
        case let .prepared(space):
            recoverySpacePreparation.cancel()
            return space == current ? .prepared(space) : .refused(.unavailable)
        case .idle:
            if spaces.confirmsDestination(windowID: windowID, displayID: displayID, targetSpaceID: current) {
                return .prepared(current)
            }
            let ticket = recoverySpacePreparation.begin(intent.placement)
            session.holdMinimizedRecovery(intent, availability: .unavailable, waiting: true)
            let lifecycle = session.lifecycleGeneration
            let generation = spaceRevealGeneration
            spaces.prepareMinimizedWindow(windowID: windowID, for: displayID) { [weak self, weak session] result in
                // Synchronous refusal must also let the coordinator register its wait first.
                session?.services.clock.asyncMain { [weak self, weak session] in
                    guard let self, let session, session.lifecycleGeneration == lifecycle,
                          self.spaceRevealGeneration == generation,
                          session.pendingScreenSetRecovery?.placement == intent.placement else { return }
                    let state: SeamRecoveryPreparation.State
                    switch result {
                    case let .success(space): state = .prepared(space)
                    case let .failure(error):
                        state = .refused(error == .disabledFullScreen ? .disabledFullScreen : .unavailable)
                    }
                    if self.recoverySpacePreparation.complete(ticket, target: intent.placement, result: state) {
                        session.onControlReady?(session)
                    }
                }
            }
            return .pending
        }
    }

    func prepareReveal(for session: StashSession, windowID: UInt32, displayID: CGDirectDisplayID,
                       operation: UInt,
                       completion: @escaping (Result<UInt64, DisplaySpacePreparationError>) -> Void) {
        restoringShared = true
        spaceRevealGeneration += 1
        let reveal = spaceRevealGeneration
        let lifecycle = session.lifecycleGeneration
        spaces.prepareMinimizedWindow(windowID: windowID, for: displayID) { [weak self, weak session] result in
            guard let self, let session, self.spaceRevealGeneration == reveal,
                  session.lifecycleGeneration == lifecycle, session.presentationRequests.owns(operation: operation),
                  session.phase == .collapsed, session.usingSharedMinimize else { return }
            completion(result)
        }
    }

    @discardableResult
    func compensate(_ session: StashSession) -> Bool {
        session.lastOwnedMinimizeAt = session.services.clock.now
        session.unconfirmedOwnedMinimize = true
        return session.submitMinimize(true)
    }

    func commit(_ session: StashSession, windowID: UInt32, displayID: CGDirectDisplayID,
                spaceID: UInt64, frame: CGRect, displayFrame: CGRect, edge: DisplayEdge,
                alpha: Float = 1) -> SeamRevealCommit.AsyncStartResult {
        SeamRevealCommit.begin(
            confirmsDestination: { self.spaces.confirmsDestination(windowID: windowID, displayID: displayID, targetSpaceID: spaceID) },
            restoreOpacity: { session.services.surface.setAlpha(windowID: windowID, alpha: alpha) },
            deminimize: { session.submitMinimize(false) },
            isDeminimized: { session.services.control.isMinimized(session.windowElement) == false },
            placeFrame: { session.placeSeamFrame(frame, on: displayFrame, edge: edge, alpha: alpha) },
            reminimize: { self.compensate(session) },
            onFailure: { session.diagnose("session.seam-commit-failed", ["stage": $0.rawValue,
                "targetSpace": spaceID, "targetDisplay": displayID]) }
        )
    }

    func finish(_ session: StashSession, windowID: UInt32, displayID: CGDirectDisplayID,
                spaceID: UInt64, frame: CGRect, displayFrame: CGRect, edge: DisplayEdge,
                alpha: Float) -> SeamRevealCommitResult {
        SeamRevealCommit.finishAfterDeminimize(
            confirmsDestination: { self.spaces.confirmsDestination(windowID: windowID, displayID: displayID, targetSpaceID: spaceID) },
            placeFrame: { session.placeSeamFrame(frame, on: displayFrame, edge: edge, alpha: alpha) },
            reminimize: { self.compensate(session) },
            onFailure: { session.diagnose("session.seam-commit-failed", ["stage": $0.rawValue,
                "targetSpace": spaceID, "targetDisplay": displayID]) }
        )
    }
}

extension StashSession {
    var seamSpaceAvailability: SeamSpaceAvailability {
        get { seamTransport.seamSpaceAvailability }
        set { seamTransport.seamSpaceAvailability = newValue }
    }
    var restoringShared: Bool {
        get { seamTransport.restoringShared }
        set { seamTransport.restoringShared = newValue }
    }
    var spaceRevealGeneration: Int {
        get { seamTransport.spaceRevealGeneration }
        set { seamTransport.spaceRevealGeneration = newValue }
    }
    var recoverySpacePreparation: SeamRecoveryPreparation {
        get { seamTransport.recoverySpacePreparation }
        set { seamTransport.recoverySpacePreparation = newValue }
    }
    var canBeginSeamReveal: Bool {
        SpaceChangePolicy.shouldBeginSeamDwell(availability: seamSpaceAvailability)
    }
    var needsSeamApproach: Bool {
        isCollapsed && presentation == .systemMinimize && !awaitingWindowControl && !recoveryEpochActive
    }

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

    func holdMinimizedRecovery(_ intent: ScreenSetRecoveryIntent,
                                       availability: SeamSpaceAvailability, waiting: Bool) {
        pendingScreenSetRecovery = intent
        needsScreenSetRepair = true
        recoveryEpochActive = waiting
        phase = .collapsed
        presentation = .systemMinimize
        usingSharedMinimize = true
        isPinned = false
        seamSpaceAvailability = availability
        pinWindow.conceal()
        if let restoreFrame { showMarker(windowQuartz: restoreFrame) }
        notifyChanged()
    }

    /// Migration remains asynchronous and minimized. The existing retry owner
    /// resumes the same budget after preparation; no placement is attempted on
    /// an unconfirmed Space, and refusal never scatters an unminimized window.
    func repairMinimizedSession(on display: DisplayGeometry, frame: CGRect,
                                    next: StashCollapsePresentation) -> ScreenSetApplicationResult {
        guard let intent = recoveryIntent, let windowID,
              let screen = DisplayCatalog.screen(withID: display.id),
              let cgID = DisplayCatalog.displayID(for: screen) else { return .failed }
        let target: UInt64
        switch seamTransport.prepareRecovery(for: self, intent: intent, windowID: windowID, displayID: cgID) {
        case let .prepared(space):
            target = space
        case .pending:
            return .waitingForControl
        case let .refused(reason):
            holdMinimizedRecovery(intent, availability: reason, waiting: false)
            return .blockedSpace
        case .idle:
            return .failed
        }
        usingSharedMinimize = true
        let revealEdge = edge ?? .left
        let destination = intent.expanded ? frame : CGRect(
            origin: StashGeometryPolicy.visualHiddenOrigin(edge: revealEdge, frame: frame,
                display: display.frame, lockedWidth: frame.width), size: frame.size)
        let targetAlpha: Float = intent.expanded ? 1 : 0
        let result = seamTransport.commit(self, windowID: windowID, displayID: cgID, spaceID: target,
                                     frame: destination, displayFrame: display.frame,
                                     edge: revealEdge, alpha: targetAlpha)
        switch result {
        case .succeeded:
            phase = intent.expanded ? .expanded : .collapsed
            isPinned = intent.pinned
            usingSharedMinimize = false
            presentation = next
            if intent.expanded, let observed = self.services.control.frame(of: windowElement),
               WindowRecoveryPolicy.isUsableFrame(observed) {
                restoreFrame = observed
                lockedWidth = observed.width
            }
            finishScreenSetRepair()
            return .succeeded
        case .waitingDeminimize:
            restoringShared = true
            busy = true
            pendingSeamReveal = (
                WindowWriteConfirmation(now: self.services.clock.uptime),
                windowID, cgID, target, destination, display.frame, revealEdge, targetAlpha,
                intent.expanded ? .expanded : .collapsed, false, presentationRequests.operation,
                true, next, intent.pinned
            )
            return .waitingForControl
        case .keptMinimized:
            holdMinimizedRecovery(intent, availability: .unavailable, waiting: false)
            return .blockedSpace
        case .releaseRequired:
            return .failed
        }
    }

    fileprivate func placeSeamFrame(_ frame: CGRect, on displayFrame: CGRect,
                                edge: DisplayEdge, alpha: Float) -> Bool {
        let written = self.services.control.setFrame(windowElement, frame)
        let minimized = self.services.control.isMinimized(windowElement)
        let observed = self.services.control.frame(of: windowElement)
        let frameOK: Bool
        if let observed {
            if alpha >= 0.99 {
                frameOK = WindowRecoveryPolicy.expandedFrameMatches(
                    observed, expected: frame, on: displayFrame, edge: edge
                )
            } else {
                frameOK = WindowRecoveryPolicy.framesMatch(observed, frame)
                    || StashGeometryPolicy.parkedEdge(of: observed, in: displayFrame) == edge
            }
        } else {
            frameOK = false
        }
        let confirmed = written && minimized == false && frameOK
        if !confirmed {
            diagnose("session.seam-frame-rejected", [
                "written": written, "minimized": minimized.map { $0 as Any } ?? "unknown",
                "expectedFrame": [Double(frame.minX), Double(frame.minY), Double(frame.width), Double(frame.height)],
                "observedFrame": observed.map { [Double($0.minX), Double($0.minY), Double($0.width), Double($0.height)] } ?? []
            ])
        }
        return confirmed
    }

    @discardableResult
    func advancePendingSeamReveal() -> ScreenSetApplicationResult {
        guard let pending = pendingSeamReveal else { return .failed }
        if !pending.forRecovery, !presentationRequests.owns(operation: pending.operation) {
            pendingSeamReveal = nil
            return .failed
        }
        let generation = confirmations.generation
        let observed = services.control.isMinimized(windowElement)
        guard let result = confirmations.observeSeamReveal(minimized: observed, now: services.clock.uptime,
                                                           generation: generation) else { return .waitingForControl }
        diagnose("session.seam-deminimize-confirmation", [
            "result": String(describing: result),
            "observed": observed.map { $0 as Any } ?? "unknown",
            "forRecovery": pending.forRecovery
        ])
        switch result {
        case .waiting:
            return .waitingForControl
        case .expired:
            pendingSeamReveal = nil
            let compensated = seamTransport.compensate(self)
            if pending.forRecovery {
                restoringShared = false
                busy = false
                if compensated, let intent = recoveryIntent {
                    holdMinimizedRecovery(intent, availability: .unavailable, waiting: false)
                    return .blockedSpace
                }
                return .failed
            }
            if compensated {
                usingSharedMinimize = true
                failSharedReveal(availability: .unavailable)
            } else {
                shutdown(event: .visibleFallback)
            }
            return .failed
        case .confirmed:
            pendingSeamReveal = nil
            let commit = seamTransport.finish(self, windowID: pending.windowID, displayID: pending.displayID,
                                              spaceID: pending.spaceID, frame: pending.frame,
                                              displayFrame: pending.displayFrame, edge: pending.edge, alpha: pending.alpha)
            if pending.forRecovery {
                switch commit {
                case .succeeded:
                    phase = pending.next
                    isPinned = pending.recoveryPinned
                    usingSharedMinimize = false
                    restoringShared = false
                    busy = false
                    if let nextPresentation = pending.recoveryNext { presentation = nextPresentation }
                    if pending.next == .expanded, let observedFrame = self.services.control.frame(of: windowElement),
                       WindowRecoveryPolicy.isUsableFrame(observedFrame) {
                        restoreFrame = observedFrame
                        lockedWidth = observedFrame.width
                    }
                    finishScreenSetRepair()
                    return .succeeded
                case .keptMinimized:
                    restoringShared = false
                    busy = false
                    if let intent = recoveryIntent {
                        holdMinimizedRecovery(intent, availability: .unavailable, waiting: false)
                    }
                    return .blockedSpace
                case .releaseRequired:
                    restoringShared = false
                    busy = false
                    return .failed
                }
            }
            switch commit {
            case .succeeded:
                usingSharedMinimize = false
                restoringShared = false
                let finalFrame = self.services.control.frame(of: windowElement) ?? pending.frame
                if pending.next == .expanded, WindowRecoveryPolicy.isUsableFrame(finalFrame) {
                    restoreFrame = finalFrame
                    lockedWidth = finalFrame.width
                }
                finishExpand(next: pending.next, frame: finalFrame, fromDock: pending.fromDock)
                return .succeeded
            case .keptMinimized:
                usingSharedMinimize = true
                failSharedReveal(availability: .unavailable)
                return .blockedSpace
            case .releaseRequired:
                shutdown(event: .visibleFallback)
                return .failed
            }
        }
    }

    func beginSeamCollapse(next: StashSessionPhase, frame: CGRect, expanded: CGRect,
                           display: DisplayGeometry, edge: DisplayEdge, merged: Bool) -> Bool {
        guard self.services.control.canSetMinimized(windowElement) else { return false }
        let priorFrame = self.services.control.frame(of: windowElement) ?? frame
        if !services.control.setFrame(windowElement, expanded) {
            guard let actual = services.control.frame(of: windowElement) else { return false }
            if !WindowRecoveryPolicy.expandedFrameMatches(actual, expected: expanded, on: display.frame, edge: edge) {
                if !WindowRecoveryPolicy.framesMatch(actual, priorFrame) {
                    _ = services.control.setFrame(windowElement, priorFrame)
                }
                return false
            }
        }
        usingSharedMinimize = true
        restoringShared = false
        lastOwnedMinimizeAt = self.services.clock.now
        guard submitMinimize(true) else {
            // A failed acknowledgement can still have minimized the window;
            // keep the rescue record and ownership until a fresh read
            // confirms visibility.
            unconfirmedOwnedMinimize = true
            markWindowControlUnavailable()
            return false
        }
        unconfirmedOwnedMinimize = true
        pendingMinimize = (WindowWriteConfirmation(now: self.services.clock.uptime), next, expanded, merged)
        busy = true
        confirmOwnedMinimize()
        return true
    }

    func prepareAndExpandSharedMinimize(
        next: StashSessionPhase,
        restoreFrame: CGRect,
        fromDock: Bool
    ) -> Bool {
        // A system-owned Dock thumbnail may already have deminimized and
        // switched Spaces before EdgeStash receives the AX notification. Do
        // not move a now-visible foreign window; adopt the system result.
        let minimized = self.services.control.isMinimized(windowElement)
        if minimized == false {
            usingSharedMinimize = false
            restoringShared = true
            guard self.services.control.setFrame(windowElement, restoreFrame) else {
                failSharedRevealAfterDeminimize()
                return false
            }
            restoringShared = false
            finishExpand(next: next, frame: restoreFrame, fromDock: false, activatesApp: false)
            return true
        }
        guard minimized == true else {
            markWindowControlUnavailable()
            return false
        }

        guard let windowID,
              let displayID,
              let screen = DisplayCatalog.screen(withID: displayID),
              let cgDisplayID = DisplayCatalog.displayID(for: screen) else {
            failSharedReveal(availability: .unavailable)
            return false
        }

        seamSpaceAvailability = seamTransport.spaces.availability(for: cgDisplayID)
        guard canBeginSeamReveal else {
            failSharedReveal(availability: seamSpaceAvailability)
            return false
        }

        let operation = presentationRequests.operation
        let displayFrame = DisplayCatalog.adjacencyGeometries()
            .first(where: { $0.id == displayID })?.frame
            ?? rescueDisplayFrame
            ?? restoreFrame
        let revealEdge = edge ?? .left
        seamTransport.prepareReveal(for: self, windowID: windowID, displayID: cgDisplayID, operation: operation) { [weak self] result in
            guard let self else { return }
            switch result {
            case let .success(targetSpaceID):
                if fromDock { self.focusReturn.rememberPreviousApp() }
                switch self.seamTransport.commit(self, windowID: windowID, displayID: cgDisplayID,
                                             spaceID: targetSpaceID, frame: restoreFrame,
                                             displayFrame: displayFrame, edge: revealEdge) {
                case .succeeded:
                    self.usingSharedMinimize = false
                    self.restoringShared = false
                    let finalFrame = self.services.control.frame(of: self.windowElement) ?? restoreFrame
                    if WindowRecoveryPolicy.isUsableFrame(finalFrame) {
                        self.restoreFrame = finalFrame
                        self.lockedWidth = finalFrame.width
                    }
                    self.finishExpand(next: next, frame: finalFrame, fromDock: fromDock)
                case .waitingDeminimize:
                    self.pendingSeamReveal = (
                        WindowWriteConfirmation(now: self.services.clock.uptime),
                        windowID, cgDisplayID, targetSpaceID, restoreFrame,
                        displayFrame, revealEdge, 1, next, fromDock, operation,
                        false, nil, false
                    )
                case .keptMinimized:
                    self.usingSharedMinimize = true
                    self.failSharedReveal(availability: .unavailable)
                case .releaseRequired:
                    self.shutdown(event: .visibleFallback)
                }
            case let .failure(error):
                self.diagnose("session.seam-prepare-failed", ["reason": String(describing: error)])
                let availability: SeamSpaceAvailability = error == .disabledFullScreen
                    ? .disabledFullScreen
                    : .unavailable
                self.failSharedReveal(availability: availability)
            }
        }
        return true
    }

    func cancelPendingSpaceReveal() {
        let hadPendingDeminimize = pendingSeamReveal != nil
        pendingSeamReveal = nil
        if recoverySpacePreparation.state == .pending { onControlReady?(self) }
        recoverySpacePreparation.cancel()
        focusReturn.cancel()
        if restoringShared {
            presentationRequests.cancel()
        } else {
            // An outer-edge slide keeps its existing completion, but input
            // retained on the old Space must not start another transition.
            presentationRequests.discardPending()
        }
        spaceRevealGeneration += 1
        let action = SpaceChangePolicy.pendingSeamRevealCancellation(
            phase: phase,
            revealInFlight: restoringShared,
            observedMinimized: self.services.control.isMinimized(windowElement)
        )
        switch action {
        case .none:
            return
        case .clearTransaction:
            if phase == .collapsed {
                usingSharedMinimize = true
                if hadPendingDeminimize {
                    seamTransport.compensate(self)
                }
            }
            restoringShared = false
            busy = false
        case .restoreCollapsedMinimizeThenClear:
            // Keep revealInFlight true while issuing the compensating AX write
            // so its asynchronous deminiaturized notification cannot be
            // mistaken for a system-owned Dock reveal.
            usingSharedMinimize = true
            let reminimized = seamTransport.compensate(self)
            restoringShared = false
            busy = false
            guard reminimized else {
                // AX refused the only truthful collapsed presentation. Leave
                // through the visibility-restoring release path; it keeps the
                // rescue dossier if AX also refuses to make the window visible.
                shutdown(event: .visibleFallback)
                return
            }
        }
    }

    private func failSharedRevealAfterDeminimize() {
        cancelPendingSpaceReveal()
        // Cancellation can release the session when re-minimize itself fails.
        // Never recreate a collapsed marker after that visibility fallback.
        guard phase == .collapsed else { return }
        failSharedReveal(availability: .unavailable)
    }

    /// An expanded seam window was minimized outside the collapse() write.
    /// Minimize is the hide, so keep the session and restore the beacon.
    func adoptSeamRecollapse() {
        guard presentation == .systemMinimize else { return }
        guard let next = StashSessionPolicy.phase(after: .collapse, from: phase),
              let frame = restoreFrame else {
            return
        }
        focusReturn.beginOperation()
        presentationRequests.cancel()
        usingSharedMinimize = true
        lastOwnedMinimizeAt = self.services.clock.now
        restoringShared = false
        hoverDelayTimer?.invalidate()
        hoverDelayTimer = nil
        leaveTimer?.invalidate()
        leaveTimer = nil
        finishCollapse(next: next, frame: frame, merged: false)
    }

    func refreshSeamSpaceAvailability(
        read: ((CGDirectDisplayID) -> SeamSpaceAvailability)? = nil
    ) {
        guard presentation == .systemMinimize,
              let displayID,
              let screen = DisplayCatalog.screen(withID: displayID),
              let cgDisplayID = DisplayCatalog.displayID(for: screen) else {
            seamSpaceAvailability = .unavailable
            return
        }
        seamSpaceAvailability = (read ?? seamTransport.spaces.availability)(cgDisplayID)
    }

    private func failSharedReveal(availability: SeamSpaceAvailability) {
        diagnose("session.seam-reveal-failed", ["availability": String(describing: availability)])
        presentationRequests.cancel()
        seamSpaceAvailability = availability
        restoringShared = false
        busy = false
        cancelHoverReveal()
        if let restoreFrame { showMarker(windowQuartz: restoreFrame) }
        notifyChanged()
    }
}
