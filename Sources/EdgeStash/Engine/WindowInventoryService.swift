import AppKit
import ApplicationServices
import Darwin
import EdgeStashLogic

/// Session membership and observer delivery are owned by the main run loop.
final class WindowInventoryService {
    private(set) var sessions: [StashSession] = []
    private let services: PlatformServices
    private let environmentGate: EnvironmentGate
    private let settings: SettingsRepository
    private var isRunning = false
    private var preferenceSequence: UInt64 = 0
    private var discoveryGeneration: UInt = 0
    private var pendingReads: [pid_t: Progress] = [:]
    private var appObservers: [pid_t: (app: NSRunningApplication, token: AXNotificationRegistration)] = [:]
    private var deferredObserverPIDs = Set<pid_t>()

    var onTrustLost: (() -> Void)?
    var onSync: (() -> Void)?
    var onRunningPIDs: ((Set<pid_t>) -> Void)?
    var onSessionDiscovered: ((StashSession) -> Void)?
    var onSessionChanged: ((StashSession) -> Void)?
    var onSessionCollapsed: ((StashSession) -> Void)?
    var onSessionExpanded: ((StashSession) -> Void)?
    var onSessionEnded: ((StashSession, SessionLifecyclePolicy.Event) -> Void)?
    var onPresentationRequested: ((StashSession, StashPresentationRequest) -> Void)?
    var onControlUnavailable: ((StashSession) -> Void)?
    var onControlReady: ((StashSession) -> Void)?
    var onPendingWriteChanged: (() -> Void)?
    var onSeamMarkerActivity: ((StashSession) -> Void)?
    var onFocusedWindow: ((NSRunningApplication, DiscoveredWindows) -> Void)?
    var onSnapshotsChanged: (([SessionSnapshot]) -> Void)?

    struct LockedWindow {
        let app: NSRunningApplication
        let appElement: AXUIElement
        let windowElement: AXUIElement
        let bundleID: String
        let windowID: UInt32
        fileprivate let generation: UInt
    }

    private var makeFocusedSession: ((LockedWindow) -> StashSession)?

    init(services: PlatformServices, environmentGate: EnvironmentGate, settings: SettingsRepository = .shared,
         makeFocusedSession: ((LockedWindow) -> StashSession)? = nil) {
        self.settings = settings
        self.services = services
        self.environmentGate = environmentGate
        self.makeFocusedSession = makeFocusedSession
    }

    func start() { isRunning = true }

    func snapshots(includeMetadata: Bool = false) -> [SessionSnapshot] {
        sessions.map { $0.makeSnapshot(includeMetadata: includeMetadata) }
    }
    private func publishSnapshots() { onSnapshotsChanged?(snapshots()) }

    func invalidatePendingDiscovery() {
        discoveryGeneration &+= 1
        for work in pendingReads.values { work.cancel() }
        pendingReads.removeAll()
    }

