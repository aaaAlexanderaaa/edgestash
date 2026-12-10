import AppKit
import ApplicationServices
import EdgeStashLogic

/// The main run loop owns delivery and immediate cancellation. Native registration
/// is prepared off-main; a retired binding never installs its completed source.
final class AXNotificationRegistration {
    let pid: pid_t
    let element: AXUIElement
    let names: [String]
    let cancelled = Progress(totalUnitCount: 1)
    let receive: (AXNotificationRegistration, AXUIElement, String) -> Void
    private var preparing = false
    private var source: CFRunLoopSource?
    private var retainedObserver: AnyObject?

    init(pid: pid_t, element: AXUIElement, names: [String],
         receive: @escaping (AXNotificationRegistration, AXUIElement, String) -> Void) {
        self.pid = pid
        self.element = element
        self.names = names
        self.receive = receive
    }

    func begin() -> Bool {
        guard !cancelled.isCancelled, !preparing, source == nil else { return false }
        preparing = true
        return true
    }

    func prepare() -> AXObserver? {
        guard !cancelled.isCancelled else { return nil }
        var created: AXObserver?
        let result = AXObserverCreate(pid, { _, element, name, pointer in
            guard let pointer else { return }
            let token = Unmanaged<AXNotificationRegistration>.fromOpaque(pointer).takeUnretainedValue()
            guard !token.cancelled.isCancelled else { return }
            token.receive(token, element, name as String)
        }, &created)
        guard result == .success, let created else { return nil }
        var registered = false
        for name in names {
            guard !cancelled.isCancelled else { return nil }
            if AXObserverAddNotification(created, element, name as CFString,
                    Unmanaged.passUnretained(self).toOpaque()) == .success { registered = true }
        }
        return registered ? created : nil
    }

    func finish(_ observer: AXObserver?) {
        preparing = false
        if let observer { attach(AXObserverGetRunLoopSource(observer), retaining: observer) }
    }

    func attach(_ source: CFRunLoopSource, retaining observer: AnyObject) {
        guard !cancelled.isCancelled, self.source == nil else { return }
        retainedObserver = observer
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    func invalidate() {
        cancelled.cancel()
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .defaultMode)
            CFRunLoopSourceInvalidate(source)
        }
        source = nil
        // The native observer releases its notification registrations with it.
        retainedObserver = nil
    }

    deinit { invalidate() }
}

final class WindowBinding {
    let pid: pid_t
    let application: NSRunningApplication
    let bundleID: String
    let processLaunchDate: Date?
    private(set) var appElement: AXUIElement
    private(set) var windowElement: AXUIElement
    var windowID: UInt32?
    private(set) var windowBindingGeneration: UInt = 0
    var awaitingWindowControl = false
    var destructionNotified = false
    var controlValidationQueued = false

    var onWindowDestroyed: (() -> Void)?
    var onWindowMoved: (() -> Void)?
    var onWindowResized: (() -> Void)?
    var onWindowMiniaturized: ((AXUIElement) -> Void)?
    var onWindowDeminiaturized: ((AXUIElement) -> Void)?
    var lifecycleGeneration: () -> Int = { 0 }
    var diagnose: ((String, [String: Any]) -> Void)?

    private let services: PlatformServices
    private(set) var observer: AXNotificationRegistration?

    init(application: NSRunningApplication, appElement: AXUIElement, windowElement: AXUIElement,
         windowID: UInt32?, bundleID: String, services: PlatformServices) {
        self.application = application
        self.appElement = appElement
        self.windowElement = windowElement
        self.windowID = windowID
        self.bundleID = bundleID
        self.services = services
        pid = application.processIdentifier
        processLaunchDate = application.launchDate
    }

    func sameWindow(as element: AXUIElement) -> Bool { CFEqual(windowElement, element) }

    func rebind(appElement: AXUIElement, windowElement: AXUIElement, observe: Bool) {
        uninstallObserver()
        self.appElement = appElement
        self.windowElement = windowElement
        awaitingWindowControl = false
        destructionNotified = false
        if observe { installObserver() }
    }

    func readWindowTitle() -> String? {
        guard !awaitingWindowControl else { return nil }
        return services.control.readMetadata(windowElement, attribute: kAXTitleAttribute as String)
    }

