import AppKit
import EdgeStashLogic

/// Owns the ordering between input, discovery, screen-set recovery, and presentation.
final class StashEngine {
    private let services: PlatformServices
    let environmentGate: EnvironmentGate
    let settings: SettingsRepository
    private let displays: DisplayEnvironment
    private let screenSets: ScreenSetCoordinator
    private let hotkeys = StashHotkeys()
    let inventory: WindowInventoryService
    private let input = InputMonitorService()
    private let capture: CaptureGestureController
    private let activation: AppActivationRouter
    let seam: SeamApproachController
    private var sessions: [StashSession] { inventory.sessions }
    private var launchRescue: StashRescue
    private var deferredRescues: [StashRescue.Deferred] = []
    private var spaceRebuildGeneration = 0
    private var deferredSpaceRebuildGeneration: Int?
    private var presentationCommandSequence: UInt = 0
    private var syncTimer: Timer?
    private var syncTimerInterval: TimeInterval = 0
    private var minimizeTimer: Timer?
    private var minimizeTimerInterval: TimeInterval = 0
    private(set) var isRunning = false
    var pinRevisions: [String: UInt] = [:]
    @MainActor lazy var featureHost = FeatureHost(
        specs: FeatureCatalog.allSpecs, factories: FeatureCatalog.factories(inventory: inventory, seam: seam, clock: services.clock, claimShake: { [weak capture] in capture?.claimShakeDrag() }),
        input: input, presentation: PresentationHost(),
        snapshots: { [weak self] in self?.inventory.snapshots(includeMetadata: $0) ?? [] },
        perform: { [weak self] in self?.send($0) }, settings: settings, displays: displays,
        finishingMenuItems: FeatureCatalog.finishingMenuItems, finishingSettingsView: FeatureCatalog.finishingSettingsView)
    private func featureEvent(_ event: EngineEvent) {
        guard isRunning else { return }
        MainActor.assumeIsolated { featureHost.handle(event) }
    }
    func send(_ command: EngineCommand) {
        guard isRunning, !environmentGate.state.blocksUserGeometry else { return }
        command.execute(in: self)
    }

    init(services: PlatformServices = .live, environmentGate: EnvironmentGate = EnvironmentGate(),
         settings: SettingsRepository = .shared,
         displays: DisplayEnvironment = .shared) {
        self.services = services
        self.environmentGate = environmentGate
        self.settings = settings
        self.displays = displays
        launchRescue = StashRescue(services: services)
        screenSets = ScreenSetCoordinator(environmentGate: environmentGate)
        inventory = WindowInventoryService(services: services, environmentGate: environmentGate, settings: settings)
        capture = CaptureGestureController(inventory: inventory, input: input, settings: settings, services: services)
        activation = AppActivationRouter(inventory: inventory, input: input, control: services.control)
        seam = SeamApproachController(inventory: inventory, input: input,
                                     displays: displays, environmentGate: environmentGate)
    }

    deinit { if isRunning { shutdown() } }

