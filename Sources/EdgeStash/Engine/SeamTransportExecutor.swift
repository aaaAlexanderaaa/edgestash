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

    enum PreparedReveal {
        case destination(UInt64), systemRestore, refused(DisplaySpacePreparationError)
    }

    func prepareReveal(for session: StashSession, windowID: UInt32, displayID: CGDirectDisplayID,
                       operation: UInt, completion: @escaping (PreparedReveal) -> Void) {
        restoringShared = true
        spaceRevealGeneration += 1
        let reveal = spaceRevealGeneration
        let lifecycle = session.lifecycleGeneration
        let binding = session.windowBindingGeneration
        var synchronous = true
        defer { synchronous = false }
        spaces.prepareMinimizedWindow(windowID: windowID, for: displayID) { [weak self, weak session] result in
            guard let self, let session, self.spaceRevealGeneration == reveal,
                  session.lifecycleGeneration == lifecycle, session.presentationRequests.owns(operation: operation),
                  session.phase == .collapsed, session.usingSharedMinimize else { return }
            // A move may complete a second later. Space membership alone
            // cannot prove that a numeric id still belongs to our window.
            if !synchronous {
                guard session.windowBindingGeneration == binding, session.windowID == windowID,
                      session.services.surface.belongsToProcess(windowID: windowID, pid: session.pid),
                      let minimized = session.services.control.isMinimized(session.windowElement) else {
                    session.markWindowControlUnavailable()
                    return
                }
                // No restore has been submitted yet. A transition to visible
                // while the move was in flight therefore belongs to the system.
                if !minimized { completion(.systemRestore); return }
            }
            switch result {
            case let .success(space): completion(.destination(space))
            case let .failure(error): completion(.refused(error))
            }
        }
    }

    @discardableResult
    func compensate(_ session: StashSession) -> Bool {
        if session.confirmations.compensation?.confirmation != nil { return true }
        let sawVisible = session.services.control.isMinimized(session.windowElement) == false
        session.lastOwnedMinimizeAt = session.services.clock.now
        session.unconfirmedOwnedMinimize = true
        // A stale true may predate the outstanding restore. It cannot turn a
        // rejected inverse into a successful hide.
        let accepted = session.services.control.requestMinimized(session.windowElement, true)
        guard accepted || (sawVisible && session.services.control.isMinimized(session.windowElement) == true) else {
            return false
        }
        if session.confirmations.compensation == nil {
            session.presentationRequests.begin(StashPresentationRequest(expanded: false, source: .recovery))
        }
        session.confirmations.compensation = .init(
            confirmation: WindowWriteConfirmation(now: session.services.clock.uptime),
            sawDeminimize: sawVisible)
        session.diagnose("session.compensation-submitted", ["sawVisible": sawVisible])
        return true
    }

    private func recordFailure(_ stage: SeamRevealCommit.Failure, for session: StashSession,
                               displayID: CGDirectDisplayID, spaceID: UInt64) {
        session.diagnose("session.seam-commit-failed", ["stage": stage.rawValue,
            "targetSpace": spaceID, "targetDisplay": displayID])
        StashDiagnostics.recordFailure(
            category: .seamRevealFailed,
            event: "session.seam-commit-failed",
            reason: stage.rawValue,
            appBundleID: session.bundleID,
            details: ["targetSpace": "\(spaceID)", "targetDisplay": "\(displayID)"]
        )
    }

    private func submitFrame(_ session: StashSession, _ frame: CGRect) -> Bool {
        if session.services.control.setFrame(session.windowElement, frame) { return true }
        // A timeout can lose the acknowledgement after the move. An exact
        // readback still goes through the full placement and Space checks.
        guard let actual = session.services.control.frame(of: session.windowElement) else { return false }
        return WindowRecoveryPolicy.framesMatch(actual, frame)
    }

    func commit(_ session: StashSession, windowID: UInt32, displayID: CGDirectDisplayID,
                spaceID: UInt64, frame: CGRect, alpha: Float = 1) -> SeamRevealCommit.AsyncStartResult {
        SeamRevealCommit.begin(
            confirmsDestination: { self.spaces.confirmsDestination(windowID: windowID, displayID: displayID, targetSpaceID: spaceID) },
            restoreOpacity: { session.services.surface.setAlpha(windowID: windowID, alpha: alpha) },
            deminimize: { session.submitMinimize(false) },
            isDeminimized: { session.services.control.isMinimized(session.windowElement) == false },
            placeFrame: { self.submitFrame(session, frame) },
            reminimize: { self.compensate(session) },
            onFailure: { self.recordFailure($0, for: session, displayID: displayID, spaceID: spaceID) }
        )
    }

    func finish(_ session: StashSession, pending: ConfirmationDriver.SeamReveal) -> SeamRevealCommitResult {
        SeamRevealCommit.finishAfterDeminimize(
            confirmsDestination: { self.spaces.confirmsDestination(windowID: pending.windowID,
                displayID: pending.displayID, targetSpaceID: pending.spaceID) },
            placeFrame: { self.submitFrame(session, pending.frame) },
            reminimize: { self.compensate(session) },
            onFailure: { self.recordFailure($0, for: session, displayID: pending.displayID, spaceID: pending.spaceID) }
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
        isCollapsed && railKind == .seamBeacon && !awaitingWindowControl && !recoveryEpochActive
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

    /// A refused destination is not a failed desktop placement. Retain the
    /// original intent and let the coordinator apply its existing retry budget.
    func endFailedSeamRecovery(keptMinimized: Bool, availability: SeamSpaceAvailability = .unavailable)
        -> ScreenSetApplicationResult {
        restoringShared = false
        busy = false
        if confirmations.compensation == nil { presentationRequests.cancel() }
        guard keptMinimized, let intent = recoveryIntent else { return .failed }
        holdMinimizedRecovery(intent, availability: availability, waiting: false)
        return .blockedSpace
    }

    /// Migration, delayed deminimize and frame readback all belong to one
    /// operation. Re-entering after migration cannot erase newer named input.
    func repairMinimizedSession(on display: DisplayGeometry, frame: CGRect,
                                next: StashCollapsePresentation) -> ScreenSetApplicationResult {
        guard let intent = recoveryIntent, let windowID, let edge,
              let screen = DisplayCatalog.screen(withID: display.id),
              let cgID = DisplayCatalog.displayID(for: screen) else { return .failed }
        if presentationRequests.active?.source != .recovery {
            presentationRequests.begin(StashPresentationRequest(expanded: intent.expanded, source: .recovery))
        }
        busy = true
        let target: UInt64
        switch seamTransport.prepareRecovery(for: self, intent: intent, windowID: windowID, displayID: cgID) {
        case let .prepared(space):
            target = space
        case .pending:
            return .waitingForControl
        case let .refused(reason):
            return endFailedSeamRecovery(keptMinimized: true, availability: reason)
        case .idle:
            return endFailedSeamRecovery(keptMinimized: false)
        }
        usingSharedMinimize = true
        restoringShared = true
        let destination = intent.expanded ? frame : CGRect(
            origin: StashGeometryPolicy.visualHiddenOrigin(edge: edge, frame: frame,
                display: display.frame, lockedWidth: frame.width), size: frame.size)
        let recovery = ConfirmationDriver.SeamRecovery(presentation: next, pinned: intent.pinned)
        let phase: StashSessionPhase = intent.expanded ? .expanded : .collapsed
        let operation = presentationRequests.operation
        switch seamTransport.commit(self, windowID: windowID, displayID: cgID, spaceID: target,
                                    frame: destination, alpha: intent.expanded ? 1 : 0) {
        case .succeeded:
            return awaitRevealPlacement(.seam(cgID, target), next: phase, frame: destination,
                fromDock: false, operation: operation, recovery: recovery)
        case .waitingDeminimize:
            pendingSeamReveal = .init(confirmation: WindowWriteConfirmation(now: services.clock.uptime),
                windowID: windowID, displayID: cgID, spaceID: target, frame: destination,
                next: phase, fromDock: false, operation: operation, recovery: recovery)
            return .waitingForControl
        case .keptMinimized:
            return endFailedSeamRecovery(keptMinimized: true)
        case .releaseRequired:
            return endFailedSeamRecovery(keptMinimized: false)
        }
    }

    @discardableResult
    func advancePendingSeamReveal() -> ScreenSetApplicationResult {
        guard let pending = pendingSeamReveal else { return .failed }
        guard presentationRequests.owns(operation: pending.operation) else {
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
        if result != .waiting {
            guard windowID == pending.windowID, services.surface.belongsToProcess(windowID: pending.windowID, pid: pid) else {
                markWindowControlUnavailable()
                return .waitingForControl
            }
        }
        switch result {
        case .waiting:
            return .waitingForControl
        case .expired:
            pendingSeamReveal = nil
            let compensated = seamTransport.compensate(self)
            if pending.forRecovery {
                return endFailedSeamRecovery(keptMinimized: compensated)
            }
            if compensated {
                usingSharedMinimize = true
                failSharedReveal(availability: .unavailable, stage: "deminimizeExpired",
                                 details: ["observedMinimized": observed.map { $0 ? "true" : "false" } ?? "unknown"])
            } else {
                shutdown(event: .visibleFallback)
            }
            return .failed
        case .confirmed:
            pendingSeamReveal = nil
            switch seamTransport.finish(self, pending: pending) {
            case .succeeded:
                return awaitRevealPlacement(.seam(pending.displayID, pending.spaceID), next: pending.next,
                    frame: pending.frame, fromDock: pending.fromDock, operation: pending.operation, recovery: pending.recovery)
            case .keptMinimized:
                if pending.forRecovery { return endFailedSeamRecovery(keptMinimized: true) }
                usingSharedMinimize = true
                failSharedReveal(availability: .unavailable, stage: "finishKeptMinimized")
                return .blockedSpace
            case .releaseRequired:
                if pending.forRecovery { return endFailedSeamRecovery(keptMinimized: false) }
                shutdown(event: .visibleFallback)
                return .failed
            }
        }
    }

    func beginSeamCollapse(next: StashSessionPhase, frame: CGRect, expanded: CGRect,
                           display: DisplayGeometry, edge: DisplayEdge, merged: Bool) -> Bool {
        guard self.services.control.canSetMinimized(windowElement) else { return false }
        if railKind == .outerStrip {
            return beginOwnedMinimize(next: next, expanded: expanded, merged: merged)
        }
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
        return beginOwnedMinimize(next: next, expanded: expanded, merged: merged)
    }

    /// A clamp already has a saved reveal frame. Do not slide the entire
    /// window back onto the desktop just to submit a minimize.
    func beginOwnedMinimize(next: StashSessionPhase, expanded: CGRect, merged: Bool) -> Bool {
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

    @discardableResult
    private func adoptSystemSeamReveal(next: StashSessionPhase, frame: CGRect) -> Bool {
        usingSharedMinimize = false
        restoringShared = false
        // The user, not EdgeStash, restored this thumbnail. A refused frame
        // can only lead to visibility recovery, never an inverse minimize.
        if !services.control.setFrame(windowElement, frame) { diagnose("session.system-restore-frame-unacknowledged") }
        return awaitRevealPlacement(.system, next: next, frame: frame, fromDock: false,
                                    operation: presentationRequests.operation) != .failed
    }

    func prepareAndExpandSharedMinimize(
        next: StashSessionPhase,
        restoreFrame: CGRect,
        fromDock: Bool
    ) -> Bool {
        guard let windowID, services.surface.belongsToProcess(windowID: windowID, pid: pid) else {
            markWindowControlUnavailable()
            return false
        }
        // A system-owned Dock thumbnail may already have deminimized and
        // switched Spaces before EdgeStash receives the AX notification. Do
        // not move a now-visible foreign window; adopt the system result.
        let minimized = self.services.control.isMinimized(windowElement)
        if minimized == false {
            return adoptSystemSeamReveal(next: next, frame: restoreFrame)
        }
        guard minimized == true else {
            markWindowControlUnavailable()
            return false
        }

        guard let displayID,
              let screen = DisplayCatalog.screen(withID: displayID),
              let cgDisplayID = DisplayCatalog.displayID(for: screen) else {
            failSharedReveal(availability: .unavailable, stage: "displayUnresolved")
            return false
        }

        seamSpaceAvailability = seamTransport.spaces.availability(for: cgDisplayID)
        guard canBeginSeamReveal else {
            failSharedReveal(availability: seamSpaceAvailability, stage: "spaceNotReady")
            return false
        }

        let operation = presentationRequests.operation
        seamTransport.prepareReveal(for: self, windowID: windowID, displayID: cgDisplayID, operation: operation) {
            [weak self] result in
            guard let self else { return }
            switch result {
            case .systemRestore:
                self.adoptSystemSeamReveal(next: next, frame: restoreFrame)
            case let .destination(targetSpaceID):
                if fromDock && self.ownsRevealFocus { self.focusReturn.rememberPreviousApp() }
                switch self.seamTransport.commit(self, windowID: windowID, displayID: cgDisplayID,
                                                 spaceID: targetSpaceID, frame: restoreFrame) {
                case .succeeded:
                    self.awaitRevealPlacement(.seam(cgDisplayID, targetSpaceID), next: next,
                        frame: restoreFrame, fromDock: fromDock, operation: operation)
                case .waitingDeminimize:
                    self.pendingSeamReveal = .init(confirmation: WindowWriteConfirmation(now: self.services.clock.uptime),
                        windowID: windowID, displayID: cgDisplayID, spaceID: targetSpaceID, frame: restoreFrame,
                        next: next, fromDock: fromDock, operation: operation, recovery: nil)
                case .keptMinimized:
                    self.usingSharedMinimize = true
                    self.failSharedReveal(availability: .unavailable, stage: "commitKeptMinimized")
                case .releaseRequired:
                    self.shutdown(event: .visibleFallback)
                }
            case let .refused(error):
                self.diagnose("session.seam-prepare-failed", ["reason": String(describing: error)])
                let availability: SeamSpaceAvailability = error == .disabledFullScreen
                    ? .disabledFullScreen
                    : .unavailable
                self.failSharedReveal(availability: availability, stage: "prepare:\(error)")
            }
        }
        return true
    }

    func cancelPendingSpaceReveal() {
        if restoringShared {
            guard let windowID, services.surface.belongsToProcess(windowID: windowID, pid: pid) else {
                markWindowControlUnavailable()
                return
            }
        }
        let recovering = hasPendingSeamRecovery || recoverySpacePreparation.state != .idle
        let recovery = recovering ? recoveryIntent : nil
        let uncommittedRestore = pendingSeamReveal != nil || confirmations.reveal?.recovery != nil
        if case .seam = confirmations.reveal?.route { confirmations.reveal = nil }
        pendingSeamReveal = nil
        recoverySpacePreparation.cancel()
        relinquishRevealFocus()
        focusReturn.cancel()
        if restoringShared || recovering {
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
            uncommittedRestore: uncommittedRestore,
            observedMinimized: self.services.control.isMinimized(windowElement)
        )
        switch action {
        case .none:
            guard recovering else { return }
        case .clearTransaction:
            if phase == .collapsed { usingSharedMinimize = true }
        case .restoreCollapsedMinimizeThenClear:
            // Keep revealInFlight true while issuing the compensating AX write
            // so its asynchronous deminiaturized notification cannot be
            // mistaken for a system-owned Dock reveal.
            usingSharedMinimize = true
            guard seamTransport.compensate(self) else {
                // AX refused the only truthful collapsed presentation. Leave
                // through the visibility-restoring release path; it keeps the
                // rescue dossier if AX also refuses to make the window visible.
                shutdown(event: .visibleFallback)
                return
            }
        }
        restoringShared = false
        busy = false
        if let recovery {
            holdMinimizedRecovery(recovery, availability: .unavailable, waiting: true)
            // The interrupted coordinator has no timer of its own while
            // waiting. Resume only after a submitted inverse has settled.
            if confirmations.compensation == nil { onControlReady?(self) }
        }
    }

    func failSharedRevealAfterDeminimize(stage: String = "afterDeminimize", details: [String: String] = [:]) {
        cancelPendingSpaceReveal()
        // Cancellation can release the session when re-minimize itself fails.
        // Never recreate a collapsed marker after that visibility fallback.
        guard phase == .collapsed else { return }
        failSharedReveal(availability: .unavailable, stage: stage, details: details)
    }

    /// An expanded seam window was minimized outside the collapse() write.
    /// Minimize is the hide, so keep the session and restore the beacon.
    func adoptSeamRecollapse() {
        guard presentation == .systemMinimize else { return }
        guard let next = StashSessionPolicy.phase(after: .collapse, from: phase),
              let frame = restoreFrame else {
            return
        }
        relinquishRevealFocus()
        focusReturn.cancel()
        presentationRequests.cancel()
        isPinned = false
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

    private func failSharedReveal(
        availability: SeamSpaceAvailability,
        stage: String = "unavailable",
        details: [String: String] = [:]
    ) {
        diagnose("session.seam-reveal-failed", [
            "availability": String(describing: availability),
            "stage": stage
        ])
        var failureDetails = details
        failureDetails["display"] = displayID ?? "none"
        failureDetails["availability"] = String(describing: availability)
        failureDetails["stage"] = stage
        StashDiagnostics.recordFailure(
            category: .seamRevealFailed,
            event: "session.seam-reveal-failed",
            reason: stage,
            appBundleID: bundleID,
            details: failureDetails
        )
        relinquishRevealFocus()
        focusReturn.cancel()
        if confirmations.compensation == nil { presentationRequests.cancel() }
        seamSpaceAvailability = availability
        restoringShared = false
        busy = false
        cancelHoverReveal()
        if let restoreFrame { showMarker(windowQuartz: restoreFrame) }
        notifyChanged()
    }
}