    func syncSessions(afterValidation: (() -> Void)? = nil) {
        guard isRunning else { return }
        guard AccessibilityGrant.isTrusted(prompt: false) else {
            onTrustLost?()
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
        onRunningPIDs?(pids)
        var doomed: [(StashSession, SessionLifecyclePolicy.Event)] = []
        for session in sessions {
            let stashActive = admitsPassiveWindows(of: session.application, bundleID: session.bundleID)
            let listed = runningApps.first { $0.processIdentifier == session.pid }
            let app = listed ?? NSRunningApplication(processIdentifier: session.pid)
            let exists: Bool?
            if listed != nil { exists = true }
            else if kill(session.pid, 0) == 0 { exists = true }
            else { exists = errno == ESRCH ? false : errno == EPERM ? true : nil }
            let bundleMatches = app?.bundleIdentifier.map { $0 == session.bundleID }
            let launchMatches = session.processLaunchDate.flatMap { recorded in app?.launchDate.map { $0 == recorded } }
            let processGone = WindowRecoveryPolicy.processConfirmedGone(
                exists: exists, terminated: session.application.isTerminated || app?.isTerminated == true,
                bundleMatches: bundleMatches, launchMatches: launchMatches
            )
            if let event = SessionLifecyclePolicy.syncEndEvent(
                stashActive: stashActive, isTemporary: session.isTemporary,
                processStillRunning: !processGone, windowConfirmedGone: false
            ) {
                doomed.append((session, event))
            }
        }
        endSessions(doomed)
        var observedApps: [pid_t: NSRunningApplication] = [:]
        for app in runningApps {
            guard let bundleID = app.bundleIdentifier,
                  !app.isTerminated,
                  observesWindows(of: app, bundleID: bundleID) else {
                continue
            }
            observedApps[app.processIdentifier] = app
        }
        scheduleScans(Array(observedApps.values), afterValidation: afterValidation)
        pruneAppObservers(observedApps)
        onSync?()
    }

    private func scheduleScans(_ apps: [NSRunningApplication], afterValidation: (() -> Void)?) {
        if afterValidation != nil { invalidatePendingDiscovery() }
        let generation = discoveryGeneration
        let group = afterValidation.map { _ in DispatchGroup() }
        for app in apps {
            guard let bundleID = app.bundleIdentifier else { continue }
            // Never spend a routine discovery slot between an owned write
            // and its confirmation. Explicit wake/repair validation still runs.
            if group == nil && shouldYieldRoutineScan(of: app) { continue }
            scheduleDiscovery(app: app, bundleID: bundleID, group: group)
        }
        if let group, let afterValidation {
            group.notify(queue: .main) { [weak self] in
                guard let self, self.isRunning, self.discoveryGeneration == generation,
                      !self.environmentGate.state.blocksUserGeometry else { return }
                guard AccessibilityGrant.isTrusted(prompt: false) else { self.onTrustLost?(); return }
                afterValidation()
            }
        }
    }

    private func admitsPassiveWindows(of app: NSRunningApplication, bundleID: String) -> Bool {
        app.activationPolicy == .regular && settings.document.admitsAppShortcut(bundleID)
    }

    func observesWindows(of app: NSRunningApplication, bundleID: String) -> Bool {
        app.processIdentifier > 0 && app.processIdentifier != getpid() && (admitsPassiveWindows(of: app, bundleID: bundleID)
            || sessions.contains { $0.isTemporary && $0.application.isEqual(app) })
    }

    struct DiscoveredWindows {
        var complete = false
        var focused: AXUIElement?
        var focusedSession: StashSession?
    }

    private struct Readback {
        var focused: AXUIElement?
        var numbered: [(AXUIElement, UInt32?, CGFloat)] = []
        var complete = false
        var status: AXError = .cannotComplete
        var failedRoles: [(AXUIElement, AXError)] = []
        var stalled = false

        /// An unsupported field affects one window. A blocked process or
        /// unavailable lane must not incur another timeout per sibling.
        mutating func shouldStop(_ status: AXError) -> Bool {
            if status == .cannotComplete || status == .apiDisabled {
                stalled = true
                complete = false
            }
            return stalled
        }

        mutating func checkBindings(_ known: [(AXUIElement, UInt32?)], work: Progress,
                                    role: (AXUIElement) -> AXError?) {
            for (window, _) in known {
                guard !stalled, !work.isCancelled else { return }
                // Busy is a local scheduling decision, not a broken reference.
                guard let error = role(window), error != .success else { continue }
                failedRoles.append((window, error))
                // This pass may have copied the old number before its role
                // failed. Do not let that cache rebind its own failed handle.
                numbered.removeAll { CFEqual($0.0, window) }
                complete = false
                if shouldStop(error) { return }
            }
        }
    }

    private static func readWindows(control: WindowControlPort, appElement: AXUIElement,
                                    known: [(AXUIElement, UInt32?)], trackedNumbers: Set<UInt32>?,
                                    work: Progress? = nil, discoveryPriority: Bool = false) -> Readback {
        var read = Readback()
        var pid: pid_t = 0
        guard work?.isCancelled != true, AXUIElementGetPid(appElement, &pid) == .success,
              pid > 0, pid != getpid() else { return read }
        func belongsToApp(_ element: AXUIElement) -> Bool {
            var owner: pid_t = 0
            return AXUIElementGetPid(element, &owner) == .success && owner == pid
        }
        let focused = discoveryPriority ? control.focusedWindowForDiscovery(of: appElement) : control.focusedWindow(of: appElement)
        if let focused, belongsToApp(focused) { read.focused = focused }
        guard work?.isCancelled != true else { return read }
        // A healthy one-off already owns its exact reference: no sibling scan.
        if let trackedNumbers, trackedNumbers.isSubset(of: Set(known.compactMap { $0.1 })) {
            return read
        }
        let enumeration = control.windowsResult(of: appElement)
        read.status = enumeration.status
        read.complete = enumeration.status == .success && (focused == nil || read.focused != nil)
        guard !read.shouldStop(enumeration.status) else { return read }
        let priority: AXProcessLanes.Priority = discoveryPriority ? .discovery : .interactive
        var windows = enumeration.value ?? []
        if let focused = read.focused, !windows.contains(where: { CFEqual($0, focused) }) { windows.append(focused) }
        for window in windows {
            guard work?.isCancelled != true else { return read }
            guard belongsToApp(window) else { read.complete = false; continue }
            let prior = known.first { CFEqual($0.0, window) }
            var id = prior?.1
            if id == nil {
                let number = control.windowIDResult(of: window, priority: priority)
                guard !read.shouldStop(number.status), work?.isCancelled != true else { return read }
                id = number.value
            }
            if let trackedNumbers {
                guard let id else { read.complete = false; continue }
                guard trackedNumbers.contains(id) else { continue }
            }
            let role = control.subroleResult(of: window, priority: priority)
            guard !read.shouldStop(role.status), work?.isCancelled != true else { return read }
            guard let subrole = role.value else { read.complete = false; continue }
            guard subrole == kAXStandardWindowSubrole,
                  !read.numbered.contains(where: { CFEqual($0.0, window) }) else { continue }
            if id == nil { read.complete = false }
            // A tracked one-off already owns its initial size. Minimized
            // windows can lack geometry without losing their exact identity.
            let frame = prior == nil && trackedNumbers == nil
                ? control.frameResult(of: window, priority: priority) : nil
            read.numbered.append((window, id, frame?.value?.width ?? 0))
            if let frame, read.shouldStop(frame.status) { return read }
        }
        return read
    }

    // One bounded, read-only scan per PID. A slow app never holds another
    // app's periodic scan or the main run loop; sessions never leave main.
    private func scheduleDiscovery(app: NSRunningApplication, bundleID: String, group: DispatchGroup? = nil) {
        let pid = app.processIdentifier
        guard pendingReads[pid] == nil else { return }
        group?.enter()
        let work = Progress(totalUnitCount: 1)
        pendingReads[pid] = work
        let appElement = AXUIElementCreateApplication(pid)
        let known = knownWindows(app)
        let tracked = trackedNumbers(app, bundleID: bundleID)
        let control = services.control
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var read = Self.readWindows(control: control, appElement: appElement, known: known,
                                        trackedNumbers: tracked, work: work, discoveryPriority: true)
            read.checkBindings(known, work: work, role: control.roleAlive)
            DispatchQueue.main.async { [weak self, read] in
                defer { group?.leave() }
                guard let self, self.pendingReads[pid] === work else { return }
                self.pendingReads.removeValue(forKey: pid)
                guard self.isRunning, !self.environmentGate.state.blocksUserGeometry,
                      !app.isTerminated, NSRunningApplication(processIdentifier: pid)?.isEqual(app) == true,
                      self.observesWindows(of: app, bundleID: bundleID),
                      AccessibilityGrant.isTrusted(prompt: false) else { return }
                // A validation requested while this cancelled read still held
                // the slot must not be lost until the next periodic scan.
                if work.isCancelled {
                    if let waiting = self.sessions.first(where: { $0.awaitingWindowControl && $0.application.isEqual(app) }) {
                        self.queueControlValidation(waiting)
                    }
                    return
                }
                if group == nil && self.shouldYieldRoutineScan(of: app) { return }
                for (element, status) in read.failedRoles {
                    guard let session = self.sessions.first(where: { $0.application.isEqual(app)
                        && !$0.awaitingWindowControl && $0.windowElement === element }) else { continue }
                    session.diagnose("session.role-check-failed", ["error": status.rawValue])
                    session.markWindowControlUnavailable()
                }
                _ = self.reconcile(read, app: app, bundleID: bundleID, appElement: appElement)
                self.onSync?()
            }
        }
    }

