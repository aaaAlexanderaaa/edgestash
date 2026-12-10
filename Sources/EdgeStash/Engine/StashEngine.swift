import AppKit
import ApplicationServices
import Darwin
import EdgeStashLogic

/// Live stash coordinator. Starts only after Accessibility is already trusted.
final class StashEngine {
    private var presentationCommandSequence: UInt = 0
    private var sessions: [StashSession] = []
    private var appObservers: [pid_t: (app: NSRunningApplication, observer: AXObserver, source: CFRunLoopSource)] = [:]
    private var mouseDownMonitor: Any?
    private var mouseUpMonitor: Any?
    private var localMouseDown: Any?
    private var localMouseUp: Any?
    private var mouseMoveMonitor: Any?
    private var keyboardMonitor: Any?
    private var localKeyboardMonitor: Any?
    private var commandTabIntent = CommandTabIntent()
    private var approachTargetID: String?
    private var spaceRebuildGeneration = 0
    private var deferredSpaceRebuildGeneration: Int?
    /// Sessions whose collapse completed under a parked pointer. A parked
    /// pointer is not an approach, so the band stays disarmed until the
    /// pointer has left it once — the same exit-rearm rule as the merged
    /// strip's click lock.
    private var approachSuppressedIDs = Set<String>()
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var lastAcceptedMouse: SessionMouseRelayPolicy.Kind?
    private struct CaptureGesture {
        let session: StashSession
        let initialFrame: CGRect
        let down: CGPoint
    }
    private var captureGesture: CaptureGesture?
    private var captureRetryGeneration = 0
    private var syncTimer: Timer?
    private var syncTimerInterval: TimeInterval = 0
    private var minimizeTimer: Timer?
    private var minimizeTimerInterval: TimeInterval = 0
    private var deferredRescues: [StashRescue.Deferred] = []
    private var displayEnvironment: DisplayEnvironment { .shared }
    private var cachedDisplays: [DisplayGeometry] { displayEnvironment.geometries }
    private var cachedPrimaryHeight: CGFloat { displayEnvironment.primaryHeight }
    private let hotkeys = StashHotkeys()
    private let merged: StashMergeCoordinator
    private var preferenceSequence: UInt64 = 0
    private var temporarySession: StashSession?
    private let services: PlatformServices
    private let environmentGate: EnvironmentGate
    private let screenSets: ScreenSetCoordinator

    init(services: PlatformServices = .live, environmentGate: EnvironmentGate = EnvironmentGate(),
         mergeCoordinator: StashMergeCoordinator? = nil) {
        self.merged = mergeCoordinator ?? StashMergeCoordinator(clock: services.clock)
        self.services = services
        self.environmentGate = environmentGate
        self.screenSets = ScreenSetCoordinator(environmentGate: environmentGate)
    }
    private var unhiddenAt: [pid_t: TimeInterval] = [:]
    private var hiddenPIDs = Set<pid_t>()
    private(set) var isRunning = false

