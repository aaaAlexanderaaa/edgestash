import AppKit
import EdgeStashLogic

/// Owns the ordering between input, discovery, screen-set recovery, and presentation.
final class StashEngine {
    private let services: PlatformServices
    private let environmentGate: EnvironmentGate
    private let settings: SettingsRepository
    private let displays: DisplayEnvironment
    private let screenSets: ScreenSetCoordinator
    private let hotkeys = StashHotkeys()
    private let merged: StashMergeCoordinator
    let inventory: WindowInventoryService
    private let input = InputMonitorService()
    private let capture: CaptureGestureController
    private let activation: AppActivationRouter
    private let seam: SeamApproachController
    private var sessions: [StashSession] { inventory.sessions }
    private weak var temporarySession: StashSession?
    private var deferredRescues: [StashRescue.Deferred] = []
    private var spaceRebuildGeneration = 0
    private var deferredSpaceRebuildGeneration: Int?
    private var presentationCommandSequence: UInt = 0
    private var syncTimer: Timer?
    private var syncTimerInterval: TimeInterval = 0
    private var minimizeTimer: Timer?
    private var minimizeTimerInterval: TimeInterval = 0
    private(set) var isRunning = false

    init(services: PlatformServices = .live, environmentGate: EnvironmentGate = EnvironmentGate(),
         mergeCoordinator: StashMergeCoordinator? = nil, settings: SettingsRepository = .shared,
         displays: DisplayEnvironment = .shared) {
        self.services = services
        self.environmentGate = environmentGate
        self.settings = settings
        self.displays = displays
        screenSets = ScreenSetCoordinator(environmentGate: environmentGate)
        merged = mergeCoordinator ?? StashMergeCoordinator(clock: services.clock)
        inventory = WindowInventoryService(services: services, environmentGate: environmentGate)
        capture = CaptureGestureController(inventory: inventory, input: input, settings: settings, services: services)
        activation = AppActivationRouter(inventory: inventory, input: input, control: services.control)
        seam = SeamApproachController(inventory: inventory, input: input, merged: merged,
                                     displays: displays, environmentGate: environmentGate)
    }

    deinit { if isRunning { shutdown() } }