    private func knownWindows(_ app: NSRunningApplication) -> [(AXUIElement, UInt32?)] {
        sessions.filter { $0.application.isEqual(app) && !$0.awaitingWindowControl }.map { ($0.windowElement, $0.windowID) }
    }

    private func trackedNumbers(_ app: NSRunningApplication, bundleID: String) -> Set<UInt32>? {
        guard !admitsPassiveWindows(of: app, bundleID: bundleID) else { return nil }
        return Set(sessions.filter { $0.application.isEqual(app) }.compactMap(\.windowID))
    }

    /// Capture the front app's focused reference once, before any UI or feature callback.
    func lockFocusedWindow(in app: NSRunningApplication) -> LockedWindow? {
        let pid = app.processIdentifier, generation = discoveryGeneration
        guard isRunning, !environmentGate.state.blocksUserGeometry,
              pid > 0, pid != getpid(), !app.isTerminated,
              let id = app.bundleIdentifier, !id.isEmpty, id != Bundle.main.bundleIdentifier else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        guard let window = services.control.focusedWindow(of: appElement) else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
              let number = services.control.windowID(of: window), number != 0,
              isRunning, !app.isTerminated, discoveryGeneration == generation,
              !environmentGate.state.blocksUserGeometry else { return nil }
        return LockedWindow(app: app, appElement: appElement, windowElement: window,
                            bundleID: id, windowID: number, generation: generation)
    }