    func start(recoveryReason: String) {
        guard !isRunning, AccessibilityGrant.isTrusted(prompt: false) else { return }
        isRunning = true
        StashAX.configureDefaultTimeout(0.5)
        StashDiagnostics.record("engine.start")
        deferredRescues = launchRescue.recoverPending(reason: recoveryReason)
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
        if deferredRescues.contains(where: { $0.readback == nil }), !displays.geometries.isEmpty {
            screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
        }
        MainActor.assumeIsolated { featureHost.reconcile(desired: settings.document.enabledLabs) }
        inventory.start()
        activation.start()
        capture.start()
        seam.start()
        input.start()
        hotkeys.start(document: settings.document)
        inventory.syncSessions()
        updatePollingCadence()
    }
    private func wireServices() {
        activation.onFocusChanged = { [weak self] in self?.featureEvent(.focusChanged) }
        seam.featureSegments = { [weak self] in MainActor.assumeIsolated { self?.featureHost.seamApproachSegments() ?? [] } }
        activation.onOpenGroup = { [weak self] in self?.applyPresentationCommand($0, expanded: true, source: .dock) }
        activation.onLaunch = { [weak self] in self?.recoverAfterLaunch($0) }
        capture.pocketIsActive = { [weak self] in MainActor.assumeIsolated {
            self?.featureHost.isActive(FeatureCatalog.insetPocket.id) == true } }
        capture.onMouseUp = { [weak self] in
            guard let self else { return }
            self.seam.reevaluate(rearm: true)
            self.sessions.forEach { $0.rearmMarkerHoverAfterMouseUp() }
        }
        hotkeys.onAppShortcut = { [weak self] bundleID in self?.handleAppShortcut(bundleID) }
        hotkeys.onEscape = { [weak self] in self?.dismissFocusedPeek(in: NSWorkspace.shared.frontmostApplication) }
        hotkeys.onExpandAllShortcut = { [weak self] in self?.send(.expandAll) }
        hotkeys.prepareTemporaryShortcut = { [weak self] in
            guard let self else { return nil }
            guard self.isRunning, !self.environmentGate.state.blocksUserGeometry else {
                StashDiagnostics.recordFailure(
                    category: .shortcutFailed,
                    event: "shortcut.one-off-rejected",
                    reason: self.isRunning ? "environmentBlocked" : "engineStopped"
                )
                return nil
            }
            guard let app = NSWorkspace.shared.frontmostApplication else {
                StashDiagnostics.recordFailure(
                    category: .shortcutFailed,
                    event: "shortcut.one-off-rejected",
                    reason: "noFrontmostApp"
                )
                return nil
            }
            guard let locked = self.inventory.lockFocusedWindow(in: app) else {
                StashDiagnostics.recordFailure(
                    category: .shortcutFailed,
                    event: "shortcut.one-off-rejected",
                    reason: "focusWindowUnreadable",
                    appBundleID: app.bundleIdentifier
                )
                return nil
            }
            return { [weak self] in self?.stashFocusedWindow(locked, edge: nil, oneOff: true) }
        }
        inventory.onTrustLost = { [weak self] in self?.suspendTrustLost() }
        inventory.onRunningPIDs = { [weak self] in self?.activation.prune($0) }
        inventory.onSync = { [weak self] in self?.reconcile() }
        inventory.onControlUnavailable = { [weak self] in self?.screenSets.waitForControl(of: $0); self?.updatePollingCadence() }
        inventory.onControlReady = { [weak self] in self?.screenSets.controlBecameReady($0); self?.updatePollingCadence() }
        inventory.onSessionDiscovered = { [weak self] in self?.screenSets.controlBecameReady($0) }
        inventory.onPendingWriteChanged = { [weak self] in self?.updatePollingCadence() }
        inventory.onSessionEnded = { [weak self] session, _ in
            guard let self else { return }
            self.pinRevisions[session.mergeID] = nil
            self.seam.remove(session.mergeID)
            self.reconcile(.sessionEnded(session.mergeID))
        }
        inventory.onSessionChanged = { [weak self] session in
            guard let self else { return }
            self.reconcile(.sessionChanged(session.mergeID))
            if session.isManaged { self.screenSets.recordPlacement(of: session, sessions: self.sessions) }
        }
        inventory.onSessionCollapsed = { [weak self] session in
            guard let self else { return }
            if session.needsSeamApproach { self.seam.suppress(session.mergeID) }
            self.featureEvent(.sessionCollapsed(session.mergeID))
            self.screenSets.recordPlacement(of: session, sessions: self.sessions)
            self.seam.reevaluate()
            self.updatePollingCadence()
        }
        inventory.onSessionExpanded = { [weak self] session in
            guard let self else { return }
            if self.pinRevisions.removeValue(forKey: session.mergeID) != nil, !session.isPinned { session.togglePin() }
            self.featureEvent(.sessionExpanded(session.mergeID))
            self.seam.updateDemand(); self.updatePollingCadence()
        }
        inventory.onPresentationRequested = { [weak self] session, request in
            if self?.pinRevisions[session.mergeID] != session.presentationRequests.revision { self?.pinRevisions[session.mergeID] = nil }
            self?.featureEvent(.presentationRequested(session.mergeID, request))
        }
        inventory.onSeamMarkerActivity = { [weak self] _ in self?.seam.reevaluate() }
    }

    private func reconcile(_ event: EngineEvent = .reconcile) {
        guard isRunning else { return }
        featureEvent(event)
        let suppressed = MainActor.assumeIsolated { featureHost.suppressedMarkerSessionIDs() }
        for session in sessions { session.setMarkerSuppressed(suppressed.contains(session.mergeID)) }
        seam.reevaluate()
        updatePollingCadence()
    }