    func readDocumentName() -> String? {
        guard !awaitingWindowControl,
              let raw = services.control.readMetadata(windowElement, attribute: kAXDocumentAttribute as String),
              !raw.isEmpty else { return nil }
        let name: String
        if raw.hasPrefix("/") {
            name = (raw as NSString).lastPathComponent
        } else {
            guard let url = URL(string: raw), url.scheme != nil else { return nil }
            name = url.lastPathComponent
        }
        return name.isEmpty || name == "/" ? nil : name
    }

    func installObserver() {
        guard observer == nil, pid > 0, pid != getpid() else { return }
        let generation = windowBindingGeneration
        observer = AXNotificationRegistration(pid: pid, element: windowElement, names: [
            kAXUIElementDestroyedNotification, kAXWindowMiniaturizedNotification,
            kAXWindowDeminiaturizedNotification, kAXMovedNotification, kAXResizedNotification
        ]) { [weak self] _, element, name in
            self?.enqueueNotification(name, element: element, generation: generation)
        }
    }

    func enqueueNotification(_ name: String, element: AXUIElement, generation: UInt) {
        let lifecycle = lifecycleGeneration()
        services.clock.asyncMain { [weak self] in
            guard let self else { return }
            guard WindowRecoveryPolicy.acceptsCallback(binding: generation, currentBinding: self.windowBindingGeneration,
                                                        lifecycle: lifecycle, currentLifecycle: self.lifecycleGeneration()) else {
                self.diagnose?("session.stale-ax-callback", ["notification": name])
                return
            }
            switch name {
            case kAXUIElementDestroyedNotification: self.onWindowDestroyed?()
            case kAXMovedNotification: self.onWindowMoved?()
            case kAXResizedNotification: self.onWindowResized?()
            case kAXWindowMiniaturizedNotification: self.onWindowMiniaturized?(element)
            case kAXWindowDeminiaturizedNotification: self.onWindowDeminiaturized?(element)
            default: break
            }
        }
    }

    func uninstallObserver() {
        windowBindingGeneration &+= 1
        observer?.invalidate()
        observer = nil
    }

    deinit { uninstallObserver() }
}

extension StashSession {
    var pid: pid_t { binding.pid }
    var application: NSRunningApplication { binding.application }
    var bundleID: String { binding.bundleID }
    var processLaunchDate: Date? { binding.processLaunchDate }
    var appElement: AXUIElement { binding.appElement }
    var windowElement: AXUIElement { binding.windowElement }
    var windowID: UInt32? {
        get { binding.windowID }
        set { binding.windowID = newValue }
    }
    var windowBindingGeneration: UInt { binding.windowBindingGeneration }
    var awaitingWindowControl: Bool { binding.awaitingWindowControl }
    var destructionNotified: Bool { binding.destructionNotified }
    var controlValidationQueued: Bool {
        get { binding.controlValidationQueued }
        set { binding.controlValidationQueued = newValue }
    }
    func readWindowTitle() -> String? { binding.readWindowTitle() }
    func readDocumentName() -> String? { binding.readDocumentName() }
    func sameWindow(as element: AXUIElement) -> Bool { binding.sameWindow(as: element) }

    func configureWindowBinding() {
        binding.lifecycleGeneration = { [weak self] in self?.lifecycleGeneration ?? 0 }
        binding.diagnose = { [weak self] event, fields in self?.diagnose(event, fields) }
        binding.onWindowDestroyed = { [weak self] in
            self?.diagnose("session.ax-destroyed")
            self?.markWindowControlUnavailable(destruction: true)
        }
        binding.onWindowMoved = { [weak self] in self?.handleWindowGeometryNotification() }
        binding.onWindowResized = binding.onWindowMoved
        binding.onWindowMiniaturized = { [weak self] in self?.handleMinimizeNotification(.miniaturized, element: $0) }
        binding.onWindowDeminiaturized = { [weak self] in self?.handleMinimizeNotification(.deminiaturized, element: $0) }
        if interactsWithWorkspace { binding.installObserver() }
    }

    func uninstallObserver() { binding.uninstallObserver() }