    enum CaptureReadiness { case ready, busy, invalidated }

    /// An advisory read only. Never queue a second capture command behind
    /// discovery. A delayed drop still needs the original process, window
    /// binding (when known) and inventory generation, then an exact AX lock.
    func captureReadiness(in app: NSRunningApplication, windowID: UInt32) -> () -> CaptureReadiness {
        let generation = discoveryGeneration, pid = app.processIdentifier
        let matching = sessions.filter { $0.pid == pid && $0.windowID == windowID }
        guard matching.count <= 1 else { return { .invalidated } }
        let original = matching.first
        let binding = original?.windowBindingGeneration, lifecycle = original?.lifecycleGeneration
        return { [weak self, weak original] in
            guard let self, self.isRunning, !app.isTerminated, app.processIdentifier == pid,
                  self.discoveryGeneration == generation, !self.environmentGate.state.blocksUserGeometry else {
                return .invalidated
            }
            if let binding, let lifecycle {
                guard let original, original.windowID == windowID, original.isIdle,
                      self.sessions.contains(where: { $0 === original }),
                      WindowRecoveryPolicy.acceptsCallback(binding: binding, currentBinding: original.windowBindingGeneration,
                          lifecycle: lifecycle, currentLifecycle: original.lifecycleGeneration) else { return .invalidated }
            }
            return self.services.control.hasPendingAXWork(pid: pid) ? .busy : .ready
        }
    }

    /// Lock a specific window by exact CGWindowID (fast-pathing focusedWindow
    /// first, then falling back to AXWindows so unfocused windows dragged with
    /// Shift can still be captured reliably).
    func lockWindow(in app: NSRunningApplication, windowID targetWindowID: UInt32) -> LockedWindow? {
        guard targetWindowID != 0 else { return nil }
        let pid = app.processIdentifier, generation = discoveryGeneration
        if let focused = lockFocusedWindow(in: app), focused.windowID == targetWindowID {
            return focused
        }
        // Both paths belong to the original click. A focus read that
        // outlived its generation cannot start a fresh discovery fallback.
        guard isRunning, discoveryGeneration == generation, !environmentGate.state.blocksUserGeometry,
              pid > 0, pid != getpid(), !app.isTerminated,
              let id = app.bundleIdentifier, !id.isEmpty, id != Bundle.main.bundleIdentifier else { return nil }
        let appElement = AXUIElementCreateApplication(pid)
        guard let windows = services.control.windowsForCapture(of: appElement).value else { return nil }
        var match: AXUIElement?
        for window in windows {
            var owner: pid_t = 0
            guard AXUIElementGetPid(window, &owner) == .success, owner == pid,
                  services.control.windowID(of: window) == targetWindowID else { continue }
            if let match, !CFEqual(match, window) { return nil }
            match = window
        }
        guard let match, isRunning, !app.isTerminated, discoveryGeneration == generation,
              !environmentGate.state.blocksUserGeometry else { return nil }
        return LockedWindow(app: app, appElement: appElement, windowElement: match,
                            bundleID: id, windowID: targetWindowID, generation: generation)
    }