    private func screenSetSettled(validateBindings: Bool) {
        guard isRunning else { return }
        displays.refreshCache()
        MainActor.assumeIsolated { featureHost.reconcile(desired: settings.document.enabledLabs) }
        let current = sessions
        current.forEach { $0.resumeAfterScreenSetChange() }
        if validateBindings {
            inventory.syncSessions { [weak self] in
                guard let self, !self.displays.geometries.isEmpty else { return }
                self.resumeRescues(desktopReady: true)
            }
            guard isRunning else { return }
        }
        if deferredSpaceRebuildGeneration == spaceRebuildGeneration, !environmentGate.state.blocksUserGeometry {
            rebuildSpaceMarkers()
        }
        seam.resetTarget()
        current.filter(\.isCollapsed).forEach { seam.suppress($0.mergeID) }
        reconcile(.screenSetSettled)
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
        MainActor.assumeIsolated {
            featureHost.shutdown()
            featureHost.presentation.dismissAll(reason: event == .accessibilityLost ? .trustLoss : .termination)
        }
        pinRevisions.removeAll()
        spaceRebuildGeneration &+= 1
        deferredSpaceRebuildGeneration = nil
        capture.stop()
        seam.stop()
        activation.stop()
        input.stop()
        inventory.stopObservingAppFocus()
        inventory.endAllSessions(event)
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

    private func suspendFeatures() {
        guard isRunning else { return }
        MainActor.assumeIsolated { featureHost.shutdown(); featureHost.presentation.dismissAll(reason: .engineSuspended) }
    }
    func noteMacWillSleep() { suspendFeatures(); inventory.invalidatePendingDiscovery(); screenSets.noteWillSleep() }

    func noteMacDidWake() { screenSets.noteDidWake { [weak self] in self?.sessions ?? [] } }

    func noteMacScreensDidWake() { screenSets.noteScreensDidWake { [weak self] in self?.sessions ?? [] } }

    func noteMacScreensDidSleep() { suspendFeatures(); inventory.invalidatePendingDiscovery(); screenSets.noteScreensDidSleep() }

    @objc private func screenParametersWillChange() { inventory.invalidatePendingDiscovery(); screenSets.beginQuiet() }

    @objc private func screenParametersDidChange() {
        guard isRunning else { return }
        screenSets.noteTopologyChanged { [weak self] in self?.sessions ?? [] }
    }

    @objc private func preferencesChanged(_ notification: Notification) {
        guard isRunning, let domains = notification.userInfo?["domains"] as? Set<PreferenceChangeDomain> else { return }
        let labsChanged = domains.contains { if case .labs = $0 { return true }; return false }
        if labsChanged { MainActor.assumeIsolated {
            featureHost.reconcile(desired: settings.document.enabledLabs, allowActivation: !environmentGate.state.blocksUserGeometry)
        } }
        let event = EngineEvent.preferencesChanged(domains)
        if labsChanged || domains.contains(.general) || domains.contains(.displays) { reconcile(event) }
        else { featureEvent(event) }
        if domains.contains(.shortcuts) || domains.contains(.apps) { hotkeys.reload(document: settings.document) }
        if domains.contains(.apps) {
            inventory.syncSessions()
        }
    }

    @objc private func spaceDidChange() {
        guard isRunning else { return }
        inventory.invalidatePendingDiscovery()
        MainActor.assumeIsolated { featureHost.presentation.dismissAll(reason: .spaceChanged) }
        // Releasing merge suppression can show an individual marker immediately.
        for session in sessions where SpaceChangePolicy.shouldHideMarkerDuringSpaceTransition(
            presentation: session.presentation, isCollapsed: session.isCollapsed
        ) {
            session.hideMarkerForSpaceChange()
        }
        featureEvent(.spaceWillChange)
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
        featureEvent(.spaceDidSettle)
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
            || deferredRescues.contains { $0.readback != nil }
        let hasCollapsedSeam = sessions.contains { $0.usingSharedMinimize && $0.isCollapsed }
        let hasIdleDebt = sessions.contains(where: \.needsIdleVisibilityReconciliation)
        let desiredMinimize: TimeInterval = hasPending || hasCollapsedSeam ? 0.5 : (hasIdleDebt ? 4.0 : 0)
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
        guard isRunning, !environmentGate.state.blocksUserGeometry else { return }
        resumeRescues(desktopReady: false)
        let now = services.clock.now
        var spaces = SeamSpaceObservationBatch()
        for session in sessions where session.needsIdleVisibilityReconciliation {
            _ = session.reconcileIdleVisibilityDebt()
        }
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
        guard isRunning, let bundleID = app.bundleIdentifier else { return }
        let candidates = launchRescue.records().filter { dossier in
            dossier.subject.bundleID == bundleID && !deferredRescues.contains { $0.dossier == dossier }
        }
        guard SessionLifecyclePolicy.shouldRecoverOnSubjectLaunch(
            launchedBundleID: bundleID, pendingSubjectBundleIDs: Set(candidates.map(\.subject.bundleID))
        ) else { return }
        deferredRescues += candidates.map { StashRescue.Deferred(dossier: $0) }
        // Quartz can still report the screen that is being removed.
        resumeRescues(desktopReady: true, subjectBundleID: bundleID)
    }

    private func resumeRescues(desktopReady: Bool, subjectBundleID: String? = nil) {
        guard isRunning, !environmentGate.state.blocksUserGeometry else { return }
        let pending = deferredRescues.filter {
            ($0.readback == nil) == desktopReady
                && (subjectBundleID == nil || $0.dossier.subject.bundleID == subjectBundleID)
        }
        guard !pending.isEmpty else { return }
        deferredRescues.removeAll { item in pending.contains { $0.dossier == item.dossier } }
        let reason = subjectBundleID != nil ? "app-launch" : (desktopReady ? "desktop-ready" : "readback")
        deferredRescues += launchRescue.recoverPending(reason: reason, subjectBundleID: subjectBundleID,
            liveHolds: liveRescueHolds(), resuming: pending)
        updatePollingCadence()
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
        if group.isEmpty {
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.app-empty",
                reason: "noAppWindows",
                appBundleID: bundleID
            )
            return
        }
        if AppShortcutPolicy.shouldCaptureIdleFrontWindow(
            hasIdleWindow: group.contains(where: \.isIdle),
            hasManagedWindow: group.contains(where: \.isManaged)
        ) {
            if let idle = inventory.preferredIdle(in: group, bundleID: bundleID) {
                let succeeded = idle.captureNearestAllowed()
                idle.diagnose("shortcut.capture-idle", ["succeeded": succeeded])
                if succeeded {
                    inventory.remember(idle)
                } else {
                    StashDiagnostics.recordFailure(
                        category: .shortcutFailed,
                        event: "shortcut.capture-idle-failed",
                        reason: "captureNearestAllowedFailed",
                        appBundleID: bundleID
                    )
                }
                reconcile()
                return
            }
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.capture-idle-failed",
                reason: "noEligibleIdleWindow",
                appBundleID: bundleID,
                details: ["idleCount": "\(group.filter(\.isIdle).count)"]
            )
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

    func applyPresentationCommand(_ group: [StashSession], expanded: Bool? = nil, source: StashRequestSource) {
        presentationCommandSequence &+= 1
        EngineCommand.present(group, expanded: expanded, source: source, commandID: presentationCommandSequence)
    }

    func diagnosticEnvironmentSnapshot() -> FailureDiagnosticEnvironmentSnapshot {
        let info = Bundle.main.infoDictionary
        return FailureDiagnosticEnvironmentSnapshot(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            buildNumber: info?["CFBundleVersion"] as? String ?? "unknown",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            accessibilityTrusted: AccessibilityGrant.isTrusted(prompt: false),
            spaceTransportAvailable: services.spaces.isAvailable,
            fallbackToMinimizeWhenClamped: Preferences.shared.fallbackToMinimizeWhenClamped,
            timedFileLoggingActive: StashDiagnostics.isTimedFileLoggingActive,
            displayCount: displays.geometries.count,
            managedSessionCount: sessions.filter(\.isManaged).count,
            hotkeysRegistered: hotkeys.registeredCount,
            hotkeysFailed: hotkeys.failedRegistrationCount,
            inputMonitorStatus: input.healthStatus,
            rescueRecordCount: Preferences.shared.rescueDossiers.count
        )
    }

}