    func rebindWindow(appElement: AXUIElement, windowElement: AXUIElement) {
        binding.rebind(appElement: appElement, windowElement: windowElement, observe: interactsWithWorkspace)
        diagnose("session.control-rebound")
        onControlReady?(self)
    }

    /// A transport failure suspends control, not window membership. Discovery
    /// must corroborate death or find the exact live window before we act again.
    func markWindowControlUnavailable(destruction: Bool = false) {
        binding.destructionNotified = destructionNotified || destruction
        if !awaitingWindowControl {
            pendingScreenSetRecovery = recoveryIntent
            prepareForScreenSetChange()
            binding.awaitingWindowControl = true
            needsScreenSetRepair = isManaged || pendingScreenSetRecovery != nil
            hideMarker()
            pinWindow.conceal()
            diagnose("session.control-wait")
            onChanged?(self)
        }
        onControlUnavailable?(self)
    }

    func observeWindowID(_ id: UInt32) { windowID = windowID ?? id }

    func resolveWindowID(fallback: UInt32) {
        windowID = windowID ?? self.services.control.windowID(of: windowElement) ?? fallback
    }

    var captureGestureFrame: CGRect? {
        guard isIdle || isExpanded || pendingScreenSetRecovery != nil, !busy else { return nil }
        if awaitingWindowControl {
            return windowID.flatMap { WindowSurfacePolicy.onScreenBounds(windowID: $0, pid: pid, in: services.surface.onScreenWindows() ?? []) }
        }
        return self.services.control.frame(of: windowElement)
    }

    func considerCapture(atQuartz release: CGPoint, initialFrame: CGRect) -> Bool {
        guard phase == .idle, !busy, let frame = eligibleCaptureFrame(movedFrom: initialFrame) else { return false }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        guard let (display, screen) = owningDisplay(for: frame, screens: screens, primaryHeight: primaryHeight) else {
            return false
        }
        let selection = Preferences.shared.displayEdgeSelection(
            for: ConnectedDisplay(
                id: display.id,
                name: screen.localizedName,
                frame: screen.frame,
                isMain: DisplayCatalog.displayID(for: screen).map { CGDisplayIsMain($0) != 0 } ?? false
            )
        )
        guard let edge = StashGeometryPolicy.preferredCaptureEdge(
            windowFrame: frame,
            display: display,
            snapSide: Preferences.shared.snapPreference(for: bundleID),
            blockedDockSide: Preferences.shared.resolvedDockSide(),
            selection: selection
        ) else {
            return false
        }
        guard StashGeometryPolicy.pointerAllowsEdgeCapture(
            mouse: release,
            edge: edge,
            displayFrame: display.frame,
            windowFrame: frame
        ) else {
            return false
        }
        return capture(edge: edge, frame: frame, display: display, screen: screen, primaryHeight: primaryHeight)
    }

    @discardableResult
    func captureNearestAllowed() -> Bool {
        guard phase == .idle, !busy, let frame = eligibleCaptureFrame() else { return false }
        let screens = NSScreen.screens
        let primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
        guard let (display, screen) = owningDisplay(for: frame, screens: screens, primaryHeight: primaryHeight) else {
            return false
        }
        let selection = Preferences.shared.displayEdgeSelection(
            for: ConnectedDisplay(
                id: display.id,
                name: screen.localizedName,
                frame: screen.frame,
                isMain: DisplayCatalog.displayID(for: screen).map { CGDisplayIsMain($0) != 0 } ?? false
            )
        )
        guard let edge = StashGeometryPolicy.nearestAllowedEdge(
            windowFrame: frame,
            display: display,
            snapSide: Preferences.shared.snapPreference(for: bundleID),
            blockedDockSide: Preferences.shared.resolvedDockSide(),
            selection: selection
        ) else {
            return false
        }
        return capture(edge: edge, frame: frame, display: display, screen: screen, primaryHeight: primaryHeight)
    }