    func session(for lock: LockedWindow, oneOff: Bool) -> StashSession? {
        func current() -> Bool {
            isRunning && discoveryGeneration == lock.generation && !lock.app.isTerminated
                && !environmentGate.state.blocksUserGeometry
        }
        guard current(), services.control.windowID(of: lock.windowElement) == lock.windowID,
              services.control.isStandardWindow(lock.windowElement) else { return nil }
        let matching = sessions.filter { $0.pid == lock.app.processIdentifier
            && ($0.windowID == lock.windowID || $0.sameWindow(as: lock.windowElement)) }
        let existing = matching.first
        if let existing {
            guard matching.count == 1, existing.application.isEqual(lock.app),
                  existing.sameWindow(as: lock.windowElement), !existing.awaitingWindowControl,
                  existing.windowID == nil || existing.windowID == lock.windowID else { return nil }
            if existing.isManaged {
                guard services.control.isFullScreen(lock.windowElement) == false,
                      let minimized = services.control.isMinimized(lock.windowElement),
                      !minimized || (existing.isCollapsed && existing.usingSharedMinimize),
                      current(), !existing.awaitingWindowControl,
                      sessions.contains(where: { $0 === existing }) else { return nil }
                return existing
            }
        }
        let frame = services.control.frame(of: lock.windowElement)
        guard CaptureScopePolicy.admitsExplicitOneOff(isStandard: true,
                  minimized: services.control.isMinimized(lock.windowElement),
                  fullScreen: services.control.isFullScreen(lock.windowElement),
                  hasWindowNumber: true, frame: frame), current() else { return nil }
        if let existing {
            if existing.windowID == nil { existing.observeWindowID(lock.windowID) }
            return current() && sessions.contains(where: { $0 === existing }) ? existing : nil
        }
        let session = makeFocusedSession?(lock) ?? StashSession(application: lock.app,
            appElement: lock.appElement, windowElement: lock.windowElement, windowID: lock.windowID,
            bundleID: lock.bundleID, initialWidth: frame?.width ?? 0, services: services,
            environmentGate: environmentGate)
        if oneOff { session.markTemporary() }
        attach(session)
        sessions.append(session)
        watchFocusedWindow(app: lock.app, appElement: lock.appElement)
        onSessionDiscovered?(session)
        if current(), sessions.contains(where: { $0 === session }) { publishSnapshots() }
        guard current(), sessions.contains(where: { $0 === session }) else {
            discardUncapturedOneOff(session)
            return nil
        }
        return session
    }

    func discardUncapturedOneOff(_ session: StashSession) {
        guard session.isTemporary, session.isIdle, !session.busy, !session.ownsWindowPresentation,
              !session.hasPendingWriteConfirmation, session.pendingScreenSetRecovery == nil,
              sessions.contains(where: { $0 === session }) else { return }
        session.onEnded?(session, .detachedFromEdge)
    }

    @discardableResult
    func discover(app: NSRunningApplication, bundleID: String) -> DiscoveredWindows {
        let pid = app.processIdentifier
        guard isRunning, pid > 0, pid != getpid(), !app.isTerminated, !environmentGate.state.blocksUserGeometry
        else { return DiscoveredWindows() }
        pendingReads[pid]?.cancel()
        let appElement = AXUIElementCreateApplication(pid)
        let read = Self.readWindows(control: services.control, appElement: appElement, known: knownWindows(app),
                                    trackedNumbers: trackedNumbers(app, bundleID: bundleID))
        return reconcile(read, app: app, bundleID: bundleID, appElement: appElement)
    }