    func start(recoveryReason: String) {
        guard !isRunning else { return }
        guard AccessibilityGrant.isTrusted(prompt: false) else { return }
        isRunning = true
        StashEngineFocusRelay.shared.engine = self
        StashAX.configureDefaultTimeout(0.5)
        StashDiagnostics.record("engine.start")
        deferredRescues = StashRescue.recoverPending(reason: recoveryReason)
        refreshDisplayCache()
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersWillChange),
                                               name: DisplayEnvironment.willChangeTopology, object: displayEnvironment)
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersDidChange),
                                               name: DisplayEnvironment.didChangeTopology, object: displayEnvironment)
        screenSets.captureBaseline { [weak self] in self?.sessions ?? [] }
        screenSets.onSettled = { [weak self] validateBindings in
            guard let self else { return }
            self.refreshDisplayCache()
            let current = self.sessions
            current.forEach { $0.resumeAfterScreenSetChange() }
            if validateBindings {
                self.syncSessions()
                if self.isRunning, !self.environmentGate.state.blocksUserGeometry,
                   !self.cachedDisplays.isEmpty, !self.deferredRescues.isEmpty {
                    let pending = self.deferredRescues
                    self.deferredRescues = []
                    self.deferRescues(StashRescue.recoverPending(reason: "desktop-ready",
                        liveHolds: self.liveRescueHolds(), resuming: pending))
                }
            }
            if self.deferredSpaceRebuildGeneration == self.spaceRebuildGeneration,
               !self.environmentGate.state.blocksUserGeometry {
                self.rebuildSpaceMarkers()
            }
            self.approachTargetID = nil
            self.approachSuppressedIDs.formUnion(current.filter(\.isCollapsed).map(\.mergeID))
            self.merged.reconcile(sessions: self.sessions)
            self.reevaluateSeamApproach()
            self.updateSeamMouseMonitor()
            self.updatePollingCadence()
        }
        if !deferredRescues.isEmpty, !cachedDisplays.isEmpty {
            // The desktop returned between recovery and callback registration.
            screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
        }
        observeWorkspace()
        observeMice()
        hotkeys.onAppShortcut = { [weak self] bundleID in self?.handleAppShortcut(bundleID) }
        hotkeys.onTemporaryShortcut = { [weak self] in self?.handleTemporaryShortcut() }
        hotkeys.start()
        merged.onPointerActivity = { [weak self] in self?.reevaluateSeamApproach() }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(preferencesChanged(_:)),
            name: PreferenceSignal.didChange,
            object: nil
        )
        syncSessions()
        updateSeamMouseMonitor()
        updatePollingCadence()
    }

    func suspendTrustLost() {
        guard isRunning else { return }
        StashDiagnostics.record("engine.trust-lost")
        stopObservingAppFocus()
        endAllSessions(.accessibilityLost)
        merged.tearDown()
        teardownObservers()
        isRunning = false
    }

    func shutdown() {
        guard isRunning || !sessions.isEmpty else { return }
        stopObservingAppFocus()
        endAllSessions(.appQuitting)
        merged.tearDown()
        teardownObservers()
        isRunning = false
    }

    private func handleAppActivated(_ app: NSRunningApplication, bundleID: String, inventoryComplete: Bool) {
        StashFocusReturn.noteActivation(app)
        guard isRunning else { return }
        let pid = app.processIdentifier
        let now = ProcessInfo.processInfo.systemUptime
        let observedCommandTab = commandTabIntent.consume(now: now)
        let kind: AppActivationKind = StashOwnedActivation.consume(pid, now: now) ? .ownedReveal
            : activationKind(for: pid, bundleID: bundleID, observedCommandTab: observedCommandTab, now: now)
        lazy var group = sessions.filter { $0.pid == pid && $0.bundleID == bundleID }
        let decision = StashActivationPolicy.decision(
            kind: kind,
            allStandardWindowsStashed: inventoryComplete && !group.isEmpty && group.allSatisfy(\.isManaged),
            allStashedDock: Preferences.shared.allStashedDockAction(for: bundleID)
        )
        guard decision != .doNotOpenStash else { return }
        // An exact focus notification can still identify a thumbnail after
        // partial discovery; a title alone is not unique.
        if decision == .openThumbnail && !inventoryComplete { return }
        applyActivation(decision, bundleID: bundleID, group: group)
    }

    func noteMacWillSleep() {
        screenSets.noteWillSleep()
    }

    func noteMacDidWake() {
        screenSets.noteDidWake { [weak self] in self?.sessions ?? [] }
    }

    func noteMacScreensDidWake() {
        screenSets.noteScreensDidWake { [weak self] in self?.sessions ?? [] }
    }

    func noteMacScreensDidSleep() {
        screenSets.noteScreensDidSleep()
    }

    @objc private func screenParametersWillChange() { screenSets.beginQuiet() }

    @objc private func screenParametersDidChange() {
        guard isRunning else { return }
        screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
    }

    @objc private func preferencesChanged(_ notification: Notification) {
        guard isRunning, let domains = notification.userInfo?["domains"] as? Set<PreferenceChangeDomain> else { return }
        if domains.contains(.shortcuts) || domains.contains(.apps) { hotkeys.reload() }
        if domains.contains(.apps) {
            syncSessions()
        } else if domains.contains(.general) || domains.contains(.displays) {
            merged.reconcile(sessions: sessions)
            reevaluateSeamApproach()
            updateSeamMouseMonitor()
        }
    }

    @objc private func spaceDidChange() {
        guard isRunning else { return }
        // Releasing merge suppression can show an individual marker immediately.
        for session in sessions where SpaceChangePolicy.shouldHideMarkerDuringSpaceTransition(
            presentation: session.presentation, isCollapsed: session.isCollapsed
        ) {
            session.hideMarkerForSpaceChange()
        }
        merged.resetForSpaceChange(sessions: sessions)
        // A dwell started before the switch must not fire after the user has
        // left the Space; pending hovers and the approach target reset here.
        sessions.forEach { $0.cancelHoverReveal() }
        sessions.forEach { $0.cancelPendingSpaceReveal() }
        approachTargetID = nil
        sessions.forEach { $0.leaveStashIfFullScreened() }
        for session in sessions where session.presentation == .systemMinimize && session.isCollapsed {
            session.refreshSeamSpaceAvailability()
            if let restoreFrame = session.restoreFrame {
                session.showMarker(windowQuartz: restoreFrame)
            }
        }
        // Space switching animates through transitional geometry; rebuild only
        // after the system settles, and only the latest switch wins.
        spaceRebuildGeneration += 1
        let generation = spaceRebuildGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + SpaceChangePolicy.rebuildDelay) { [weak self] in
            guard let self, self.spaceRebuildGeneration == generation else { return }
            // A transient window list cannot decide that a rail is on another Space.
            guard !self.environmentGate.state.blocksUserGeometry else {
                self.deferredSpaceRebuildGeneration = generation
                return
            }
            self.sessions.forEach { $0.leaveStashIfFullScreened() }
            self.rebuildSpaceMarkers()
            self.merged.reconcile(sessions: self.sessions)
            self.reevaluateSeamApproach()
        }
    }

    private func rebuildSpaceMarkers() {
        deferredSpaceRebuildGeneration = nil
        // Collapsed seam beacons need no WindowServer read.
        lazy var windows = self.services.surface.onScreenWindows()
        for session in sessions {
            session.refreshMarkerAfterSpaceChange { windowID, pid in
                // As with an unknown window ID, keep the control reachable if the snapshot failed.
                guard let windows else { return true }
                return WindowSurfacePolicy.onScreenBounds(windowID: windowID, pid: pid, in: windows) != nil
            }
        }
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appDidLaunch(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidActivate(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidUnhide(_:)), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidHide(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(spaceDidChange), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
    }

    private func observeMice() {
        StashEngineMouseRelay.shared.engine = self
        installSessionEventTap()
        mouseDownMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if event.type == .leftMouseDown { self?.handleMouseDown(at: Self.quartzPoint(of: event)) }
            else {
                self?.commandTabIntent.cancel(timestamp: event.timestamp)
                self?.noteFrontmostInteraction()
            }
        }
        localMouseDown = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            if event.type == .leftMouseDown { self?.handleMouseDown(at: Self.quartzPoint(of: event)) }
            else {
                self?.commandTabIntent.cancel(timestamp: event.timestamp)
                self?.noteFrontmostInteraction()
            }
            return event
        }
        mouseUpMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            self?.handleMouseUp(at: Self.quartzPoint(of: event))
        }
        localMouseUp = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            self?.handleMouseUp(at: Self.quartzPoint(of: event))
            return event
        }
        updateSeamMouseMonitor()
        observeKeyboard()
    }

    private func observeKeyboard() {
        let handler: (NSEvent) -> Void = { [weak self] event in
            self?.noteFrontmostInteraction()
            if self?.eventTap == nil {
                self?.commandTabIntent.observe(keyCode: event.keyCode,
                    modifiers: event.modifierFlags.rawValue, timestamp: event.timestamp,
                    isModifierChange: event.type == .flagsChanged)
            }
        }
        keyboardMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            handler(event)
        }
        localKeyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            handler(event)
            return event
        }
    }

    private func noteFrontmostInteraction() {
        guard !sessions.isEmpty,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        sessions.filter { $0.pid == pid }.forEach { $0.noteDirectInteraction() }
    }

    func expandAllStashes() {
        guard isRunning, !self.environmentGate.state.blocksUserGeometry else { return }
        applyShowAll(to: sessions)
    }

    func applyShowAll(to sessions: [StashSession]) {
        applyPresentationCommand(sessions, expanded: true, source: .showAll)
    }

    private func refreshDisplayCache() {
        displayEnvironment.refreshCache()
    }

    private func updateSeamMouseMonitor(needed: Bool? = nil) {
        guard isRunning else { return }
        let shouldWatch = needed ?? (!merged.seamApproachSegments.isEmpty || sessions.contains(where: \.needsSeamApproach))
        if shouldWatch {
            if mouseMoveMonitor == nil {
                mouseMoveMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                    self?.reevaluateSeamApproach()
                }
            }
        } else if let monitor = mouseMoveMonitor {
            NSEvent.removeMonitor(monitor)
            mouseMoveMonitor = nil
        }
    }

    private func updatePollingCadence() {
        guard isRunning else { return }
        let hasPending = sessions.contains(where: \.hasPendingWriteConfirmation)
        let hasCollapsedSeam = sessions.contains { $0.usingSharedMinimize && $0.isCollapsed }
        let desiredMinimize: TimeInterval = hasPending ? 0.25 : (hasCollapsedSeam ? 4.0 : 0)
        if desiredMinimize != minimizeTimerInterval {
            minimizeTimer?.invalidate()
            minimizeTimer = nil
            minimizeTimerInterval = desiredMinimize
            if desiredMinimize > 0 {
                minimizeTimer = Timer.scheduledTimer(withTimeInterval: desiredMinimize, repeats: true) { [weak self] _ in
                    self?.pollMinimizedSessions()
                }
            }
        }

        let desiredSync: TimeInterval = sessions.contains(where: \.awaitingWindowControl) ? 5.0 : 15.0
        if desiredSync != syncTimerInterval {
            syncTimer?.invalidate()
            syncTimerInterval = desiredSync
            syncTimer = Timer.scheduledTimer(withTimeInterval: desiredSync, repeats: true) { [weak self] _ in
                self?.syncSessions()
            }
        }
    }

    private func pollMinimizedSessions() {
        let now = services.clock.now
        var spaces = SeamSpaceObservationBatch()
        for session in sessions where session.hasPendingWriteConfirmation || (session.usingSharedMinimize && session.isCollapsed) {
            session.reconcileMinimized(now: now) { displayID in
                spaces.availability(for: displayID) {
                    self.services.spaces.availability(for: displayID)
                }
            }
        }
        updatePollingCadence()
    }

    /// A seam beacon's own panel is only a few points wide and cannot reach
    /// past the seam, so collapsed seam stashes additionally own an approach
    /// band (see `SeamApproachPolicy`). Only a target change starts or cancels
    /// the hover dwell — re-arming on every mouse move would never let the
    /// dwell finish.
    private func reevaluateSeamApproach(rearm: Bool = false) {
        guard !self.environmentGate.state.blocksUserGeometry else { return }
        let segments = sessions.compactMap { session -> SeamApproachSegment? in
            guard session.isCollapsed, !session.awaitingWindowControl, !session.recoveryEpochActive,
                  !session.markerSuppressed,
                  session.presentation == .systemMinimize,
                  session.canBeginSeamReveal,
                  let edge = session.edge,
                  let frame = session.restoreFrame,
                  let displayID = session.displayID else {
                return nil
            }
            return SeamApproachSegment(
                id: session.mergeID,
                displayID: displayID,
                edge: edge,
                minY: frame.minY - StashGeometryPolicy.panelBleed,
                maxY: frame.maxY + StashGeometryPolicy.panelBleed
            )
        } + merged.seamApproachSegments
        if segments.isEmpty {
            if let previous = approachTargetID,
               let session = sessions.first(where: { $0.mergeID == previous }) {
                session.cancelHoverReveal()
            }
            approachTargetID = nil
            merged.updateSeamApproachTarget(nil)
            updateSeamMouseMonitor(needed: false)
            return
        }
        updateSeamMouseMonitor(needed: true)
        if cachedDisplays.isEmpty { refreshDisplayCache() }
        let displays = cachedDisplays
        let primaryHeight = cachedPrimaryHeight
        let mouse = NSEvent.mouseLocation
        let pointer = CGPoint(
            x: mouse.x,
            y: StashGeometryPolicy.quartzOriginY(appKitY: mouse.y, height: 0, primaryHeight: primaryHeight)
        )
        for segment in segments where approachSuppressedIDs.contains(segment.id) {
            if !SeamApproachPolicy.contains(pointer: pointer, segment: segment, displays: displays) {
                approachSuppressedIDs.remove(segment.id)
            }
        }
        let candidates = segments.filter { !approachSuppressedIDs.contains($0.id) }
        let nextID = SeamApproachPolicy.target(pointer: pointer, segments: candidates, displays: displays)
        merged.updateSeamApproachTarget(nextID)
        if nextID == approachTargetID {
            // A dwell that fired mid-drag aborts on the pressed button; after
            // mouse-up the same target re-arms. beginHoverReveal is idempotent
            // while a dwell is pending, so an ordinary move changes nothing.
            if rearm, let nextID, let session = sessions.first(where: { $0.mergeID == nextID }) {
                session.beginHoverReveal()
            }
            return
        }
        if let previous = approachTargetID,
           let session = sessions.first(where: { $0.mergeID == previous }) {
            session.cancelHoverReveal()
        }
        approachTargetID = nextID
        if let nextID, let session = sessions.first(where: { $0.mergeID == nextID }) {
            session.beginHoverReveal()
        }
    }

    private func installSessionEventTap() {
        let mask = (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, _ in
                if SessionEventTapPolicy.shouldReenableTap(type: type) {
                    StashEngineMouseRelay.shared.reenableEventTap()
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown || type == .flagsChanged {
                    let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                    let modifiers = UInt(event.flags.rawValue)
                    let timestamp = TimeInterval(event.timestamp) / 1_000_000_000
                    DispatchQueue.main.async {
                        StashEngineMouseRelay.shared.engine?.commandTabIntent.observe(
                            keyCode: keyCode, modifiers: modifiers, timestamp: timestamp,
                            isModifierChange: type == .flagsChanged)
                    }
                    return Unmanaged.passUnretained(event)
                }
                let point = event.location
                DispatchQueue.main.async {
                    if type == .leftMouseDown {
                        StashEngineMouseRelay.shared.engine?.handleMouseDown(at: point)
                    } else if type == .leftMouseUp {
                        StashEngineMouseRelay.shared.engine?.handleMouseUp(at: point)
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else {
            return
        }
        eventTap = tap
        StashEngineMouseRelay.shared.eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func shouldAcceptMouse(_ kind: SessionMouseRelayPolicy.Kind) -> Bool {
        let accepted = SessionMouseRelayPolicy.shouldAccept(
            kind: kind,
            buttonPressed: (NSEvent.pressedMouseButtons & 1) != 0,
            lastAccepted: lastAcceptedMouse
        )
        guard accepted else { return false }
        lastAcceptedMouse = kind
        return true
    }

    private static func quartzPoint(of event: NSEvent) -> CGPoint {
        if let point = event.cgEvent?.location { return point }
        let mouse = NSEvent.mouseLocation
        return CGPoint(x: mouse.x, y: StashGeometryPolicy.quartzOriginY(
            appKitY: mouse.y, height: 1, primaryHeight: DisplayCatalog.primaryHeight(screens: NSScreen.screens)
        ))
    }

    private func handleMouseDown(at mouseQuartz: CGPoint) {
        guard shouldAcceptMouse(.down) else { return }
        commandTabIntent.cancel(timestamp: ProcessInfo.processInfo.systemUptime)
        noteFrontmostInteraction()
        captureRetryGeneration += 1
        let primaryHeight = DisplayCatalog.primaryHeight(screens: NSScreen.screens)
        StashDock.noteMouseDown(at: CGPoint(x: mouseQuartz.x, y: StashGeometryPolicy.appKitOriginY(
            quartzY: mouseQuartz.y, height: 1, primaryHeight: primaryHeight
        )))
        captureGesture = nil
        guard !sessions.isEmpty else { return }
        guard let hit = StashSurface.frontmostWindow(atQuartz: mouseQuartz) else {
            return
        }
        sessions.filter { $0.pid == hit.pid }.forEach { $0.noteDirectInteraction() }
        let idle = sessions.filter { $0.isIdle || $0.isExpanded || ($0.awaitingWindowControl && $0.pendingScreenSetRecovery != nil) }
        let candidates = idle.map {
            StashSessionPolicy.CaptureHit(windowID: $0.windowID, pid: $0.pid)
        }
        guard let index = StashSessionPolicy.captureSessionIndex(
            hitWindowID: hit.windowID,
            hitPID: hit.pid,
            sessions: candidates
        ),
              let initialFrame = idle[index].captureGestureFrame else {
            return
        }
        let session = idle[index]
        session.resolveWindowID(fallback: hit.windowID)
        captureGesture = CaptureGesture(session: session, initialFrame: initialFrame, down: mouseQuartz)
    }

    private func handleMouseUp(at release: CGPoint) {
        // Drags post dragged-events, not mouse-moves, so the band is stale at
        // mouse-up: cancel a dwell whose target the pointer left mid-drag, or
        // re-arm one that aborted on the pressed button while still inside.
        reevaluateSeamApproach(rearm: true)
        sessions.forEach { $0.rearmMarkerHoverAfterMouseUp() }
        merged.rearmHoverAfterMouseUp()
        guard shouldAcceptMouse(.up) else { return }
        guard let captureGesture,
              StashSessionPolicy.hasDragTranslation(from: captureGesture.down, to: release),
              sessions.contains(where: { $0 === captureGesture.session }) else {
            self.captureGesture = nil
            return
        }
        captureRetryGeneration += 1
        let generation = captureRetryGeneration
        if captureGesture.session.isManaged {
            captureGesture.session.finishManagedGeometryGesture(from: captureGesture.initialFrame)
            self.captureGesture = nil
            return
        }
        captureGesture.session.noteFallbackDrag(from: captureGesture.initialFrame)
        attemptCapture(captureGesture, release: release, attempt: 0, generation: generation)
    }

    private func attemptCapture(
        _ gesture: CaptureGesture,
        release: CGPoint,
        attempt: Int,
        generation: Int
    ) {
        guard generation == captureRetryGeneration,
              sessions.contains(where: { $0 === gesture.session }) else {
            return
        }
        // Only the window's AX frame can lag. Later pointer motion does not
        // change where this gesture ended.
        if gesture.session.considerCapture(atQuartz: release, initialFrame: gesture.initialFrame) {
            captureGesture = nil
            remember(gesture.session)
            return
        }
        let delays = StashSessionPolicy.captureRecheckDelays()
        guard attempt < delays.count else {
            captureGesture = nil
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            self?.attemptCapture(gesture, release: release, attempt: attempt + 1, generation: generation)
        }
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        let launched = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if let launched, let bundleID = launched.bundleIdentifier,
           Preferences.shared.stashActive(bundleID: bundleID) {
            discover(app: launched, bundleID: bundleID)
        }
        if let bundleID = launched?.bundleIdentifier,
           SessionLifecyclePolicy.shouldRecoverOnSubjectLaunch(
               launchedBundleID: bundleID,
               pendingSubjectBundleIDs: Set(Preferences.shared.rescueDossiers.map(\.subject.bundleID))
           ) {
            if self.environmentGate.state.isQuiet || self.environmentGate.state.isReconfiguringDisplays {
                // Quartz can still report the screen that is being removed.
                deferRescues(Preferences.shared.rescueDossiers.filter { $0.subject.bundleID == bundleID }
                    .map { StashRescue.Deferred(dossier: $0) })
            } else {
                deferRescues(StashRescue.recoverPending(reason: "app-launch", subjectBundleID: bundleID,
                                                        liveHolds: liveRescueHolds()))
            }
        }
    }

    private func deferRescues(_ records: [StashRescue.Deferred]) {
        guard !records.isEmpty else { return }
        let candidates = records + deferredRescues
        deferredRescues = Preferences.shared.rescueDossiers.compactMap { dossier in
            let matches = candidates.lazy.filter { $0.dossier == dossier }
            return matches.first(where: { $0.match != nil }) ?? matches.first
        }
    }

    private func liveRescueHolds() -> [SessionLifecyclePolicy.LiveRescueHold] {
        sessions.filter(\.ownsWindowPresentation).map {
            SessionLifecyclePolicy.LiveRescueHold(processID: $0.pid, windowNumber: $0.windowID)
        }
    }

    @objc private func appDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier else {
            return
        }
        let complete = observesWindows(of: app, bundleID: bundleID) && discover(app: app, bundleID: bundleID).complete
        handleAppActivated(app, bundleID: bundleID, inventoryComplete: complete)
    }

    @objc private func appDidHide(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        hiddenPIDs.insert(app.processIdentifier)
        unhiddenAt.removeValue(forKey: app.processIdentifier)
    }

    @objc private func appDidUnhide(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        hiddenPIDs.remove(app.processIdentifier)
        unhiddenAt[app.processIdentifier] = ProcessInfo.processInfo.systemUptime
    }

    private func syncSessions() {
        guard AccessibilityGrant.isTrusted(prompt: false) else {
            suspendTrustLost()
            return
        }
        // AX/discovery is not a window-death authority while displays are
        // asleep or enumerating. Resume the normal poll after wake settles.
        guard !self.environmentGate.state.blocksUserGeometry else {
            StashDiagnostics.record("engine.sync-paused", throttleKey: "engine.sync-paused")
            return
        }
        let runningApps = NSWorkspace.shared.runningApplications
        let pids = Set(runningApps.map(\.processIdentifier))
        hiddenPIDs.formIntersection(pids)
        let now = ProcessInfo.processInfo.systemUptime
        unhiddenAt = unhiddenAt.filter { pids.contains($0.key) && now - $0.value <= 0.8 }
        var doomed: [(StashSession, SessionLifecyclePolicy.Event)] = []
        for session in sessions {
            let stashActive = Preferences.shared.stashActive(bundleID: session.bundleID)
            let listed = runningApps.first { $0.processIdentifier == session.pid }
            let app = listed ?? NSRunningApplication(processIdentifier: session.pid)
            let exists: Bool?
            if listed != nil { exists = true }
            else if kill(session.pid, 0) == 0 { exists = true }
            else { exists = errno == ESRCH ? false : errno == EPERM ? true : nil }
            let bundleMatches = app?.bundleIdentifier.map { $0 == session.bundleID }
            let launchMatches = session.processLaunchDate.flatMap { recorded in app?.launchDate.map { $0 == recorded } }
            let processGone = WindowRecoveryPolicy.processConfirmedGone(
                exists: exists, terminated: app?.isTerminated == true,
                bundleMatches: bundleMatches, launchMatches: launchMatches
            )
            if let event = SessionLifecyclePolicy.syncEndEvent(
                stashActive: stashActive, isTemporary: session.isTemporary,
                processStillRunning: !processGone, windowConfirmedGone: false
            ) {
                doomed.append((session, event))
            } else if !session.awaitingWindowControl {
                let status = self.services.control.roleAlive(session.windowElement)
                if status != .success {
                    session.diagnose("session.role-check-failed", ["error": status.rawValue])
                    session.markWindowControlUnavailable()
                }
            }
        }
        endSessions(doomed)
        var observedApps: [pid_t: NSRunningApplication] = [:]
        for app in runningApps {
            guard let bundleID = app.bundleIdentifier,
                  app.activationPolicy == .regular, !app.isTerminated,
                  observesWindows(of: app, bundleID: bundleID) else {
                continue
            }
            observedApps[app.processIdentifier] = app
            discover(app: app, bundleID: bundleID)
        }
        pruneAppObservers(observedApps)
        merged.reconcile(sessions: sessions)
        reevaluateSeamApproach()
        updatePollingCadence()
    }

    private func observesWindows(of app: NSRunningApplication, bundleID: String) -> Bool {
        Preferences.shared.stashActive(bundleID: bundleID)
            || sessions.contains { $0.isTemporary && $0.application.isEqual(app) }
    }

    private struct DiscoveredWindows {
        var complete = false
        var focused: AXUIElement?
        var focusedSession: StashSession?
    }

    @discardableResult
    private func discover(app: NSRunningApplication, bundleID: String, forTemporaryShortcut: Bool = false) -> DiscoveredWindows {
        var result = DiscoveredWindows()
        guard !self.environmentGate.state.blocksUserGeometry else { return result }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        StashAX.setTimeout(appElement, seconds: 0.25)
        if observesWindows(of: app, bundleID: bundleID) {
            watchFocusedWindow(app: app, appElement: appElement)
        }
        result.focused = self.services.control.focusedWindow(of: appElement)
        if forTemporaryShortcut && result.focused == nil { return result }
        let enumeration = self.services.control.windowsResult(of: appElement)
        var windows = enumeration.value ?? []
        if let focused = result.focused, !windows.contains(where: { CFEqual($0, focused) }) { windows.append(focused) }
        var standard: [AXUIElement] = []
        var enumerationComplete = enumeration.status == .success
        for window in windows {
            guard let subrole = services.control.subrole(of: window) else {
                enumerationComplete = false
                continue
            }
            guard subrole == kAXStandardWindowSubrole else { continue }
            if !standard.contains(where: { CFEqual($0, window) }) { standard.append(window) }
        }
        let numbered = standard.map { window -> (AXUIElement, UInt32?) in
            if let known = sessions.first(where: { $0.pid == pid && !$0.awaitingWindowControl && $0.sameWindow(as: window) }),
               let id = known.windowID {
                return (window, id)
            }
            return (window, self.services.control.windowID(of: window))
        }
        if numbered.contains(where: { $0.1 == nil }) { enumerationComplete = false }
        // Metadata is needed only for a disputed binding, never as a sole
        // death signal. Minimized and off-Space absences remain inconclusive.
        var inventory: [StashRecoverySurface]?
        var inventoryRead = false
        let current = sessions.filter { $0.pid == pid && $0.bundleID == bundleID }
        for session in current {
            let matches = numbered.filter { $0.1 != nil && $0.1 == session.windowID }.map { $0.0 }
            let replacement = matches.contains { !session.sameWindow(as: $0) }
            if replacement && !session.awaitingWindowControl { session.markWindowControlUnavailable() }
            guard session.awaitingWindowControl else { continue }
            if !inventoryRead { inventory = self.services.surface.allWindows(); inventoryRead = true }
            let owners = inventory?.filter { $0.windowID == session.windowID }
            let owner: WindowOwnerObservation
            if let owners {
                owner = owners.contains(where: { $0.pid != pid }) ? .differentProcess : owners.isEmpty ? .absent : .owned
            } else { owner = .unavailable }
            let decision = WindowRecoveryPolicy.bindingDecision(
                sameProcessLifetime: session.processLaunchDate != nil && session.processLaunchDate == app.launchDate,
                enumerationSucceeded: enumerationComplete,
                matchingReferences: matches.count, owner: owner,
                destructionNotified: session.destructionNotified
            )
            session.diagnose("session.binding-check", ["decision": String(describing: decision),
                "enumerationError": enumeration.status.rawValue, "matches": matches.count,
                "enumerationComplete": enumerationComplete,
                "freshLaunch": app.launchDate?.timeIntervalSince1970 ?? -1,
                "owner": String(describing: owner), "destroyedNotification": session.destructionNotified])
            switch decision {
            case .confirmedGone:
                session.shutdown(event: .windowDestroyed)
            case .rebind:
                guard let window = matches.first,
                      owners?.first(where: { $0.pid == pid })?.alpha != nil,
                      let minimized = self.services.control.isMinimized(window),
                      minimized || self.services.control.frame(of: window) != nil else { continue }
                session.rebindWindow(appElement: appElement, windowElement: window)
            case .wait:
                break
            }
        }
        let admitsAll = !forTemporaryShortcut && Preferences.shared.stashActive(bundleID: bundleID)
        result.complete = enumerationComplete
        func claimed(_ number: UInt32, byOtherThan session: StashSession? = nil) -> Bool {
            sessions.contains { $0 !== session && $0.pid == pid && $0.windowID == number }
        }
        for (window, number) in numbered {
            let isFocused = result.focused.map { CFEqual($0, window) } == true
            let isNamedFocus = isFocused && number != nil && !numbered.contains {
                $0.1 == number && !CFEqual($0.0, window)
            }
            let session: StashSession
            if let existing = sessions.first(where: { $0.pid == pid && $0.sameWindow(as: window) && $0.application.isEqual(app) }) {
                session = existing
            } else {
                // A temporary shortcut owns one window, not every document
                // in an otherwise disabled app. A disputed number stays with its owner.
                guard admitsAll || (forTemporaryShortcut && isNamedFocus),
                      number.map({ !claimed($0) }) ?? true else {
                    result.complete = false
                    continue
                }
                session = StashSession(application: app, appElement: appElement, windowElement: window,
                                       windowID: number, bundleID: bundleID, services: services, environmentGate: environmentGate)
                attach(session)
                sessions.append(session)
                screenSets.controlBecameReady(session)
            }
            if let number, session.windowID == nil, !claimed(number, byOtherThan: session) {
                session.observeWindowID(number)
            }
            if isNamedFocus, let number, !session.awaitingWindowControl, !claimed(number, byOtherThan: session) {
                result.focusedSession = session
            }
        }
        return result
    }

    private func queueControlValidation(_ session: StashSession) {
        guard !self.environmentGate.state.blocksUserGeometry, !session.controlValidationQueued else { return }
        session.controlValidationQueued = true
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session else { return }
            session.controlValidationQueued = false
            guard self.isRunning, !self.environmentGate.state.blocksUserGeometry,
                  session.awaitingWindowControl,
                  self.sessions.contains(where: { $0 === session }),
                  AccessibilityGrant.isTrusted(prompt: false),
                  let app = NSRunningApplication(processIdentifier: session.pid),
                  app.launchDate == session.processLaunchDate else { return }
            self.discover(app: app, bundleID: session.bundleID)
        }
    }

    private func endAllSessions(_ event: SessionLifecyclePolicy.Event) {
        // The rails leave together. Don't rebuild them after each window is released.
        for session in sessions {
            session.onChanged = nil
            session.onEnded = nil
        }
        endSessions(sessions.map { ($0, event) })
        sessions.removeAll()
        temporarySession = nil
    }

    /// `shutdown` may invoke `onEnded`, which writes `sessions`. Callers must
    /// not hold exclusive access to that array — in particular, do not end a
    /// session from inside `sessions.removeAll(where:)`.
    private func endSessions(_ doomed: [(StashSession, SessionLifecyclePolicy.Event)]) {
        lazy var desktop = self.environmentGate.releaseDesktop()
        for (session, event) in doomed {
            session.shutdown(event: event, desktop: { desktop })
        }
    }

    private func attach(_ session: StashSession) {
        session.onControlUnavailable = { [weak self] waiting in
            self?.screenSets.waitForControl(of: waiting)
            self?.queueControlValidation(waiting)
            self?.updatePollingCadence()
        }
        session.onControlReady = { [weak self] ready in
            self?.screenSets.controlBecameReady(ready)
            self?.updatePollingCadence()
        }
        session.onPendingWriteChanged = { [weak self] in
            self?.updatePollingCadence()
        }
        session.onEnded = { [weak self] ended, _ in
            self?.sessions.removeAll { $0 === ended }
            self?.approachSuppressedIDs.remove(ended.mergeID)
            if self?.temporarySession === ended {
                self?.temporarySession = nil
            }
            self?.merged.reconcile(sessions: self?.sessions ?? [])
            self?.reevaluateSeamApproach()
            self?.updatePollingCadence()
        }
        session.onChanged = { [weak self] changed in
            self?.merged.reconcile(sessions: self?.sessions ?? [])
            self?.reevaluateSeamApproach()
            self?.updatePollingCadence()
            if changed.isManaged {
                self?.recordLiveScreenSetPlacement(of: changed)
            }
        }
        session.onCollapsed = { [weak self] collapsed in
            self?.approachSuppressedIDs.insert(collapsed.mergeID)
            self?.recordLiveScreenSetPlacement(of: collapsed)
            self?.reevaluateSeamApproach()
            self?.updatePollingCadence()
        }
        session.onExpanded = { [weak self] expanded in
            self?.remember(expanded)
            self?.updateSeamMouseMonitor()
            self?.updatePollingCadence()
        }
        session.onPresentationRequested = { [weak self] session, request in
            self?.merged.notePresentationRequest(session, request: request)
        }
        session.onSeamMarkerActivity = { [weak self] _ in
            self?.reevaluateSeamApproach()
        }
        session.focusContext = { [weak self] in
            let collapsed = Set((self?.sessions ?? []).filter(\.isCollapsed).map(\.pid))
            return (NSApp.keyWindow != nil, collapsed)
        }
    }

    private func watchFocusedWindow(app: NSRunningApplication, appElement: AXUIElement) {
        guard StashEngineFocusRelay.shared.engine === self else { return }
        let pid = app.processIdentifier
        if let previous = appObservers[pid] {
            if previous.app.isEqual(app) { return }
            removeAppObserver(pid)
        }
        var observer: AXObserver?
        let callback: AXObserverCallback = { observer, element, _, _ in
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return }
            StashEngineFocusRelay.shared.engine?.enqueueFocused(pid: pid, observer: observer)
        }
        guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return }
        guard AXObserverAddNotification(
            observer,
            appElement,
            kAXFocusedWindowChangedNotification as CFString,
            nil
        ) == .success else { return }
        let source = AXObserverGetRunLoopSource(observer)
        appObservers[pid] = (app, observer, source)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    private func enqueueFocused(pid: pid_t, observer: AXObserver) {
        guard isRunning, appObservers[pid]?.observer === observer else { return }
        DispatchQueue.main.async { [weak self] in
            self?.handleFocused(pid: pid, observer: observer)
        }
    }

    private func handleFocused(pid: pid_t, observer: AXObserver) {
        guard isRunning, let registration = appObservers[pid], registration.observer === observer,
              !registration.app.isTerminated,
              NSRunningApplication(processIdentifier: pid)?.isEqual(registration.app) == true,
              let bundleID = registration.app.bundleIdentifier,
              observesWindows(of: registration.app, bundleID: bundleID) else {
            return
        }
        let app = registration.app
        let discovery = discover(app: app, bundleID: bundleID)
        guard let focused = discovery.focused else { return }
        StashFocusReturn.noteFocusedWindow(focused, in: app)
        if let session = discovery.focusedSession, session.isExpanded { remember(session) }
        // The already-frontmost app need not send a workspace activation.
        // Bind only after its AX focus change matches the named window.
        if NSWorkspace.shared.frontmostApplication?.isEqual(app) == true,
           StashDock.hasRecentClick(), let title = StashDock.clickedWindowTitle(),
           let number = DockThumbnailPolicy.focusedWindow(
                beforeClick: StashDock.focusedWindowBeforeClick(), now: self.services.control.windowID(of: focused),
                requestedTitle: title, observedTitle: StashAX.string(focused, kAXTitleAttribute as String)),
           let target = discovery.focusedSession, target.windowID == number,
           StashDock.bindThumbnail(to: bundleID, pid: pid) {
            StashDock.consumeRecentClick()
            // Exact focus identity handles duplicate outer-window titles.
            // A seam tile's system deminiaturization owns its exact reveal.
            if target.presentation != .systemMinimize { target.expandFromDock() }
        }
    }

    private func handleAppShortcut(_ bundleID: String) {
        discoverEnabledWindows(bundleID: bundleID)
        applyAppShortcut(bundleID, sessions: sessions)
    }

    func applyAppShortcut(_ bundleID: String, sessions: [StashSession]) {
        let group = sessions.filter { $0.bundleID == bundleID }
        StashDiagnostics.record("shortcut.app", ["app": bundleID, "idle": group.filter(\.isIdle).count,
                                                  "collapsed": group.filter(\.isCollapsed).count,
                                                  "expanded": group.filter(\.isExpanded).count])
        if AppShortcutPolicy.shouldCaptureIdleFrontWindow(
            hasIdleWindow: group.contains(where: \.isIdle),
            hasManagedWindow: group.contains(where: \.isManaged)
        ), let idle = preferredIdle(in: group, bundleID: bundleID) {
            let succeeded = idle.captureNearestAllowed()
            idle.diagnose("shortcut.capture-idle", ["succeeded": succeeded])
            if succeeded {
                remember(idle)
            }
            merged.reconcile(sessions: sessions)
            return
        }
        switch Preferences.shared.chordScope(for: bundleID) {
        case .allManagedWindows:
            applyPresentationCommand(group, source: .shortcut)
        case .recentWindow:
            let eligible = group.filter(\.acceptsPresentationRequests)
            if let target = preferred(in: eligible, bundleID: bundleID) {
                applyPresentationCommand([target], source: .shortcut)
            } else {
                applyPresentationCommand(group.filter(\.isManaged), source: .shortcut)
            }
        }
    }

    private func applyPresentationCommand(_ group: [StashSession], expanded: Bool? = nil, source: StashRequestSource) {
        let members = group.filter(\.isManaged)
        let plan = StashCommandPlan(members: members.map {
            StashCommandMember(id: $0.mergeID, available: $0.acceptsPresentationRequests,
                               desiredExpanded: $0.desiredPresentationIsExpanded)
        }, expanded: expanded)
        presentationCommandSequence &+= 1
        let commandID = presentationCommandSequence
        StashDiagnostics.record("presentation.command", ["command": commandID, "source": source.rawValue,
            "targetExpanded": plan.expanded.map { $0 as Any } ?? "none", "targets": plan.targets, "skipped": plan.skipped])
        for session in members where plan.skipped.contains(session.mergeID) {
            session.diagnose("session.command-skipped", ["command": commandID, "source": source.rawValue,
                                                       "reason": "control-or-environment-unavailable"])
        }
        guard let target = plan.expanded else { return }
        for session in members where plan.targets.contains(session.mergeID) {
            session.setPresentation(expanded: target, source: source, commandID: commandID)
        }
    }

    private func handleTemporaryShortcut() {
        if let temporarySession, temporarySession.isManaged {
            temporarySession.toggleFromShortcut()
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication,
              TemporaryShortcutPolicy.canBegin(
                frontBundleID: front.bundleIdentifier,
                selfBundleID: Bundle.main.bundleIdentifier,
                isRegular: front.activationPolicy == .regular
              ),
              let bundleID = front.bundleIdentifier else {
            return
        }
        guard let session = discover(app: front, bundleID: bundleID,
                                     forTemporaryShortcut: true).focusedSession else { return }
        if session.isIdle {
            guard session.captureNearestAllowed() else { return }
            remember(session)
        } else {
            session.toggleFromShortcut()
        }
        if !Preferences.shared.stashActive(bundleID: bundleID) {
            session.markTemporary()
            watchFocusedWindow(app: session.application, appElement: session.appElement)
        }
        temporarySession = session
        merged.reconcile(sessions: sessions)
    }

    private func discoverEnabledWindows(bundleID: String) {
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleID {
            discover(app: app, bundleID: bundleID)
        }
    }

    private func preferredIdle(in group: [StashSession], bundleID: String) -> StashSession? {
        let idle = group.filter { $0.isIdle && $0.bundleID == bundleID }
        guard !idle.isEmpty else { return nil }
        let front = NSWorkspace.shared.frontmostApplication
        let frontPID = front.flatMap { app in
            app.bundleIdentifier == bundleID && idle.contains { $0.pid == app.processIdentifier }
                ? app.processIdentifier : nil
        }
        guard let pid = frontPID ?? preferred(in: idle, bundleID: bundleID)?.pid else { return nil }
        let sameProcess = idle.lazy.filter { $0.pid == pid }
        let focused = self.services.control.focusedWindow(of: AXUIElementCreateApplication(pid))
            .flatMap { element in sameProcess.first { $0.sameWindow(as: element) } }
        if let focused, focused.isEligibleForCapture { return focused }
        return sameProcess.first { $0 !== focused && $0.isEligibleForCapture }
            ?? idle.first { $0.pid != pid && $0.isEligibleForCapture }
    }

    func remember(_ session: StashSession) {
        preferenceSequence &+= 1
        session.preferredOrder = preferenceSequence
    }

    func preferred(in group: [StashSession], bundleID: String) -> StashSession? {
        let candidates = group.lazy.filter { $0.bundleID == bundleID }
        if let last = candidates.max(by: { $0.preferredOrder < $1.preferredOrder }), last.preferredOrder != 0 {
            return last
        }
        return candidates.first(where: \.isCollapsed) ?? candidates.first
    }

    private func pruneAppObservers(_ observedApps: [pid_t: NSRunningApplication]) {
        for (pid, registration) in appObservers where observedApps[pid]?.isEqual(registration.app) != true {
            removeAppObserver(pid)
        }
    }

    private func removeAppObserver(_ pid: pid_t) {
        guard let registration = appObservers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), registration.source, .defaultMode)
    }

    private func stopObservingAppFocus() {
        if StashEngineFocusRelay.shared.engine === self { StashEngineFocusRelay.shared.engine = nil }
        for pid in Array(appObservers.keys) { removeAppObserver(pid) }
    }

    private func teardownObservers() {
        spaceRebuildGeneration += 1
        deferredSpaceRebuildGeneration = nil
        if let mouseDownMonitor { NSEvent.removeMonitor(mouseDownMonitor) }
        if let mouseUpMonitor { NSEvent.removeMonitor(mouseUpMonitor) }
        if let localMouseDown { NSEvent.removeMonitor(localMouseDown) }
        if let localMouseUp { NSEvent.removeMonitor(localMouseUp) }
        if let mouseMoveMonitor { NSEvent.removeMonitor(mouseMoveMonitor) }
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        if let localKeyboardMonitor { NSEvent.removeMonitor(localKeyboardMonitor) }
        keyboardMonitor = nil
        localKeyboardMonitor = nil
        commandTabIntent = CommandTabIntent()
        hiddenPIDs.removeAll()
        unhiddenAt.removeAll()
        StashOwnedActivation.reset()
        StashFocusReturn.reset()
        mouseMoveMonitor = nil
        approachTargetID = nil
        approachSuppressedIDs.removeAll()
        if let eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetCurrent(), eventTapSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        eventTap = nil
        eventTapSource = nil
        StashEngineMouseRelay.shared.eventTap = nil
        mouseDownMonitor = nil
        mouseUpMonitor = nil
        localMouseDown = nil
        localMouseUp = nil
        captureGesture = nil
        lastAcceptedMouse = nil
        StashEngineMouseRelay.shared.engine = nil
        syncTimer?.invalidate()
        minimizeTimer?.invalidate()
        syncTimer = nil
        minimizeTimer = nil
        syncTimerInterval = 0
        minimizeTimerInterval = 0
        deferredRescues = []
        hotkeys.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        screenSets.invalidate()
    }

    private func recordLiveScreenSetPlacement(of session: StashSession) {
        screenSets.recordPlacement(of: session, sessions: sessions)
    }

    private func activationKind(for pid: pid_t, bundleID: String,
                                observedCommandTab: Bool, now: TimeInterval) -> AppActivationKind {
        func wasHidden() -> Bool {
            hiddenPIDs.remove(pid) != nil || unhiddenAt[pid].map { (0...0.8).contains(now - $0) } == true
        }
        guard StashDock.hasRecentClick() else {
            if wasHidden() {
                return .hideApp
            }
            return observedCommandTab ? .commandTab : .unknown
        }
        let clicked = StashDock.clickedBundleID()
        let windowTitle = StashDock.clickedWindowTitle()
        if let windowTitle, !windowTitle.isEmpty {
            guard StashDock.bindThumbnail(to: bundleID, pid: pid) else { return .unknown }
            return .dockWindowThumbnail
        }
        if wasHidden() {
            StashDock.consumeRecentClick()
            return .hideApp
        }
        if clicked == bundleID {
            StashDock.consumeRecentClick()
            return .dockAppIcon
        }
        if clicked == nil, StashDock.isDockPoint(NSEvent.mouseLocation) {
            StashDock.consumeRecentClick()
            return .fileDropOrNotification
        }
        return observedCommandTab ? .commandTab : .unknown
    }

    private func applyActivation(
        _ decision: StashActivationDecision,
        bundleID: String,
        group: [StashSession]
    ) {
        switch decision {
        case .doNotOpenStash:
            return
        case .openMostRecent:
            let collapsed = group.filter { $0.acceptsPresentationRequests && !$0.desiredPresentationIsExpanded }
            guard let session = preferred(in: collapsed, bundleID: bundleID) else { return }
            session.expandFromDock()
            remember(session)
        case .openOnPointerDisplay:
            guard let displayID = pointerDisplayID() else { return }
            let matches = group.filter { $0.isManaged && $0.displayID == displayID }
            guard !matches.isEmpty else { return }
            applyPresentationCommand(matches, expanded: true, source: .dock)
        case .openAllStashes:
            applyPresentationCommand(group, expanded: true, source: .dock)
        case .openThumbnail:
            guard let title = StashDock.clickedWindowTitle() else { return }
            let candidates = group.compactMap { session -> DockThumbnailCandidate? in
                guard let number = session.windowID,
                      let name = StashAX.string(session.windowElement, kAXTitleAttribute as String) else { return nil }
                return DockThumbnailCandidate(windowID: number, title: name, isManaged: session.isManaged,
                    isCollapsed: !session.desiredPresentationIsExpanded,
                    systemMinimize: session.presentation == .systemMinimize)
            }
            guard candidates.count == group.count,
                  let number = DockThumbnailPolicy.fallbackWindow(title: title, candidates: candidates) else { return }
            StashDock.consumeRecentClick()
            group.first { $0.windowID == number }?.expandFromDock()
        }
    }

    private func pointerDisplayID() -> String? {
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let screen = screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return nil }
        return DisplayCatalog.identifier(for: screen, screens: screens)
    }
}

/// A rail, beacon, or shortcut reveal activates the subject app. That
/// activate must not run the Dock / Cmd-Tab all-stashed policy.
enum StashOwnedActivation {
    private static var ledger = OwnedActivationLedger()

    static func note(_ pid: pid_t) {
        ledger.note(pid: pid, now: ProcessInfo.processInfo.systemUptime)
    }

    static func consume(_ pid: pid_t, now: TimeInterval) -> Bool {
        ledger.consume(pid: pid, now: now)
    }

    static func reset() { ledger = OwnedActivationLedger() }
}

/// AX observer callbacks cannot capture `self` without a stable hop.
private final class StashEngineMouseRelay {
    static let shared = StashEngineMouseRelay()
    weak var engine: StashEngine?
    var eventTap: CFMachPort?

    func reenableEventTap() {
        guard let eventTap else { return }
        CGEvent.tapEnable(tap: eventTap, enable: true)
    }
}

private final class StashEngineFocusRelay {
    static let shared = StashEngineFocusRelay()
    weak var engine: StashEngine?
}