    private func eligibleCaptureFrame(movedFrom initialFrame: CGRect? = nil) -> CGRect? {
        guard !awaitingWindowControl, !usingSharedMinimize, !environmentGate.state.blocksUserGeometry,
              let frame = self.services.control.frame(of: windowElement) else { return nil }
        if let initialFrame, !StashSessionPolicy.isWindowDrag(from: initialFrame, to: frame) { return nil }
        return StashSessionPolicy.mayCapture(
            isStandard: self.services.control.isStandardWindow(windowElement),
            minimized: self.services.control.isMinimized(windowElement), fullScreen: self.services.control.isFullScreen(windowElement),
            hasWindowNumber: windowID != nil, frame: frame
        ) ? frame : nil
    }

    var isEligibleForCapture: Bool { eligibleCaptureFrame() != nil }

    func scheduleFocusRelease() {
        guard let ticket = focusReturn.schedule(phase: phase) else { return }
        // Let the reveal animation land and the click interaction settle before
        // handing focus back to the previous app.
        let generation = windowBindingGeneration
        services.clock.scheduleMain(after: 0.3) { [weak self] in
            guard let self, self.windowBindingGeneration == generation,
                  self.focusReturn.consume(ticket, phase: self.phase, busy: self.busy) else { return }
            let context = self.focusContext?()
            self.focusReturn.release(
                settingsIsKey: context?.settingsIsKey ?? (NSApp.keyWindow != nil),
                collapsedManagedPIDs: context?.collapsedPIDs ?? []
            )
        }
    }

    func noteDirectInteraction() {
        focusReturn.cancel()
    }

    /// Full app activation plus AX main/focused writes. Reserved for
    /// deliberate reveals and for a presented window the pointer has entered —
    /// activation raises the app's whole window stack, so a passing hover must
    /// never trigger it.
    func activateApp() {
        guard interactsWithWorkspace, !application.isTerminated,
              NSRunningApplication(processIdentifier: pid)?.isEqual(application) == true else { return }
        if !application.isActive { StashOwnedActivation.note(pid) }
        application.activate(options: .activateIgnoringOtherApps)
        _ = self.services.control.setBool(windowElement, kAXMainAttribute as String, true)
        _ = self.services.control.setBool(windowElement, kAXFocusedAttribute as String, true)
        _ = self.services.control.raise(windowElement)
    }

    private func handleWindowGeometryNotification() {
        guard !ignoringGeometryNotifications, !environmentGate.state.blocksUserGeometry, !awaitingWindowControl,
              !busy, isManaged else { return }
        leaveFrameSample = nil
        if environmentGate.onReconcileUnannouncedTopology?() == true { return }
        externalGeometryWasDragged = externalGeometryWasDragged || (NSEvent.pressedMouseButtons & 1) != 0
        scheduleDeferredGeometryReconciliation()
    }

    private func handleMinimizeNotification(_ minimizeNotification: ManagedMinimizeNotification, element: AXUIElement) {
        guard !ignoringGeometryNotifications, !environmentGate.state.blocksUserGeometry, !awaitingWindowControl else { return }
        let name = minimizeNotification == .miniaturized ? kAXWindowMiniaturizedNotification : kAXWindowDeminiaturizedNotification
        // Settle an owned capture before classifying this as an external transition.
        if reconcilePendingWindowWrites() { return }
        // Native minimize on a window we only observe is not a stash event.
        guard ownsWindowPresentation || isTemporary || recoveryEpochActive
                || pendingScreenSetRecovery != nil else { return }
        let observedMinimized = self.services.control.isMinimized(element)
        guard observedMinimized != nil else { markWindowControlUnavailable(); return }
        // Environment recovery owns presentation until it has verified
        // the saved appearance. A delayed miniaturize cannot release it.
        guard !recoveryEpochActive else { return }
        let action = ManagedMinimizeNotificationPolicy.action(
            for: minimizeNotification,
            phase: phase,
            ownsCollapsedMinimize: usingSharedMinimize,
            revealInFlight: restoringShared,
            observedMinimized: observedMinimized,
            presentation: presentation
        )
        diagnose("session.ax-minimize", ["notification": name, "action": String(describing: action),
                                           "observedMinimized": observedMinimized.map { $0 as Any } ?? "unknown"])
        switch action {
        case .ignore:
            break
        case .releaseSession:
            shutdown(event: .miniaturized)
        case .adoptSystemReveal:
            _ = expand(fromDock: false, source: .system)
        case .recollapse:
            adoptSeamRecollapse()
        }
    }
}