    private func reconcile(_ read: Readback, app: NSRunningApplication, bundleID: String, appElement: AXUIElement) -> DiscoveredWindows {
        let pid = app.processIdentifier
        let generation = discoveryGeneration
        func current() -> Bool { isRunning && generation == discoveryGeneration && !environmentGate.state.blocksUserGeometry }
        guard current() else { return DiscoveredWindows() }
        let numbered = read.numbered
        let enumerationComplete = read.complete
        var result = DiscoveredWindows(complete: enumerationComplete, focused: read.focused, focusedSession: nil)
        // Metadata is needed only for a disputed binding, never as a sole
        // death signal. Minimized and off-Space absences remain inconclusive.
        var inventory: [StashRecoverySurface]?
        var inventoryRead = false
        let bindings = sessions.filter { $0.pid == pid && $0.bundleID == bundleID }
        for session in bindings {
            guard current() else { return DiscoveredWindows() }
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
                sameProcessLifetime: session.binding.matchesProcessLifetime(app),
                enumerationSucceeded: enumerationComplete,
                matchingReferences: matches.count, owner: owner,
                destructionNotified: session.destructionNotified
            )
            session.diagnose("session.binding-check", ["decision": String(describing: decision),
                "enumerationError": read.status.rawValue, "matches": matches.count,
                "enumerationComplete": enumerationComplete,
                "freshLaunch": app.launchDate?.timeIntervalSince1970 ?? -1,
                "owner": String(describing: owner), "destroyedNotification": session.destructionNotified])
            switch decision {
            case .confirmedGone:
                session.shutdown(event: .windowDestroyed)
            case .rebind:
                var ownerPID: pid_t = 0
                guard let window = matches.first, let number = session.windowID,
                      owners?.first(where: { $0.pid == pid })?.alpha != nil,
                      AXUIElementGetPid(window, &ownerPID) == .success, ownerPID == pid,
                      self.services.control.windowID(of: window) == number,
                      let minimized = self.services.control.isMinimized(window),
                      minimized || self.services.control.frame(of: window) != nil else { continue }
                session.rebindWindow(appElement: appElement, windowElement: window)
            case .wait:
                break
            }
        }
        let admitsAll = admitsPassiveWindows(of: app, bundleID: bundleID)
        func claimed(_ number: UInt32, byOtherThan session: StashSession? = nil) -> Bool {
            sessions.contains { $0 !== session && $0.pid == pid && $0.windowID == number }
        }
        for (window, number, initialWidth) in numbered {
            guard current() else { return DiscoveredWindows() }
            let isFocused = result.focused.map { CFEqual($0, window) } == true
            let isNamedFocus = isFocused && number != nil && !numbered.contains {
                $0.1 == number && !CFEqual($0.0, window)
            }
            let session: StashSession
            if let existing = sessions.first(where: { $0.pid == pid && $0.sameWindow(as: window) && $0.application.isEqual(app) }) {
                session = existing
            } else {
                // Explicit capture attaches only through the locked reference.
                guard admitsAll,
                      number.map({ !claimed($0) }) ?? true else {
                    result.complete = false
                    continue
                }
                session = StashSession(application: app, appElement: appElement, windowElement: window,
                                       windowID: number, bundleID: bundleID, initialWidth: initialWidth, services: services, environmentGate: environmentGate)
                attach(session)
                sessions.append(session)
                onSessionDiscovered?(session)
                guard current(), sessions.contains(where: { $0 === session }) else { return DiscoveredWindows() }
                publishSnapshots()
                guard current() else { return DiscoveredWindows() }
            }
            if let number, session.windowID == nil, !claimed(number, byOtherThan: session) {
                session.observeWindowID(number)
            }
            if isNamedFocus, let number, !session.awaitingWindowControl, !claimed(number, byOtherThan: session) {
                result.focusedSession = session
            }
        }
        if !admitsAll, numbered.isEmpty, let focused = read.focused,
           let session = bindings.first(where: { !$0.awaitingWindowControl && $0.sameWindow(as: focused) }),
           let id = session.windowID, !claimed(id, byOtherThan: session),
           sessions.contains(where: { $0 === session }) { result.focusedSession = session }
        if !read.stalled, observesWindows(of: app, bundleID: bundleID) {
            watchFocusedWindow(app: app, appElement: appElement)
        }
        return result
    }

    private func queueControlValidation(_ session: StashSession) {
        guard !self.environmentGate.state.blocksUserGeometry, !session.controlValidationQueued else { return }
        session.controlValidationQueued = true
        services.clock.asyncMain { [weak self, weak session] in
            guard let self, let session else { return }
            session.controlValidationQueued = false
            guard self.isRunning, !self.environmentGate.state.blocksUserGeometry,
                  session.awaitingWindowControl,
                  self.sessions.contains(where: { $0 === session }),
                  AccessibilityGrant.isTrusted(prompt: false),
                  let app = NSRunningApplication(processIdentifier: session.pid),
                  session.binding.matchesProcessLifetime(app) else { return }
            self.scheduleDiscovery(app: app, bundleID: session.bundleID)
        }
    }

    func endAllSessions(_ event: SessionLifecyclePolicy.Event) {
        let ended = sessions
        for session in ended { detach(session) }
        sessions.removeAll()
        endSessions(ended.map { ($0, event) })
        for session in ended { onSessionEnded?(session, event) }
        if !ended.isEmpty { publishSnapshots() }
    }

    private func endSessions(_ doomed: [(StashSession, SessionLifecyclePolicy.Event)]) {
        lazy var desktop = self.environmentGate.releaseDesktop()
        for (session, event) in doomed { session.shutdown(event: event, desktop: { desktop }) }
    }

    private func attach(_ session: StashSession) {
        session.onControlUnavailable = { [weak self] waiting in
            self?.pendingReads[waiting.pid]?.cancel()
            self?.onControlUnavailable?(waiting)
            self?.queueControlValidation(waiting)
        }
        session.onControlReady = { [weak self] ready in
            self?.pendingReads[ready.pid]?.cancel()
            self?.onControlReady?(ready)
        }
        session.onPendingWriteChanged = { [weak self, weak session] in
            self?.onPendingWriteChanged?()
            if let session { self?.resumeDeferredObservers(for: session.pid) }
        }
        session.onEnded = { [weak self] ended, event in
            guard let self else { return }
            self.detach(ended)
            self.sessions.removeAll { $0 === ended }
            if self.appObservers[ended.pid]?.app.isEqual(ended.application) == true,
               !self.observesWindows(of: ended.application, bundleID: ended.bundleID) {
                self.removeAppObserver(ended.pid)
            }
            self.pendingReads[ended.pid]?.cancel()
            self.resumeDeferredObservers(for: ended.pid)
            self.onSessionEnded?(ended, event)
            self.publishSnapshots()
        }
        session.onChanged = { [weak self] changed in
            self?.resumeDeferredObservers(for: changed.pid)
            self?.onSessionChanged?(changed)
            self?.publishSnapshots()
        }
        session.onCollapsed = { [weak self] collapsed in self?.onSessionCollapsed?(collapsed) }
        session.onExpanded = { [weak self] expanded in
            if expanded.rememberOnExpansion { self?.remember(expanded) }
            self?.onSessionExpanded?(expanded)
        }
        session.onPresentationRequested = { [weak self] in self?.onPresentationRequested?($0, $1) }
        session.onSeamMarkerActivity = { [weak self] in self?.onSeamMarkerActivity?($0) }
        session.focusContext = { [weak self] in
            (NSApp.keyWindow != nil, Set((self?.sessions ?? []).filter(\.isCollapsed).map(\.pid)))
        }
    }

    private func detach(_ session: StashSession) {
        if session.binding.observer != nil { session.uninstallObserver() }
        session.onControlUnavailable = nil
        session.onControlReady = nil
        session.onPendingWriteChanged = nil
        session.onEnded = nil
        session.onChanged = nil
        session.onCollapsed = nil
        session.onExpanded = nil
        session.onPresentationRequested = nil
        session.onSeamMarkerActivity = nil
        session.focusContext = nil
    }

    func watchFocusedWindow(app: NSRunningApplication, appElement: AXUIElement) {
        let pid = app.processIdentifier
        guard isRunning, pid > 0, pid != getpid() else { return }
        if appObservers[pid]?.app.isEqual(app) != true {
            removeAppObserver(pid)
            let observation = AXNotificationRegistration(pid: pid, element: appElement,
                names: [kAXFocusedWindowChangedNotification]) { [weak self] token, _, _ in
                self?.enqueueFocus(app, registration: token)
            }
            appObservers[pid] = (app, observation)
        }
        guard let focus = appObservers[pid]?.token else { return }
        // Defer background observer registration off the current main-thread turn
        // so synchronous shortcut/capture AX calls for this PID do not self-starve
        // against AXProcessLanes' idle-only main-thread guard.
        services.clock.asyncMain { [weak self, weak focus] in
            guard let self, self.isRunning, let focus,
                  self.appObservers[pid]?.token === focus,
                  !focus.cancelled.isCancelled, !app.isTerminated else { return }
            let windows = self.sessions
                .filter { $0.application.isEqual(app) }
                .compactMap { $0.binding.observer }
                .filter { !$0.cancelled.isCancelled }
            self.services.control.registerNotifications([focus] + windows) { [weak self, weak focus] in
                guard let self, self.isRunning, let focus, self.appObservers[pid]?.token === focus,
                      !focus.cancelled.isCancelled, !app.isTerminated else { return false }
                // The next main turn can still be inside an animation or a
                // pending minimize. Let completion resume the batch, not a timer.
                if self.environmentGate.state.blocksUserGeometry || self.hasActiveWrite(for: pid) {
                    self.deferredObserverPIDs.insert(pid)
                    return false
                }
                self.deferredObserverPIDs.remove(pid)
                return true
            }
        }
    }

    private func hasActiveWrite(for pid: pid_t) -> Bool {
        sessions.contains { $0.pid == pid && ($0.busy || $0.hasPendingWriteConfirmation) }
    }

    private func shouldYieldRoutineScan(of app: NSRunningApplication) -> Bool {
        hasActiveWrite(for: app.processIdentifier)
            && !sessions.contains { $0.awaitingWindowControl && $0.application.isEqual(app) }
    }

    private func resumeDeferredObservers(for pid: pid_t) {
        guard deferredObserverPIDs.remove(pid) != nil, let registration = appObservers[pid] else { return }
        watchFocusedWindow(app: registration.app, appElement: registration.token.element)
    }

    private func enqueueFocus(_ app: NSRunningApplication, registration: AXNotificationRegistration) {
        services.clock.asyncMain { [weak self, weak registration] in
            guard let self, let registration else { return }
            let pid = app.processIdentifier
            guard self.isRunning, self.appObservers[pid]?.token === registration,
                  !app.isTerminated, NSRunningApplication(processIdentifier: pid)?.isEqual(app) == true,
                  let bundleID = app.bundleIdentifier, self.observesWindows(of: app, bundleID: bundleID) else { return }
            let result = self.discover(app: app, bundleID: bundleID)
            guard let focused = result.focused else { return }
            StashFocusReturn.noteFocusedWindow(focused, in: app)
            if let session = result.focusedSession {
                session.invalidateSnapshotMetadata()
                if session.isExpanded { self.remember(session) }
            }
            self.onFocusedWindow?(app, result)
        }
    }

    func discoverEnabledWindows(bundleID: String) {
        for app in NSWorkspace.shared.runningApplications where app.bundleIdentifier == bundleID {
            discover(app: app, bundleID: bundleID)
        }
    }

    func preferredIdle(in group: [StashSession], bundleID: String) -> StashSession? {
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

    func noteUserInput(at timestamp: TimeInterval) {
        // A monitor can deliver the key/click that initiated the command late.
        guard let choice = environmentGate.revealFocus, timestamp > choice.issuedAt else { return }
        environmentGate.revealFocus = nil
        sessions.first { $0.mergeID == choice.sessionID }?.focusReturn.cancel()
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

    private func pruneAppObservers(_ apps: [pid_t: NSRunningApplication]) {
        for (pid, registration) in appObservers where apps[pid]?.isEqual(registration.app) != true {
            removeAppObserver(pid)
        }
    }

    private func removeAppObserver(_ pid: pid_t) {
        deferredObserverPIDs.remove(pid)
        guard let registration = appObservers.removeValue(forKey: pid) else { return }
        registration.token.invalidate()
    }

    func stopObservingAppFocus() {
        isRunning = false
        invalidatePendingDiscovery()
        for pid in Array(appObservers.keys) { removeAppObserver(pid) }
    }

    deinit { stopObservingAppFocus() }
}