    func start(recoveryReason: String) {
        guard !isRunning, AccessibilityGrant.isTrusted(prompt: false) else { return }
        isRunning = true
        StashAX.configureDefaultTimeout(0.5)
        StashDiagnostics.record("engine.start")
        deferredRescues = StashRescue.recoverPending(reason: recoveryReason)
        displays.refreshCache()
        wireServices()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screenParametersWillChange),
                           name: DisplayEnvironment.willChangeTopology, object: displays)
        center.addObserver(self, selector: #selector(screenParametersDidChange),
                           name: DisplayEnvironment.didChangeTopology, object: displays)
        center.addObserver(self, selector: #selector(preferencesChanged(_:)), name: PreferenceSignal.didChange, object: settings)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        screenSets.captureBaseline { [weak self] in self?.sessions ?? [] }
        screenSets.onSettled = { [weak self] in self?.screenSetSettled(validateBindings: $0) }
        if !deferredRescues.isEmpty, !displays.geometries.isEmpty {
            screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
        }
        inventory.start()
        activation.start()
        capture.start()
        seam.start()
        input.start()
        hotkeys.start()
        inventory.syncSessions()
        updatePollingCadence()
    }

    private func wireServices() {
        activation.onOpenGroup = { [weak self] in self?.applyPresentationCommand($0, expanded: true, source: .dock) }
        activation.onLaunch = { [weak self] in self?.recoverAfterLaunch($0) }
        capture.onMouseUp = { [weak self] in
            guard let self else { return }
            self.seam.reevaluate(rearm: true)
            self.sessions.forEach { $0.rearmMarkerHoverAfterMouseUp() }
            self.merged.rearmHoverAfterMouseUp()
        }
        hotkeys.onAppShortcut = { [weak self] bundleID in self?.handleAppShortcut(bundleID) }
        hotkeys.onTemporaryShortcut = { [weak self] in self?.handleTemporaryShortcut() }
        merged.onPointerActivity = { [weak self] in self?.seam.reevaluate() }
        inventory.onTrustLost = { [weak self] in self?.suspendTrustLost() }
        inventory.onRunningPIDs = { [weak self] in self?.activation.prune($0) }
        inventory.onSync = { [weak self] in self?.reconcile() }
        inventory.onControlUnavailable = { [weak self] in self?.screenSets.waitForControl(of: $0); self?.updatePollingCadence() }
        inventory.onControlReady = { [weak self] in self?.screenSets.controlBecameReady($0); self?.updatePollingCadence() }
        inventory.onSessionDiscovered = { [weak self] in self?.screenSets.controlBecameReady($0) }
        inventory.onPendingWriteChanged = { [weak self] in self?.updatePollingCadence() }
        inventory.onSessionEnded = { [weak self] session, _ in
            guard let self else { return }
            self.seam.remove(session.mergeID)
            if self.temporarySession === session { self.temporarySession = nil }
            self.reconcile()
        }
        inventory.onSessionChanged = { [weak self] session in
            guard let self else { return }
            self.reconcile()
            if session.isManaged { self.screenSets.recordPlacement(of: session, sessions: self.sessions) }
        }
        inventory.onSessionCollapsed = { [weak self] session in
            guard let self else { return }
            self.seam.suppress(session.mergeID)
            self.screenSets.recordPlacement(of: session, sessions: self.sessions)
            self.seam.reevaluate()
            self.updatePollingCadence()
        }
        inventory.onSessionExpanded = { [weak self] _ in self?.seam.updateDemand(); self?.updatePollingCadence() }
        inventory.onPresentationRequested = { [weak self] in self?.merged.notePresentationRequest($0, request: $1) }
        inventory.onSeamMarkerActivity = { [weak self] _ in self?.seam.reevaluate() }
    }

    private func reconcile() {
        guard isRunning else { return }
        merged.reconcile(sessions: sessions)
        seam.reevaluate()
        updatePollingCadence()
    }

    private func screenSetSettled(validateBindings: Bool) {
        guard isRunning else { return }
        displays.refreshCache()
        let current = sessions
        current.forEach { $0.resumeAfterScreenSetChange() }
        if validateBindings {
            inventory.syncSessions { [weak self] in
                guard let self, !self.displays.geometries.isEmpty, !self.deferredRescues.isEmpty else { return }
                let pending = self.deferredRescues
                self.deferredRescues.removeAll()
                self.deferRescues(StashRescue.recoverPending(reason: "desktop-ready", liveHolds: self.liveRescueHolds(), resuming: pending))
            }
            guard isRunning else { return }
        }
        if deferredSpaceRebuildGeneration == spaceRebuildGeneration, !environmentGate.state.blocksUserGeometry {
            rebuildSpaceMarkers()
        }
        seam.resetTarget()
        current.filter(\.isCollapsed).forEach { seam.suppress($0.mergeID) }
        reconcile()
    }

    func suspendTrustLost() {
        guard isRunning else { return }
        StashDiagnostics.record("engine.trust-lost")
        stop(.accessibilityLost)
    }

    func shutdown() {
        guard isRunning || !sessions.isEmpty else { return }
        stop(.appQuitting)
    }

    private func stop(_ event: SessionLifecyclePolicy.Event) {
        isRunning = false
        spaceRebuildGeneration &+= 1
        deferredSpaceRebuildGeneration = nil
        capture.stop()
        seam.stop()
        activation.stop()
        input.stop()
        inventory.stopObservingAppFocus()
        inventory.endAllSessions(event)
        temporarySession = nil
        merged.tearDown()
        syncTimer?.invalidate()
        minimizeTimer?.invalidate()
        syncTimer = nil
        minimizeTimer = nil
        syncTimerInterval = 0
        minimizeTimerInterval = 0
        deferredRescues.removeAll()
        hotkeys.stop()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        screenSets.invalidate()
    }

    func noteMacWillSleep() { inventory.invalidatePendingDiscovery(); screenSets.noteWillSleep() }

    func noteMacDidWake() { screenSets.noteDidWake { [weak self] in self?.sessions ?? [] } }

    func noteMacScreensDidWake() { screenSets.noteScreensDidWake { [weak self] in self?.sessions ?? [] } }

    func noteMacScreensDidSleep() { inventory.invalidatePendingDiscovery(); screenSets.noteScreensDidSleep() }

    @objc private func screenParametersWillChange() { inventory.invalidatePendingDiscovery(); screenSets.beginQuiet() }

    @objc private func screenParametersDidChange() {
        guard isRunning else { return }
        screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
    }

    @objc private func preferencesChanged(_ notification: Notification) {
        guard isRunning, let domains = notification.userInfo?["domains"] as? Set<PreferenceChangeDomain> else { return }
        if domains.contains(.shortcuts) || domains.contains(.apps) { hotkeys.reload() }
        if domains.contains(.apps) {
            inventory.syncSessions()
        } else if domains.contains(.general) || domains.contains(.displays) {
            merged.reconcile(sessions: sessions)
            seam.reevaluate()
        }
    }

    @objc private func spaceDidChange() {
        guard isRunning else { return }
        inventory.invalidatePendingDiscovery()
        // Releasing merge suppression can show an individual marker immediately.
        for session in sessions where SpaceChangePolicy.shouldHideMarkerDuringSpaceTransition(
            presentation: session.presentation, isCollapsed: session.isCollapsed
        ) {
            session.hideMarkerForSpaceChange()
        }
        merged.resetForSpaceChange(sessions: sessions)
        sessions.forEach { $0.cancelHoverReveal() }
        sessions.forEach { $0.cancelPendingSpaceReveal() }
        seam.resetTarget()
        sessions.forEach { $0.leaveStashIfFullScreened() }
        for session in sessions where session.presentation == .systemMinimize && session.isCollapsed {
            session.refreshSeamSpaceAvailability()
            if let restoreFrame = session.restoreFrame {
                session.showMarker(windowQuartz: restoreFrame)
            }
        }
        spaceRebuildGeneration += 1
        let generation = spaceRebuildGeneration
        services.clock.scheduleMain(after: SpaceChangePolicy.rebuildDelay) { [weak self] in
            guard let self, self.spaceRebuildGeneration == generation else { return }
            guard !self.environmentGate.state.blocksUserGeometry else {
                self.deferredSpaceRebuildGeneration = generation
                return
            }
            self.sessions.forEach { $0.leaveStashIfFullScreened() }
            self.rebuildSpaceMarkers()
            self.merged.reconcile(sessions: self.sessions)
            self.seam.reevaluate()
        }
    }

    private func rebuildSpaceMarkers() {
        deferredSpaceRebuildGeneration = nil
        lazy var windows = self.services.surface.onScreenWindows()
        for session in sessions {
            session.refreshMarkerAfterSpaceChange { windowID, pid in
                guard let windows else { return true }
                return WindowSurfacePolicy.onScreenBounds(windowID: windowID, pid: pid, in: windows) != nil
            }
        }
    }

    func expandAllStashes() {
        guard isRunning, !self.environmentGate.state.blocksUserGeometry else { return }
        applyShowAll(to: sessions)
    }

    func applyShowAll(to sessions: [StashSession]) {
        applyPresentationCommand(sessions, expanded: true, source: .showAll)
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
                self?.inventory.syncSessions()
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

    private func recoverAfterLaunch(_ app: NSRunningApplication) {
        if let bundleID = app.bundleIdentifier,
           SessionLifecyclePolicy.shouldRecoverOnSubjectLaunch(
               launchedBundleID: bundleID,
               pendingSubjectBundleIDs: Set(Preferences.shared.rescueDossiers.map(\.subject.bundleID))
           ) {
            if environmentGate.state.isQuiet || environmentGate.state.isReconfiguringDisplays {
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

    private func handleAppShortcut(_ bundleID: String) {
        inventory.discoverEnabledWindows(bundleID: bundleID)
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
        ), let idle = inventory.preferredIdle(in: group, bundleID: bundleID) {
            let succeeded = idle.captureNearestAllowed()
            idle.diagnose("shortcut.capture-idle", ["succeeded": succeeded])
            if succeeded { inventory.remember(idle) }
            merged.reconcile(sessions: sessions)
            return
        }
        switch Preferences.shared.chordScope(for: bundleID) {
        case .allManagedWindows:
            applyPresentationCommand(group, source: .shortcut)
        case .recentWindow:
            let eligible = group.filter(\.acceptsPresentationRequests)
            if let target = inventory.preferred(in: eligible, bundleID: bundleID) {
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
        if let temporarySession, temporarySession.isManaged { temporarySession.toggleFromShortcut(); return }
        guard let front = NSWorkspace.shared.frontmostApplication,
              TemporaryShortcutPolicy.canBegin(
                frontBundleID: front.bundleIdentifier,
                selfBundleID: Bundle.main.bundleIdentifier,
                isRegular: front.activationPolicy == .regular
              ),
              let bundleID = front.bundleIdentifier else {
            return
        }
        guard let session = inventory.discover(app: front, bundleID: bundleID,
                                     forTemporaryShortcut: true).focusedSession else { return }
        if session.isIdle {
            guard session.captureNearestAllowed() else { return }
            inventory.remember(session)
        } else {
            session.toggleFromShortcut()
        }
        if !Preferences.shared.stashActive(bundleID: bundleID) {
            session.markTemporary()
            inventory.watchFocusedWindow(app: session.application, appElement: session.appElement)
        }
        temporarySession = session
        merged.reconcile(sessions: sessions)
    }

}
