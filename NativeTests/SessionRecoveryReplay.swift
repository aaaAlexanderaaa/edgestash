import AppKit
import ApplicationServices
import EdgeStashLogic

// The replay links the complete application, minus its entry point. These ports
// own synthetic window observations and a virtual main queue; no AX call is issued.
final class FakeClock: ClockPort {
    var time: TimeInterval = 100
    var now: Date { Date(timeIntervalSince1970: time) }
    var uptime: TimeInterval { time }
    var pending: [() -> Void] = []
    var scheduled: [DispatchWorkItem] = []
    private(set) var deadlines: [TimeInterval] = []

    func asyncMain(_ work: @escaping () -> Void) { pending.append(work) }
    @discardableResult func scheduleMain(after delay: TimeInterval, _ work: @escaping () -> Void) -> AnyObject {
        let item = DispatchWorkItem(block: work)
        scheduled.append(item)
        deadlines.append(time + delay)
        return item
    }
    func advance(by interval: TimeInterval) {
        let target = time + interval
        while let index = deadlines.indices.min(by: { deadlines[$0] < deadlines[$1] }),
              deadlines[index] <= target {
            time = max(time, deadlines.remove(at: index))
            let item = scheduled.remove(at: index)
            if !item.isCancelled { item.perform() }
        }
        time = target
    }
    func clearScheduled() {
        scheduled = []
        deadlines = []
    }
    func drain() {
        let ready = pending
        pending = []
        ready.forEach { $0() }
    }
}

final class FakeWindowControl: WindowControlPort {
    var holdLane = false
    var deferredRead: (() -> Void)?
    func deferWhileAXBusy(pid: pid_t, owner: AnyObject, _ work: @escaping () -> Void) -> Bool {
        if holdLane { deferredRead = work }
        return holdLane
    }
    var minimized: Bool? = false
    var currentFrame = ReplayDisplays.initialFrame
    var writes: [Bool] = []
    var frameWrites = 0
    var syncDeminimize = true
    var blockFrameWrites = false
    var frameTimeoutAfterCommit = false
    var rejectFrameWrites = false
    var clampMenuBarOffset: CGFloat = 0
    var clampFrame: ((CGRect) -> CGRect)?
    var minimizeWriteStatus: AXError = .success
    var committedMinimizeRead: Bool?
    var observations = 0
    var windowNumber: UInt32 = 42
    var metadata: [String: String] = [:]
    var metadataReads = 0
    func readMetadata(_ element: AXUIElement, attribute: String) -> String? { metadataReads += 1; return metadata[attribute] }
    func isMinimized(_ element: AXUIElement) -> Bool? {
        observations += 1
        if let value = committedMinimizeRead { minimized = value; committedMinimizeRead = nil }
        return minimized
    }
    var canMinimize = true
    func canSetMinimized(_ element: AXUIElement) -> Bool { canMinimize }
    func windowID(of element: AXUIElement) -> UInt32? { windowNumber }
    func requestMinimized(_ element: AXUIElement, _ value: Bool) -> Bool {
        writes.append(value)
        if minimizeWriteStatus == .cannotComplete { committedMinimizeRead = value; return false }
        if !value && syncDeminimize { minimized = false }
        return minimizeWriteStatus == .success
    }
    func setMinimized(_ element: AXUIElement, _ value: Bool) -> Bool {
        writes.append(value); minimized = value; return true
    }
    func setFrame(_ element: AXUIElement, _ value: CGRect) -> Bool {
        frameWrites += 1
        guard !rejectFrameWrites else { return false }
        if !blockFrameWrites {
            let shifted = value.offsetBy(dx: 0, dy: clampMenuBarOffset)
            currentFrame = clampFrame?(shifted) ?? shifted
        }
        return !frameTimeoutAfterCommit
    }
    func applyFrame(_ element: AXUIElement, _ value: CGRect) -> (sized: Bool, moved: Bool) {
        let applied = setFrame(element, value); return (applied, applied)
    }
    var noMinimizedBounds = false
    func frame(of element: AXUIElement) -> CGRect? { noMinimizedBounds && minimized == true ? nil : currentFrame }
    func frameResult(of element: AXUIElement) -> StashAXRead<CGRect> { .value(currentFrame) }
    func boolResult(_ element: AXUIElement, _ name: String) -> StashAXRead<Bool> {
        isMinimized(element).map { .value($0) } ?? .failure(.noValue)
    }
    func setPositionStatus(_ element: AXUIElement, _ origin: CGPoint) -> AXError {
        setFrame(element, CGRect(origin: origin, size: currentFrame.size)) ? .success : .cannotComplete
    }
    func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool { setFrame(element, CGRect(origin: currentFrame.origin, size: size)) }
    var enumeratedWindows: [AXUIElement]?
    var onSubroleRead: (() -> StashAXRead<String>)?
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]> {
        enumerationReads += 1
        return .value(enumeratedWindows ?? [element])
    }
    func roleAlive(_ element: AXUIElement) -> AXError? { .success }
    var focusedOverride: AXUIElement?
    var standardWindow = true
    var fullScreen = false
    var enumerationReads = 0
    var onFocusRead: ((AXUIElement) -> Void)?
    func focusedWindow(of element: AXUIElement) -> AXUIElement? { onFocusRead?(element); return focusedOverride ?? element }
    func requestFocus(_ element: AXUIElement) {}
    func isFullScreen(_ element: AXUIElement) -> Bool? { fullScreen }
    func isStandardWindow(_ element: AXUIElement) -> Bool { standardWindow }
    func subrole(of element: AXUIElement) -> String? { kAXStandardWindowSubrole }
    func subroleResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<String> {
        onSubroleRead?() ?? .value(kAXStandardWindowSubrole)
    }
}

final class FakeWindowSurface: WindowSurfacePort {
    var observedAlpha: Float = 1
    var pid: pid_t = 2_000_000
    var windowID: UInt32 = 42
    var rejectAlphaWrites = false
    var reflectsOpacity = false
    var alphaWrites: [Float] = []
    var reportedFrame: CGRect?
    func allWindows() -> [StashRecoverySurface]? {
        [.init(windowID: windowID, pid: pid, alpha: observedAlpha,
               frame: reportedFrame ?? ReplayWorld.shared.control.currentFrame)]
    }
    func recoverySnapshot() -> [StashRecoverySurface]? { allWindows() }
    var hits: [WindowSurfaceHit] = []
    func onScreenWindows() -> [WindowSurfaceHit]? { hits }
    func invalidateRecoverySnapshot() {}
    func setAlpha(windowID: UInt32, alpha: Float) -> Bool {
        alphaWrites.append(alpha)
        guard !rejectAlphaWrites else { return false }
        if reflectsOpacity && self.windowID == windowID { observedAlpha = alpha }
        return self.windowID == windowID
    }
    func belongsToProcess(windowID: UInt32, pid: pid_t) -> Bool { self.windowID == windowID && self.pid == pid }
    func recoverySurface(windowID: UInt32, pid: pid_t) -> StashRecoverySurface? {
        belongsToProcess(windowID: windowID, pid: pid) ? allWindows()?.first : nil
    }
}

final class FakeSpaces: SpaceTransportPort {
    var isAvailable: Bool { true }
    var preparations = 0
    var confirmations = 0
    var destinationDecisions: [Bool] = []
    var delayPreparation = false
    var delayedPreparations: [(Result<UInt64, DisplaySpacePreparationError>) -> Void] = []
    func availability(for displayID: CGDirectDisplayID) -> SeamSpaceAvailability { .ready(spaceID: 1) }
    func confirmsDestination(windowID: UInt32, displayID: CGDirectDisplayID, targetSpaceID: UInt64) -> Bool {
        confirmations += 1
        return destinationDecisions.isEmpty ? true : destinationDecisions.removeFirst()
    }
    func prepareMinimizedWindow(windowID: UInt32, for displayID: CGDirectDisplayID,
                                completion: @escaping (Result<UInt64, DisplaySpacePreparationError>) -> Void) {
        preparations += 1
        if delayPreparation { delayedPreparations.append(completion) } else { completion(.success(1)) }
    }
}

struct ReplayScreen {
    let geometry: DisplayGeometry
    var frame: CGRect { geometry.frame }
    var localizedName: String { geometry.id }
    static var screens: [ReplayScreen] { ReplayDisplays.displays.map { .init(geometry: $0) } }
    static var main: ReplayScreen? { screens.first }
}
enum ReplayDisplays {
    static let initialFrame = CGRect(x: 1440, y: 50, width: 500, height: 400)
    static let primary = DisplayGeometry(id: "primary", frame: CGRect(x: 0, y: 0, width: 1440, height: 1080))
    static let external = DisplayGeometry(id: "external", frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080))
    static var displays = [primary, external]
    static func adjacencyGeometries(screens: [ReplayScreen] = ReplayScreen.screens) -> [DisplayGeometry] { screens.map(\.geometry) }
    static func screen(withID id: String, screens: [ReplayScreen] = ReplayScreen.screens) -> ReplayScreen? {
        screens.first { $0.geometry.id == id }
    }
    static func displayID(for screen: ReplayScreen) -> CGDirectDisplayID? { screen.geometry.id == "primary" ? 1 : 2 }
    static func primaryHeight(screens: [ReplayScreen]) -> CGFloat { primary.frame.height }
}
enum ReplayInput {
    static var pressedMouseButtons: Int { ReplayWorld.shared.pressedMouseButtons }
    static var mouseLocation: CGPoint = .zero
}
final class ReplayWorkspace {
    static let shared = ReplayWorkspace()
    var frontmostApplication: NSRunningApplication?
    let accessibilityDisplayShouldReduceMotion = false
}
enum ReplayDiagnostics {
    static let isEnabled = true
    static var inspect: (([String: Any]) -> Void)?
    static func record(_ event: String, _ fields: [String: Any]) {
        ReplayWorld.shared.events.append(event)
        if event == "session.focus-requested", let id = fields["session"] as? String {
            ReplayWorld.shared.focusRequests.append(id)
        }
        inspect?(fields)
    }
    static func recordFailure(
        category: FailureDiagnosticCategory,
        event: String,
        reason: String,
        appBundleID: String? = nil,
        details: [String: String] = [:],
        throttleKey: String? = nil
    ) {
        ReplayWorld.shared.events.append(event)
        StashDiagnostics.recordFailure(
            category: category,
            event: event,
            reason: reason,
            appBundleID: appBundleID,
            details: details,
            throttleKey: throttleKey
        )
    }
}

// Headless leaf views accept the same presentation calls without creating an NSPanel.
final class ReplayMarker {
    var onHoverEntered: (() -> Void)?
    var onHoverExited: (() -> Void)?
    var onClicked: (() -> Void)?
    var hasPointerInside = false
    private var fade = StashMarkerWindow.FadeState()
    var finishDismissal: (() -> Void)?
    private(set) var isVisible = false
    private(set) var kind: StashOverlayKind?
    private(set) var enabled = false
    func present(kind: StashOverlayKind, edge: DisplayEdge, color: NSColor, material: StashMaterial,
                 frame: CGRect, title: String, enabled: Bool, disabledExplanation: String, reduceMotion: Bool) {
        fade.present()
        isVisible = true
        self.kind = kind
        self.enabled = enabled
    }
    func dismiss(reduceMotion: Bool) {
        guard let ticket = fade.dismiss() else { return }
        finishDismissal = { [weak self] in
            if self?.fade.allowsDismissal(ticket) == true { self?.orderOut(nil) }
        }
    }
    func orderOut(_ sender: Any?) { isVisible = false }
}
final class ReplayPin {
    var onToggle: (() -> Void)?
    var isVisible: Bool { false }
    func conceal() {}
    func update(frames: PinControlFrames, visible: Bool, pinned: Bool, accent: NSColor, material: StashMaterial, reduceMotion: Bool) {}
}
final class ReplayEffects {
    func stop() {}
    func playCollapse(edge: DisplayEdge, point: CGPoint, color: NSColor, material: StashMaterial, screen: ReplayScreen) {}
    func playExpand(edge: DisplayEdge, point: CGPoint, color: NSColor, material: StashMaterial, screen: ReplayScreen) {}
}
final class ReplayAnimator {
    typealias Slide = StashAnimator.Slide
    var delays = false
    var pending: (() -> Void)?
    func begin(_ slide: Slide, onSettled: @escaping (Bool) -> Void) {
        let finish = { onSettled(ReplayWorld.shared.control.setFrame(slide.target, CGRect(origin: slide.plan.destination, size: slide.plan.size))) }
        if delays { pending = finish } else { finish() }
    }
    func cancel() { pending = nil }
}
final class ReplayFocus {
    init(source: NSRunningApplication, ownsWindow: @escaping (AXUIElement) -> Bool) {}
    func cancel() {}
    func rememberPreviousApp() {}
    func beginOperation() {}
    func schedule(phase: StashSessionPhase) -> FocusReturnTicket? { nil }
    func consume(_ ticket: FocusReturnTicket, phase: StashSessionPhase, busy: Bool) -> Bool { false }
    func release(settingsIsKey: Bool, collapsedManagedPIDs: Set<pid_t>) {}
}
final class ReplayTimer {
    private(set) var isValid = true
    private var work: DispatchWorkItem?
    func invalidate() { isValid = false; work?.cancel() }
    static func scheduledTimer(withTimeInterval delay: TimeInterval, repeats: Bool, block: @escaping (ReplayTimer) -> Void) -> ReplayTimer {
        let timer = ReplayTimer()
        timer.arm(delay, repeats, block)
        return timer
    }
    private func arm(_ delay: TimeInterval, _ repeats: Bool, _ block: @escaping (ReplayTimer) -> Void) {
        work = ReplayWorld.shared.clock.scheduleMain(after: delay) { [weak self] in
            guard let self, self.isValid else { return }
            block(self)
            if repeats && self.isValid { self.arm(delay, repeats, block) } else { self.invalidate() }
        } as? DispatchWorkItem
    }
}

extension StashSession {
    typealias NSScreen = ReplayScreen
    typealias DisplayCatalog = ReplayDisplays
    typealias NSEvent = ReplayInput
    typealias NSWorkspace = ReplayWorkspace
    typealias StashMarkerWindow = ReplayMarker
    typealias StashPinWindow = ReplayPin
    typealias StashEffectOverlay = ReplayEffects
    typealias StashAnimator = ReplayAnimator
    typealias StashFocusReturn = ReplayFocus
    typealias Timer = ReplayTimer
    typealias StashDiagnostics = ReplayDiagnostics
}

extension EnvironmentGate { typealias DisplayCatalog = ReplayDisplays }

extension SessionChromePresenter {
    typealias NSScreen = ReplayScreen
    typealias DisplayCatalog = ReplayDisplays
    typealias NSWorkspace = ReplayWorkspace
    typealias NSEvent = ReplayInput
    typealias StashMarkerWindow = ReplayMarker
    typealias StashPinWindow = ReplayPin
    typealias StashEffectOverlay = ReplayEffects
    typealias Timer = ReplayTimer
}
extension ExpandedLeaveWatcher {
    typealias Timer = ReplayTimer
    typealias NSEvent = ReplayInput
    typealias NSWorkspace = ReplayWorkspace
    typealias NSScreen = ReplayScreen
    typealias DisplayCatalog = ReplayDisplays
}

final class ReplayApplication: NSRunningApplication, @unchecked Sendable {
    private let pid: pid_t
    private let id: String
    private let launched: Date
    private var replayHidden = false

    init(pid: pid_t, bundleID: String, launchedAt: Date = Date(timeIntervalSince1970: 20)) {
        self.pid = pid
        id = bundleID
        launched = launchedAt
        super.init()
    }

    override var activationPolicy: NSApplication.ActivationPolicy { .regular }
    override var processIdentifier: pid_t { pid }
    override var bundleIdentifier: String? { id }
    override var launchDate: Date? { launched }
    override var localizedName: String? { id }
    override var icon: NSImage? { nil }
    override var isTerminated: Bool { false }
    override var isHidden: Bool { replayHidden }
    override var isActive: Bool { false }
    override func unhide() -> Bool { replayHidden = false; return true }
    override func hide() -> Bool { replayHidden = true; return true }
    override func activate(options: NSApplication.ActivationOptions = []) -> Bool { true }
    override func isEqual(_ object: Any?) -> Bool {
        guard let app = object as? ReplayApplication else { return false }
        return app.pid == pid && app.launched == launched
    }
}

final class ReplayJournal {
    var dossiers: [RescueDossier] = []
    var saves = 0
    var saveHook: (() -> Bool)?

    func rescue(services: PlatformServices) -> StashRescue {
        StashRescue(services: services, records: { self.dossiers }, remove: { record in
            guard let index = self.dossiers.firstIndex(of: record) else { return false }
            self.dossiers.remove(at: index)
            return true
        }, save: { record, previous in
            self.saves += 1
            guard self.saveHook?() != false else { return false }
            if let previous {
                guard let i = self.dossiers.firstIndex(of: previous) else { return false }
                self.dossiers[i] = record
            } else {
                self.dossiers.append(record)
            }
            return true
        })
    }
}

private func replayRescueLifecycle(_ expect: (Bool, String) -> Void) {
    let w = ReplayWorld()
    let control = w.control, surface = w.surface, journal = w.journal
    let bundle = "test.rescue"
    let app = ReplayApplication(pid: surface.pid, bundleID: bundle)
    let display = ReplayDisplays.external
    let saved = CGRect(x: display.frame.maxX - 500, y: 100, width: 500, height: 400)
    let parked = saved.offsetBy(dx: saved.width, dy: 0)
    let record = RescueDossier(
        subject: .init(bundleID: bundle, processID: app.processIdentifier, windowNumber: 42),
        placement: .init(edge: DisplayEdge.right.rawValue, frame: StoredGeometry(saved), display: StoredGeometry(display.frame)),
        landing: StoredGeometry(saved.origin), recordedAt: Date(timeIntervalSince1970: 60)
    )
    var apps = [app], displays = [display]
    var rescue = journal.rescue(services: w.services)
    rescue.isTrusted = { true }
    rescue.runningApps = { apps }
    rescue.application = { pid in apps.first { $0.processIdentifier == pid } }
    rescue.processExists = { _ in nil }
    rescue.displays = { displays }
    rescue.axApplication = { _ in w.element }
    let engine = StashEngine(services: w.services, environmentGate: w.gate)
    engine.launchRescue = rescue
    engine.isRunning = true
    defer {
        engine.isRunning = false
        engine.syncTimer?.invalidate()
        engine.minimizeTimer?.invalidate()
    }

    func reset() {
        apps = [app]
        displays = [display]
        engine.inventory.sessions = []
        engine.deferredRescues = []
        journal.dossiers = [record]
        surface.windowID = 42
        surface.pid = app.processIdentifier
        surface.alphaWrites = []
        surface.observedAlpha = 1
        surface.reportedFrame = saved
        control.windowNumber = 42
        control.writes = []
        control.frameWrites = 0
        control.minimized = true
        control.minimizeWriteStatus = .success
        control.syncDeminimize = false
        control.blockFrameWrites = false
        control.currentFrame = parked
        control.noMinimizedBounds = true
    }
    func tick(_ interval: TimeInterval = 0.5) {
        w.clock.time += interval
        engine.pollMinimizedSessions()
    }
    func observedSession(owned: Bool) -> StashSession {
        let s = StashSession(application: app, appElement: w.element, windowElement: w.element, windowID: 42,
            bundleID: bundle, services: w.services, environmentGate: w.gate, rescue: rescue, interactsWithWorkspace: false)
        if owned {
            s.phase = .collapsed
            s.edge = .right
            s.displayID = display.id
            s.restoreFrame = saved
            s.rescueVisibleFrame = saved
            s.rescueDisplayFrame = display.frame
            s.usingSharedMinimize = true
            expect(rescue.persist(session: s), "owned fixture replaces only its same-process acknowledged record")
        }
        return s
    }

    reset()
    w.gate.state.isQuiet = true
    engine.recoverAfterLaunch(app)
    expect(control.writes.isEmpty && surface.alphaWrites.isEmpty && engine.deferredRescues.count == 1,
           "a subject launch on a frozen desktop only queues recovery")
    w.gate.state.isQuiet = false
    control.blockFrameWrites = true
    engine.resumeRescues(desktopReady: true)
    engine.recoverAfterLaunch(app)
    tick()
    expect(control.writes == [false] && control.frameWrites == 0 && surface.alphaWrites == [1]
           && journal.dossiers == [record] && engine.minimizeTimerInterval == 0.5,
           "one inverse survives missing minimized bounds, stale AX readback and duplicated launch")
    control.minimized = false
    tick()
    expect(control.frameWrites == 1 && journal.dossiers == [record],
           "a fresh unminimized frame starts one landing; acceptance alone is not a visible result")
    control.currentFrame = saved
    surface.reportedFrame = parked
    tick()
    expect(journal.dossiers == [record], "a stale parked WindowServer frame cannot prove landing")
    surface.reportedFrame = saved
    surface.observedAlpha = 0
    tick()
    expect(journal.dossiers == [record], "a placed transparent window is not settled")
    surface.observedAlpha = 1
    tick()
    expect(journal.dossiers.isEmpty && control.writes == [false] && control.frameWrites == 1
           && surface.alphaWrites == [1] && engine.minimizeTimerInterval == 0,
           "verified launch recovery clears its exact record and disarms the existing poll")

    reset()
    engine.recoverAfterLaunch(app)
    for _ in 0..<5 { tick() }
    expect(engine.deferredRescues.isEmpty && engine.minimizeTimerInterval == 0
           && control.writes == [false] && control.frameWrites == 0 && journal.dossiers == [record],
           "a permanently stale recovery read expires without a second write or lost record")
    reset()
    engine.recoverAfterLaunch(app)
    control.minimized = false
    displays = [ReplayDisplays.primary]
    tick()
    expect(control.frameWrites == 1 && ReplayDisplays.primary.visibleFrame.contains(control.currentFrame)
           && journal.dossiers == [record], "the first landing rebases to the surviving display, never the departed one")
    surface.reportedFrame = control.currentFrame
    tick()
    expect(control.frameWrites == 1 && journal.dossiers.isEmpty, "a rebased landing must settle on the same display")
    reset()
    engine.recoverAfterLaunch(app)
    control.minimized = false
    tick(5)
    expect(control.frameWrites == 0 && journal.dossiers == [record] && engine.deferredRescues.isEmpty,
           "a readback delayed beyond the settle budget cannot move a window")
    reset()
    engine.recoverAfterLaunch(app)
    control.minimized = false
    let owned = observedSession(owned: true)
    owned.lastOwnedMinimizeAt = w.clock.now
    engine.inventory.sessions = [owned]
    tick()
    expect(control.frameWrites == 0 && journal.dossiers == [owned.savedRescue].compactMap { $0 }
           && engine.minimizeTimerInterval == 0.5, "a new live stash supersedes launch readback and retains the seam cadence")

    reset()
    surface.windowID = 43
    control.windowNumber = 43
    control.noMinimizedBounds = false
    rescue.recoverPending(reason: "original missing")
    expect(control.writes.isEmpty && surface.alphaWrites.isEmpty && journal.dossiers == [record],
           "absence alone cannot delete a live original or adopt a lookalike sibling")
    apps = [ReplayApplication(pid: app.processIdentifier + 1, bundleID: bundle, launchedAt: w.clock.now)]
    surface.pid = app.processIdentifier + 1
    rescue.recoverPending(reason: "unknown lifetime")
    expect(control.writes.isEmpty && surface.alphaWrites.isEmpty && journal.dossiers == [record],
           "a workspace omission without process death does not authorize a relaunched shape")
    apps = [app]
    surface.windowID = 42
    rescue.recoverPending(reason: "confirmed replacement owner")
    expect(control.writes.isEmpty && surface.alphaWrites.isEmpty && journal.dossiers.isEmpty,
           "an independently verified change of WindowServer owner retires only the closed original")
    reset()
    let ordinary = observedSession(owned: false)
    ordinary.shutdown(event: .appQuitting)
    expect(journal.dossiers == [record] && control.writes.isEmpty && surface.alphaWrites.isEmpty,
           "ordinary observation cannot erase an unresolved rescue at quit")
    var older = record
    older.recordedAt = Date(timeIntervalSince1970: 10)
    journal.dossiers.insert(older, at: 0)
    ordinary.shutdown(event: .windowDestroyed)
    expect(journal.dossiers == [older] && control.writes.isEmpty && surface.alphaWrites.isEmpty,
           "confirmed destruction removes the current lifetime, never an older recycled numeric identity")
    reset()
    let gone = observedSession(owned: true)
    if let event = SessionLifecyclePolicy.syncEndEvent(stashActive: false, isTemporary: false,
                                                        processStillRunning: false, windowConfirmedGone: false) {
        gone.shutdown(event: event)
    }
    expect(journal.dossiers.isEmpty && control.writes.isEmpty && control.frameWrites == 0 && surface.alphaWrites.isEmpty,
           "death racing disable releases membership without sending writes to a dead process")

    reset()
    let idle = observedSession(owned: true)
    let coordinator = ScreenSetCoordinator(environmentGate: w.gate)
    idle.onControlReady = { coordinator.controlBecameReady($0) }
    engine.inventory.sessions = [idle]
    idle.unconfirmedOwnedMinimize = true
    control.minimizeWriteStatus = .failure
    idle.shutdown(event: .visibleFallback, desktop: { RescueDesktop([display]) })
    expect(idle.pendingMinimizeRelease != nil && !idle.awaitingWindowControl && control.writes == [false],
           "a rejected inverse cannot trigger immediate validation and resubmission")
    tick(1.5)
    for _ in 0..<3 { idle.rebindWindow(appElement: w.element, windowElement: w.element) }
    expect(control.writes == [false] && control.frameWrites == 1 && idle.ownsWindowPresentation
           && !journal.dossiers.isEmpty && engine.minimizeTimerInterval == 4,
           "settle and repeated rebinds only observe unresolved idle debt")
    control.minimized = false
    surface.observedAlpha = 0
    tick(4)
    expect(!journal.dossiers.isEmpty && control.writes == [false], "missing opacity keeps idle debt without another inverse")
    surface.observedAlpha = 1
    tick(4)
    expect(journal.dossiers.isEmpty && !idle.ownsWindowPresentation && engine.minimizeTimerInterval == 0,
           "later physical visibility retires idle debt and stops the poll")

    reset()
    let unreadable = observedSession(owned: true)
    unreadable.onControlReady = { coordinator.controlBecameReady($0) }
    engine.inventory.sessions = [unreadable]
    unreadable.shutdown(event: .visibleFallback, desktop: { RescueDesktop([display]) })
    control.minimized = nil
    tick(1.5)
    expect(unreadable.awaitingWindowControl, "an unreadable inverse requests one binding validation")
    control.minimized = true
    unreadable.rebindWindow(appElement: w.element, windowElement: w.element)
    expect(unreadable.ownsWindowPresentation && !unreadable.awaitingWindowControl
           && control.writes == [false] && !journal.dossiers.isEmpty,
           "revalidation after a timeout does not reissue an inverse to a still-minimized window")

    reset()
    let noScreen = observedSession(owned: true)
    noScreen.onControlReady = { coordinator.controlBecameReady($0) }
    engine.inventory.sessions = [noScreen]
    noScreen.shutdown(event: .visibleFallback, desktop: { RescueDesktop([]) })
    let deadline = noScreen.pendingMinimizeRelease?.startedAt
    tick()
    noScreen.rebindWindow(appElement: w.element, windowElement: w.element)
    expect(deadline != nil && noScreen.pendingMinimizeRelease?.startedAt == deadline
           && noScreen.pendingVisibleFallbackOrigin == nil && control.frameWrites == 1
           && control.writes == [false] && surface.alphaWrites == [1],
           "returning displays finish just the pending landing without restarting an outstanding inverse")
    control.minimized = false
    tick(1)
    expect(journal.dossiers.isEmpty && !noScreen.ownsWindowPresentation,
           "the pre-rebind deadline still settles the combined landing")

    reset()
    let yellow = observedSession(owned: true)
    yellow.usingSharedMinimize = false
    yellow.presentation = .slideOffscreen
    yellow.phase = .expanded
    yellow.shutdown(event: .miniaturized, desktop: { RescueDesktop([display]) })
    expect(control.minimized == true && control.writes.isEmpty && yellow.isIdle && !journal.dossiers.isEmpty,
           "the system's yellow button never authorizes an inverse or a blind landing acknowledgement")
    control.minimized = false
    expect(yellow.reconcileIdleVisibilityDebt(desktop: { RescueDesktop([display]) }) && journal.dossiers.isEmpty,
           "a later system restore confirms placement missing from Dock readback")

    reset()
    control.minimized = false
    control.currentFrame = saved
    surface.observedAlpha = 0
    let detached = observedSession(owned: true)
    detached.usingSharedMinimize = false
    detached.phase = .expanded
    detached.shutdown(event: .detachedFromEdge)
    expect(control.frameWrites == 0 && !journal.dossiers.isEmpty,
           "a drag keeps its live placement without accepting a no-op alpha acknowledgement")

    reset()
    let pending = observedSession(owned: true)
    let intent = pending.recoveryIntent
    pending.pendingScreenSetRecovery = intent
    w.gate.state.isApplying = true
    pending.shutdown(event: .visibleFallback, desktop: { RescueDesktop([display]) })
    w.gate.state.isApplying = false
    engine.inventory.sessions = [pending]
    control.minimized = false
    tick(1.5)
    expect(!pending.ownsWindowPresentation && journal.dossiers.isEmpty && intent != nil
           && pending.pendingScreenSetRecovery?.placement == intent?.placement,
           "a settled visible fallback can retire its debt without canceling a retained restoration target")

    if let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] {
        let url = URL(fileURLWithPath: home).appendingPathComponent("rescue-cas/preferences.json")
        let store = RescueJournalStore(settingsURL: url)
        expect(store.upsert(older) && store.upsert(record) && store.records == [older, record],
               "same numbers in a new process do not overwrite an old journal entry")
        let stale = RescueJournalStore(settingsURL: url)
        var newer = record
        newer.recordedAt = w.clock.now
        expect(store.upsert(newer, replacing: record) && !store.remove(record) && !stale.remove(record)
               && RescueJournalStore(settingsURL: url).records == [older, newer],
               "a delayed completion or second journal writer cannot erase the latest acknowledged rescue")
        expect(store.remove(older) && RescueJournalStore(settingsURL: url).records == [newer],
               "retiring one lifetime leaves the later record intact on disk")
    } else {
        expect(false, "rescue CAS replay requires the runner's isolated home")
    }
}

private func replayDeferredRescue(_ world: ReplayWorld, _ expect: (Bool, String) -> Void) {
    let control = world.control, surface = world.surface
    let journal = ReplayJournal()
    let bundleID = "test.relaunched"
    let app = ReplayApplication(pid: 555, bundleID: bundleID)
    var running = [app]
    var displays: [DisplayGeometry] = []
    var rescue = journal.rescue(services: world.services)
    rescue.isTrusted = { true }
    rescue.runningApps = { running }
    rescue.application = { pid in running.first { $0.processIdentifier == pid } }
    rescue.processExists = { pid in running.contains { $0.processIdentifier == pid } }
    rescue.displays = { displays }
    rescue.axApplication = { _ in world.element }

    let previous = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
    let saved = CGRect(x: previous.maxX - 500, y: 100, width: 500, height: 400)
    let dossier = RescueDossier(
        subject: .init(bundleID: bundleID, processID: 554, windowNumber: 41),
        placement: .init(edge: DisplayEdge.right.rawValue, frame: StoredGeometry(saved), display: StoredGeometry(previous)),
        landing: StoredGeometry(saved.origin), recordedAt: Date(timeIntervalSince1970: 10)
    )
    journal.dossiers = [dossier]
    control.currentFrame = saved.offsetBy(dx: saved.width, dy: 0)
    control.minimized = true
    control.frameWrites = 0
    control.writes = []
    surface.pid = 555
    surface.observedAlpha = 1
    let pending = rescue.recoverPending(reason: "display unavailable")
    expect(pending.first?.match?.windowID == 42 && control.writes == [false] &&
           control.frameWrites == 0 && journal.dossiers == [dossier],
           "no-display shape rescue records the verified replacement window after undoing minimize")

    displays = [DisplayGeometry(id: "returning", frame: CGRect(x: previous.maxX, y: 0, width: 1440, height: 1080))]
    rescue.recoverPending(reason: "fresh rescue")
    expect(journal.dossiers == [dossier] && control.frameWrites == 0,
           "a fresh rescue does not adopt a healthy shape match on the returning desktop")

    let hold = SessionLifecyclePolicy.LiveRescueHold(processID: 555, windowNumber: 42)
    rescue.recoverPending(reason: "desktop ready", liveHolds: [hold], resuming: pending)
    expect(journal.dossiers == [dossier] && control.frameWrites == 0,
           "a deferred match cannot restore or clear a window now owned by a live stash")

    running = [ReplayApplication(pid: 555, bundleID: bundleID, launchedAt: Date(timeIntervalSince1970: 30))]
    rescue.recoverPending(reason: "desktop ready", resuming: pending)
    expect(journal.dossiers == [dossier] && control.frameWrites == 0,
           "a deferred match rejects a replacement process with the same PID")

    running = [app]
    var newer = dossier
    newer.subject.processID = 555
    newer.subject.windowNumber = 42
    newer.recordedAt = Date(timeIntervalSince1970: 25)
    journal.dossiers.append(newer)
    rescue.recoverPending(reason: "desktop ready", resuming: pending)
    expect(journal.dossiers == [dossier, newer] && control.frameWrites == 0,
           "a newer dossier naming the verified window takes precedence over the deferred shape match")

    journal.dossiers = [dossier]
    rescue.recoverPending(reason: "desktop ready", resuming: pending)
    expect(journal.dossiers.isEmpty && control.writes == [false] && control.frameWrites == 0,
           "the verified match clears the dossier on readback when its window is already visible")
}

final class ReplayWorld {
    static let shared = ReplayWorld()
    var focusRequests: [String] = []
    let control = FakeWindowControl()
    let surface = FakeWindowSurface()
    let spaces = FakeSpaces()
    let clock = FakeClock()
    let journal = ReplayJournal()
    let gate = EnvironmentGate()
    let element = AXUIElementCreateSystemWide()
    var pressedMouseButtons = 0
    var events: [String] = []
    lazy var services = PlatformServices(control: control, surface: surface, spaces: spaces, clock: clock)
    lazy var rescue = journal.rescue(services: services)
}

func makeSession(_ bundleID: String = "com.apple.Stickies", edge: DisplayEdge = .left,
                 expanded: Bool = false) -> StashSession {
    let w = ReplayWorld.shared
    let session = StashSession(application: ReplayApplication(pid: 2_000_000, bundleID: bundleID),
        appElement: w.element, windowElement: w.element, windowID: 42, bundleID: bundleID,
        services: w.services, environmentGate: w.gate, rescue: w.rescue, interactsWithWorkspace: false)
    session.phase = expanded ? .expanded : .collapsed
    session.edge = edge
    session.displayID = "external"
    session.presentation = edge == .left ? .systemMinimize : .slideOffscreen
    session.railKind = edge == .left ? .seamBeacon : .outerStrip
    session.restoreFrame = ReplayDisplays.initialFrame
    session.rescueDisplayFrame = ReplayDisplays.external.frame
    session.rescueVisibleFrame = ReplayDisplays.initialFrame
    session.lockedWidth = 500
    session.usingSharedMinimize = !expanded && edge == .left
    session.seamSpaceAvailability = .ready(spaceID: 1)
    return session
}
func outer(_ app: String = "test.app") -> StashSession { makeSession(app, edge: .right) }

private extension StashSession {
    func undoVisibleFallback(on desktop: RescueDesktop) -> Bool {
        undoPresentation(for: .visibleFallback, owned: true, exitDesktop: desktop, settledExpanded: false).position
    }
}
private final class ReplayMergeStrip: StashMergeStripPort {
    var onHoverSegment: ((ObjectIdentifier?) -> Void)?
    var onClickSegment: ((ObjectIdentifier) -> Void)?
    var model: StashMergeStripModel?
    func orderOut(_ sender: Any?) { model = nil }
    func present(_ model: StashMergeStripModel) { self.model = model }
    func updateHover(_ id: ObjectIdentifier?) { model?.hoveredID = id }
    func segmentAtPointer() -> ObjectIdentifier? { nil }
    func rearmHoverAfterMouseUp() {}
}

@MainActor
private final class MergeReplay {
    let sessions: [StashSession]
    let engine: StashEngine
    let host: FeatureHost
    private let coordinator: StashMergeCoordinator
    fileprivate let strip = ReplayMergeStrip()

    init(_ sessions: [StashSession], clock: FakeClock = ReplayWorld.shared.clock) {
        self.sessions = sessions
        let world = ReplayWorld.shared
        let strip = self.strip
        let coordinator = StashMergeCoordinator(clock: clock, makeStrip: { strip },
            buttonPressed: { world.pressedMouseButtons != 0 }, primaryHeight: { 1080 })
        self.coordinator = coordinator
        let engine = StashEngine(services: world.services, environmentGate: world.gate)
        self.engine = engine
        let inventory = engine.inventory, seam = engine.seam
        inventory.sessions = sessions
        let spec = FeatureCatalog.coreMerge
        let host = FeatureHost(specs: [spec], factories: [spec.id: {
            CoreMergeFeature(spec: spec, coordinator: coordinator, sessions: { inventory.sessions }, seam: seam)
        }], input: engine.input, presentation: PresentationHost(),
            snapshots: { inventory.snapshots(includeMetadata: $0) }, perform: { _ in })
        self.host = host
        inventory.onPresentationRequested = { [weak host] in host?.handle(.presentationRequested($0.mergeID, $1)) }
        inventory.onSessionChanged = { [weak host] in host?.handle(.sessionChanged($0.mergeID)) }
        inventory.onSessionExpanded = { [weak host] in host?.handle(.sessionExpanded($0.mergeID)) }
        inventory.onSessionCollapsed = { [weak host] in host?.handle(.sessionCollapsed($0.mergeID)) }
        inventory.onSessionEnded = { [weak host] session, _ in host?.handle(.sessionEnded(session.mergeID)) }
        for session in sessions { inventory.attach(session) }
        host.reconcile(desired: [:])
    }

    func shortcut(_ bundleID: String) { engine.applyAppShortcut(bundleID, sessions: sessions) }
    func hover(_ session: StashSession) -> (() -> Void)? {
        let id = ObjectIdentifier(session)
        guard strip.model?.segments.contains(where: { $0.id == id }) == true else { return nil }
        strip.onHoverSegment?(id)
        if session.railKind == .seamBeacon { engine.seam.onFeatureTarget?(session.mergeID) }
        guard let key = coordinator.groupSessions.first(where: { $0.value[session.mergeID] != nil })?.key,
              let ticket = coordinator.interactions[key]?.pending, ticket.targetID == session.mergeID else { return nil }
        let revision = session.presentationRequests.revision
        // Deliver even after cancellation to exercise the receiver's stale-ticket guard.
        return { self.coordinator.fireHover(ticket, key: key, session: session, revision: revision) }
    }

    func leave() { strip.onHoverSegment?(nil); engine.seam.onFeatureTarget?(nil) }
    var highlightedID: ObjectIdentifier? { strip.model?.activeID }
}


@MainActor
private func runFourStateReplay(_ expect: (Bool, String) -> Void) {
    let w = ReplayWorld.shared, control = w.control
    let bundle = "fixture.one-off", app = ReplayApplication(pid: w.surface.pid, bundleID: bundle)
    let other = ReplayApplication(pid: app.processIdentifier + 1, bundleID: "fixture.third-app")
    let selfApp = ReplayApplication(pid: getpid(), bundleID: "fixture.edgestash")
    let focus = StashFocusReturn(source: app, ownsWindow: { _ in true })
    expect(focus.mayReturnFocus(frontmost: app, settingsIsKey: false)
        && focus.mayReturnFocus(frontmost: selfApp, settingsIsKey: false),
           "a return to the previous app is eligible only while the stash or EdgeStash owns focus")
    expect(!focus.mayReturnFocus(frontmost: other, settingsIsKey: false)
        && !focus.mayReturnFocus(frontmost: nil, settingsIsKey: false)
        && !focus.mayReturnFocus(frontmost: selfApp, settingsIsKey: true),
           "switching to app C during app B's collapse must not reactivate app A")
    let engine = StashEngine(services: w.services, environmentGate: w.gate)
    let inventory = engine.inventory, apps = engine.settings.document.apps
    let oldFrame = control.currentFrame, oldMinimized = control.minimized, oldMetadata = control.metadata
    let originalFocus = AXUIElementCreateApplication(app.processIdentifier)
    control.focusedOverride = originalFocus
    control.currentFrame = ReplayDisplays.initialFrame
    control.minimized = false
    inventory.makeFocusedSession = { lock in
        let session = StashSession(application: lock.app, appElement: lock.appElement,
            windowElement: lock.windowElement, windowID: lock.windowID, bundleID: lock.bundleID,
            services: w.services, environmentGate: w.gate, rescue: w.rescue, interactsWithWorkspace: false)
        session.binding.installObserver()
        return session
    }
    inventory.start()
    engine.wireServices()
    engine.isRunning = true
    defer {
        ReplayDiagnostics.inspect = nil
        engine.isRunning = false
        engine.syncTimer?.invalidate()
        engine.minimizeTimer?.invalidate()
        inventory.stopObservingAppFocus()
        control.focusedOverride = nil; control.standardWindow = true; control.fullScreen = false
        control.currentFrame = oldFrame; control.minimized = oldMinimized; control.metadata = oldMetadata
    }
    let enumerations = control.enumerationReads
    guard let lock = inventory.lockFocusedWindow(in: app) else {
        expect(false, "a synthetic standard window can be locked before UI runs"); return
    }
    expect(inventory.lockFocusedWindow(in: selfApp) == nil, "the app's own focused window is never admitted")
    control.focusedOverride = AXUIElementCreateApplication(other.processIdentifier)
    func stash() { engine.stashFocusedWindow(lock, edge: .right, oneOff: true) }
    control.standardWindow = false; stash(); control.standardWindow = true
    control.minimized = true; stash(); control.minimized = false
    control.fullScreen = true; stash(); control.fullScreen = false
    expect(inventory.sessions.isEmpty && inventory.appObservers.isEmpty,
           "dialog, minimized and full-screen admission cannot install even a temporary session")
    stash()
    guard let session = inventory.sessions.first, let observer = session.binding.observer,
          let focusObserver = inventory.appObservers[app.processIdentifier]?.token else {
        expect(false, "a non-whitelisted one-off creates a single observed stash"); return
    }
    expect(inventory.sessions.count == 1 && session.sameWindow(as: originalFocus)
        && session.isTemporary && session.visualState == .stashed && session.edge == .right
        && control.enumerationReads == enumerations && apps[bundle] == nil && engine.settings.document.apps == apps,
           "one-off locks the original window before focus moves, preserves an explicit edge and does not visit siblings or whitelist the app")
    let id = session.mergeID
    let sensitive = ["FixturePrivateTitle", "PrivateFixture.md", "FixturePrivateAlias"]
    control.metadata = [kAXTitleAttribute as String: sensitive[0], kAXDocumentAttribute as String: "file:///only-in-memory/" + sensitive[1]]
    var inspected = 0, leaked = false
    ReplayDiagnostics.inspect = { fields in
        inspected += 1
        let text = String(describing: fields)
        leaked = leaked || (sensitive + ["windowTitle", "documentName", "sessionAlias"]).contains(where: text.contains)
    }
    engine.send(.setSessionAlias(id: id, alias: "   "))
    expect(session.sessionAlias == nil, "empty aliases clear without writing preferences")
    engine.send(.setSessionAlias(id: id, alias: "  " + sensitive[2] + "\n"))
    let before = control.metadataReads
    let first = session.makeSnapshot(includeMetadata: true)
    control.metadata[kAXTitleAttribute as String] = "NewFixtureTitle"
    let second = session.makeSnapshot(includeMetadata: true)
    expect(first.windowTitle == sensitive[0] && first.documentName == sensitive[1]
        && first.sessionAlias == sensitive[2], "enriched identity contains the title, basename and trimmed live alias")
    expect(second.id == first.id && second.windowID == first.windowID && second.windowTitle == first.windowTitle
        && second.documentName == first.documentName && second.sessionAlias == first.sessionAlias,
           "repeated enriched snapshots preserve the same window identity")
    expect(control.metadataReads == before + 2, "repeated enriched snapshots reuse both metadata reads")
    session.invalidateSnapshotMetadata()
    expect(session.makeSnapshot().windowTitle == nil && control.metadataReads == before + 2,
           "focus changes invalidate metadata without performing idle reads")
    expect(session.makeSnapshot(includeMetadata: true).windowTitle == "NewFixtureTitle" && control.metadataReads == before + 4,
           "the next interested snapshot refreshes identity after focus changes")
    control.fullScreen = true
    expect(inventory.session(for: lock, oneOff: true) == nil,
           "a managed window that entered full screen must not be toggled")
    control.fullScreen = false
    control.minimized = true
    expect(inventory.session(for: lock, oneOff: true) == nil,
           "external minimization is not an owned seam stash")
    control.minimized = false
    stash()
    expect(session.visualState == .pinned && session.edge == .right && session.screenSetSlot != nil,
           "the universal shortcut pins its stashed window without severing edge membership")
    stash()
    expect(session.visualState == .stashed && !session.isPinned, "a second universal shortcut collapses and unpins")
    engine.send(.peek(id: id, source: .explicit))
    expect(session.visualState == .peeking && !session.isPinned && session.leaveWatcher.leaveTimer != nil,
           "an explicit peek resumes the temporary leave watch")
    engine.dismissFocusedPeek(in: other)
    engine.dismissFocusedPeek(in: app)
    expect(session.visualState == .peeking, "Escape on a sibling or another app does not collapse this peek")
    control.focusedOverride = originalFocus
    engine.dismissFocusedPeek(in: app)
    expect(session.visualState == .stashed, "Escape returns only the foreground window's unpinned peek")
    engine.send(.pin(id: id, source: .explicit))
    engine.dismissFocusedPeek(in: app)
    expect(session.visualState == .pinned, "Escape keeps a pinned window open")
    control.rejectFrameWrites = true
    engine.send(.release(id: id))
    control.rejectFrameWrites = false
    expect(session.ownsWindowPresentation && inventory.sessions.contains { $0 === session },
           "a refused landing retains recovery ownership")
    engine.send(.release(id: id))
    expect(session.visualState == .idle && session.sessionAlias == nil && session.edge == nil
        && session.screenSetSlot == nil && inventory.sessions.isEmpty && inventory.appObservers.isEmpty
        && observer.cancelled.isCancelled && focusObserver.cancelled.isCancelled && engine.settings.document.apps == apps,
           "release clears the alias, edge and both observers without writing app membership")
    control.focusedOverride = AXUIElementCreateApplication(other.processIdentifier)
    // A periodic scan copied a healthy one-off reference, then its separate role check failed.
    let fast = WindowInventoryService.readWindows(control: control, appElement: lock.appElement,
        known: [(originalFocus, lock.windowID)], trackedNumbers: [lock.windowID])
    if let fresh = inventory.session(for: lock, oneOff: true) {
        fresh.binding.awaitingWindowControl = true
        _ = inventory.reconcile(fast, app: app, bundleID: bundle, appElement: lock.appElement)
        expect(fresh.awaitingWindowControl, "a cached one-off reference cannot validate its own failed role check")
        inventory.endAllSessions(.windowDestroyed)
    } else { expect(false, "the released window can be observed as a fresh one-off") }
    let retired = (0..<16).map { _ in autoreleasepool { outer(bundle).mergeID } }
    let replacement = outer(bundle)
    inventory.sessions = [replacement]
    for id in retired { engine.send(.setSessionAlias(id: id, alias: "Old selection")) }
    expect(Set(retired + [replacement.mergeID]).count == retired.count + 1 && replacement.sessionAlias == nil,
           "a retired snapshot ID cannot alias a replacement even when its PID and window number match")
    inventory.sessions.removeAll()
    expect(inspected > 0 && !leaked, "session diagnostics contain no private identity field names or values")
}

private func runInventoryReplay(_ expect: (Bool, String) -> Void) {
    let w = ReplayWorld.shared, control = FakeWindowControl()
    let slow = ReplayApplication(pid: 2_000_005, bundleID: "fixture.slow")
    let healthy = ReplayApplication(pid: 2_000_006, bundleID: "fixture.healthy")
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0), other = DispatchSemaphore(value: 0)
    control.onFocusRead = { element in
        var pid: pid_t = 0
        guard !Thread.isMainThread, AXUIElementGetPid(element, &pid) == .success else { return }
        if pid == slow.processIdentifier { entered.signal(); _ = release.wait(timeout: .now() + 0.5) }
        if pid == healthy.processIdentifier { other.signal() }
    }
    let inventory = WindowInventoryService(services: .init(control: control, surface: w.surface,
        spaces: w.spaces, clock: w.clock), environmentGate: w.gate)
    inventory.start()
    var resumed = false
    inventory.scheduleScans([slow, healthy], afterValidation: { resumed = true })
    expect(entered.wait(timeout: .now() + 0.5) == .success && other.wait(timeout: .now() + 0.5) == .success,
           "wake validation starts the healthy PID without waiting on slow AX or blocking main")
    inventory.stopObservingAppFocus()
    release.signal()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
    expect(!resumed && inventory.pendingReads.isEmpty, "stopping a wake sweep retires its reads and its rescue continuation")
    inventory.start()
    let retained = makeSession("fixture.temporary")
    retained.markTemporary()
    retained.binding.installObserver()
    let old = retained.binding.observer!
    inventory.sessions = [retained]
    inventory.attach(retained)
    inventory.watchFocusedWindow(app: retained.application, appElement: retained.appElement)
    let oldFocus = inventory.appObservers[retained.pid]?.token
    old.receive(old, w.element, kAXUIElementDestroyedNotification)
    retained.onEnded?(retained, .detachedFromEdge)
    w.clock.drain()
    expect(oldFocus?.cancelled.isCancelled == true && inventory.appObservers[retained.pid] == nil,
           "the last one-off in an otherwise disabled app retires its PID focus subscription immediately")
    expect(old.cancelled.isCancelled && !retained.awaitingWindowControl && retained.binding.observer == nil,
           "removing a still-retained one-off kills its observer and queued destruction immediately")
    inventory.onSessionDiscovered = { _ in inventory.stopObservingAppFocus(); inventory.endAllSessions(.appQuitting) }
    let lock = inventory.lockFocusedWindow(in: healthy)
    let result = lock.flatMap { inventory.session(for: $0, oneOff: true) }
    expect(lock != nil && inventory.sessions.isEmpty && result == nil,
           "a discovery subscriber stopping the engine cannot leave a retired session available to capture")
}

private func runObserverReplay(_ expect: (Bool, String) -> Void) {
    let slowPID: pid_t = 2_000_003, healthyPID: pid_t = 2_000_004
    let slow = AXUIElementCreateApplication(slowPID), equal = AXUIElementCreateApplication(slowPID)
    let healthy = AXUIElementCreateApplication(healthyPID)
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let ready = DispatchSemaphore(value: 0)
    let lanes = AXProcessLanes { element, timeout in
        if !Thread.isMainThread, timeout == 0.5 {
            if element === equal { entered.signal(); _ = release.wait(timeout: .now() + 0.5) }
            if element === healthy { ready.signal() }
        }
        return .cannotComplete  // No observer or foreign notification IPC can be created.
    }
    func ticket(_ pid: pid_t, _ element: AXUIElement) -> AXNotificationRegistration {
        AXNotificationRegistration(pid: pid, element: element, names: [kAXMovedNotification]) { _, _, _ in }
    }
    let port = LiveWindowControlPort(lanes: lanes)
    let first = ticket(slowPID, equal), second = ticket(healthyPID, healthy)
    port.registerNotifications([first])
    expect(slow !== equal && CFEqual(slow, equal) && entered.wait(timeout: .now() + 0.5) == .success,
           "observer registration configures the actual, not merely equal, target off main")
    port.registerNotifications([second])
    expect(ready.wait(timeout: .now() + 0.5) == .success, "a stalled observer registration cannot block a healthy PID")
    release.signal()
    first.invalidate()
    second.invalidate()

    var context = CFRunLoopSourceContext()
    context.perform = { _ in }
    let source = CFRunLoopSourceCreate(nil, 0, &context)!
    var owner: NSObject? = NSObject()
    weak var retained = owner
    first.attach(source, retaining: owner!)
    expect(!CFRunLoopContainsSource(CFRunLoopGetMain(), source, .defaultMode),
           "an observer completed after a rebind or stop never gets installed")
    let current = ticket(healthyPID, healthy)
    current.attach(source, retaining: owner!)
    owner = nil
    expect(retained != nil && CFRunLoopContainsSource(CFRunLoopGetMain(), source, .defaultMode),
           "a current source keeps its observer alive")
    current.invalidate()
    expect(retained == nil && !CFRunLoopSourceIsValid(source)
        && !CFRunLoopContainsSource(CFRunLoopGetMain(), source, .defaultMode),
           "teardown removes and invalidates the source before releasing its observer")

    let world = ReplayWorld.shared
    let old = world.control.frameWrites
    let frame = world.control.currentFrame
    let slide = StashAnimator.Slide(target: world.element, span: 0, refundsClock: false,
        plan: .init(motion: .slide, origin: frame.origin, destination: frame.origin, size: frame.size,
                    collapsing: true, edge: .right, reduceMotion: true, canSetOpacity: false),
        windowID: nil, services: world.services)
    var placed = false
    let animator = StashAnimator()
    withExtendedLifetime(animator) { animator.begin(slide) { placed = $0 } }
    expect(placed && world.control.frameWrites > old, "the actual animator's terminal write uses its session control port")
}

private func runPocketArbitrationReplay(_ expect: (Bool, String) -> Void) {
    let world = ReplayWorld.shared, subject = outer("test.pocket.arbitration")
    let settings = SettingsRepository(at: PreferenceStore.fileURL.deletingLastPathComponent().appendingPathComponent("pocket-test/store.json"))
    settings.document.apps[subject.bundleID] = AppStashProfile(stashOn: true)
    subject.phase = .idle
    let inventory = WindowInventoryService(services: world.services, environmentGate: world.gate, settings: settings)
    inventory.sessions = [subject]
    let frame = world.control.currentFrame, down = CGPoint(x: frame.midX, y: frame.midY)
    let up = CGPoint(x: frame.minX + 32, y: frame.midY)
    world.surface.hits = [.init(windowID: 42, pid: subject.pid, frame: frame)]
    var emit: ((InputMonitorService.Signal) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { emit = $0; return .init(enable: {}, remove: {}) },
        fallback: { _ in {} }, pointer: { _ in {} }, flags: { 0 }, secure: { false }))
    let capture = CaptureGestureController(inventory: inventory, input: input, settings: settings, services: world.services)
    let shift = NSEvent.ModifierFlags.shift.rawValue
    var active = true
    capture.pocketIsActive = { active }
    capture.start(); input.start()
    defer { capture.stop(); input.stop(); world.surface.hits = [] }

    emit?(.input(.leftDown(down, 1), shift))
    emit?(.input(.keyDown(53, shift, 2), shift))
    emit?(.input(.flagsChanged(56, 0, 3), 0))
    emit?(.input(.leftUp(up, 4), 0))
    expect(capture.gesture == nil && capture.retry == nil && subject.isIdle,
           "cancelling a Shift pocket on a listed window cannot submit a second passive stash")

    emit?(.input(.leftDown(down, 5), 0))
    expect(capture.gesture?.session === subject, "ordinary listed-window drags retain passive capture")
    emit?(.input(.flagsChanged(56, shift, 6), shift))
    emit?(.input(.flagsChanged(56, 0, 7), 0))
    emit?(.input(.leftUp(up, 8), 0))
    expect(capture.gesture == nil && capture.retry == nil, "Shift claimed mid-drag cannot fall back on release")

    active = false
    emit?(.input(.leftDown(down, 9), shift))
    emit?(.input(.leftUp(up, 10), shift))
    let retry = capture.retry
    expect(retry != nil && capture.gesture?.session === subject, "Lab OFF retains the ordinary delayed passive capture")
    active = true
    emit?(.input(.flagsChanged(56, 0, 11), 0))
    emit?(.input(.flagsChanged(56, shift, 12), shift))
    expect(capture.retry == nil && retry?.isCancelled == true, "a Shift claim retires a pending passive geometry retry")

    let control = world.control
    let previousID = control.windowNumber, previousFocus = control.focusedOverride, previousHook = control.onFocusRead
    defer {
        control.currentFrame = frame; control.windowNumber = previousID
        control.focusedOverride = previousFocus; control.onFocusRead = previousHook
    }
    inventory.start()
    control.windowNumber = 42
    control.focusedOverride = AXUIElementCreateApplication(subject.pid + 1)
    let reads = control.enumerationReads
    let locked = inventory.lockWindow(in: subject.application, windowID: 42)
    expect(locked?.windowID == 42 && control.enumerationReads == reads + 1,
           "an unfocused pocket target is found by owner and exact ID, not current focus")
    expect(inventory.lockWindow(in: subject.application, windowID: 43) == nil,
           "the unfocused fallback never locks a different window")
    let original = inventory.captureReadiness(in: subject.application, windowID: 42)
    expect(original() == .ready, "an idle same-generation window is ready for an exact AX lock")
    control.onFocusRead = { _ in inventory.invalidatePendingDiscovery() }
    let beforeInvalidation = control.enumerationReads
    expect(inventory.lockWindow(in: subject.application, windowID: 42) == nil &&
           control.enumerationReads == beforeInvalidation,
           "invalidating discovery during focus read cannot restart the old click in a fresh generation")
    expect(original() == .invalidated, "delayed pocket admission cannot cross discovery generations")
    control.onFocusRead = nil
    control.focusedOverride = nil

    subject.windowID = nil
    control.windowNumber = 43
    emit?(.input(.leftDown(down, 13), 0))
    emit?(.input(.leftUp(up, 14), 0))
    expect(subject.windowID == nil && capture.gesture == nil && capture.retry == nil,
           "an unnumbered candidate cannot acquire the CG ID of a clicked sibling")
    control.windowNumber = 0
    emit?(.input(.leftDown(down, 15), 0))
    emit?(.input(.leftUp(up, 16), 0))
    expect(subject.windowID == nil && capture.retry != nil,
           "unreadable identity remains unassigned and gets a bounded retry")
    control.windowNumber = 42
    capture.retry?.perform()
    expect(subject.windowID == 42 && capture.retry != nil,
           "a delayed exact identity can resume pending drag geometry")
    let oldBinding = inventory.captureReadiness(in: subject.application, windowID: 42)
    subject.uninstallObserver()
    expect(oldBinding() == .invalidated, "a new binding retires the delayed drop for the previous AX reference")
    capture.retry?.perform()
    expect(capture.gesture == nil && capture.retry == nil,
           "a rebind invalidates pending capture even if the window number is unchanged")

    subject.pendingVisibleFallbackOrigin = frame.origin
    emit?(.input(.leftDown(down, 17), shift))
    control.currentFrame = frame.offsetBy(dx: 22, dy: 0)
    emit?(.input(.flagsChanged(56, 0, 18), 0))
    emit?(.input(.leftUp(up, 19), 0))
    expect(subject.isIdle && subject.pendingVisibleFallbackOrigin == nil &&
           capture.gesture == nil && capture.retry == nil,
           "moving a pending fallback with Shift retires recovery without a second passive drop")
    control.currentFrame = frame
    subject.pendingVisibleFallbackOrigin = frame.origin
    emit?(.input(.leftDown(down, 20), 0))
    capture.claimShakeDrag()
    control.currentFrame = frame.offsetBy(dx: -22, dy: 0)
    emit?(.input(.leftUp(up, 21), 0))
    expect(subject.isIdle && subject.pendingVisibleFallbackOrigin == nil &&
           capture.gesture == nil && capture.retry == nil,
           "Shake also leaves only the manual fallback cancellation for that exact window")

    subject.phase = .expanded
    control.currentFrame = frame
    world.surface.hits = [.init(windowID: 43, pid: subject.pid, frame: frame)]
    emit?(.input(.leftDown(down, 22), 0))
    control.currentFrame = frame.offsetBy(dx: 22, dy: 0)
    emit?(.input(.leftUp(up, 23), 0))
    expect(!subject.externalGeometryWasDragged, "a sibling's mouse-down never owns an expanded window's movement")
    control.currentFrame = frame
    world.surface.hits = [.init(windowID: 42, pid: subject.pid, frame: frame)]
    emit?(.input(.leftDown(down, 24), shift))
    control.currentFrame = frame.offsetBy(dx: 22, dy: 0)
    emit?(.input(.leftUp(up, 25), shift))
    expect(subject.externalGeometryWasDragged && subject.pendingGeometryDetach != nil,
           "an expanded window's own translated press still owns its drag-back with Shift held")
    subject.pendingGeometryDetach?.cancel()
}

private func runEngineServiceReplay(_ expect: (Bool, String) -> Void) {
    var send: ((InputMonitorService.Signal) -> Void)?
    var fallback: ((InputMonitorService.Signal) -> Void)?
    var enabled = 0, removed = 0, pointerStarts = 0, pointerStops = 0, fallbacks = 0, fallbackStops = 0
    var secure = false
    let input = InputMonitorService(sources: .init(tap: { receive in
        send = receive
        return .init(enable: { enabled += 1 }, remove: { removed += 1 })
    }, fallback: { receive in
        fallbacks += 1
        fallback = receive
        return { fallbackStops += 1 }
    }, pointer: { _ in
        pointerStarts += 1
        return { pointerStops += 1 }
    }, flags: { 0 }, secure: { secure }))
    var events: [String] = []
    let collect: (InputMonitorService.Event) -> Void = { event in
        switch event {
        case .leftDown: events.append("down")
        case .leftUp: events.append("up")
        case .flagsChanged: events.append("flags")
        case .keyDown: events.append("key")
        default: break
        }
    }
    _ = input.subscribe(collect)
    input.start()
    let w = ReplayWorld.shared
    let inventory = WindowInventoryService(services: w.services, environmentGate: w.gate)
    let seam = SeamApproachController(inventory: inventory, input: input,
                                      displays: .shared, environmentGate: w.gate)
    seam.start()
    expect(pointerStarts == 0, "no pointer monitor is allocated without a seam or feature subscriber")
    let subject = makeSession(expanded: true)
    inventory.sessions = [subject]
    inventory.attach(subject)
    let before = w.control.metadataReads
    subject.onChanged?(subject)
    expect(w.control.metadataReads == before, "an unobserved inventory change does not query window metadata")
    var received: [SessionSnapshot] = []
    inventory.onSnapshotsChanged = { received = $0 }
    subject.onChanged?(subject)
    expect(received.map(\.id) == [subject.mergeID] && w.control.metadataReads == before,
           "ordinary snapshot subscribers do not trigger idle title or document reads")
    let enriched = inventory.snapshots(includeMetadata: true)
    expect(enriched.map(\.id) == [subject.mergeID] && w.control.metadataReads == before + 2,
           "an active snapshot consumer receives the requested live identity metadata")
    inventory.onSnapshotsChanged = nil
    subject.onChanged?(subject)
    expect(w.control.metadataReads == before + 2, "dropping the snapshot consumer immediately stops metadata reads")
    seam.updateDemand()
    expect(pointerStarts == 0, "an expanded seam alone does not subscribe to pointer motion")
    subject.phase = .collapsed
    seam.updateDemand()
    expect(pointerStarts == 1 && pointerStops == 0, "a collapsed reachable seam acquires exactly one real monitor lease")
    let extra = input.trackPointer { _ in }
    seam.updateDemand()
    subject.phase = .expanded
    seam.updateDemand()
    expect(pointerStarts == 1 && pointerStops == 0, "a second subscriber shares the source and keeps it after expansion")
    input.unsubscribe(extra)
    expect(pointerStops == 1, "the last release removes the physical pointer monitor immediately")
    subject.phase = .collapsed
    seam.updateDemand()
    expect(pointerStarts == 2, "a new collapse rearms pointer demand after all prior subscribers left")

    let command = NSEvent.ModifierFlags.command.rawValue
    let capsCommand = command | NSEvent.ModifierFlags.capsLock.rawValue
    var invocations = 0
    let lease = StashHotkeys.registerFeatureChord(.init(mods: command, key: 39), in: input, active: { true }) { invocations += 1 }
    send?(.input(.keyDown(38, capsCommand, 0), capsCommand))
    send?(.input(.keyDown(39, 0, 0), 0))
    send?(.input(.keyDown(39, capsCommand, 0), capsCommand))
    expect(invocations == 1, "a shared Lab chord requires its key and normalizes unrelated modifier flags")
    if let press = CGEvent(keyboardEventSource: nil, virtualKey: 39, keyDown: true) {
        press.flags = .maskCommand
        for repeatFlag in [0, 1, 1, 0] {
            press.setIntegerValueField(.keyboardEventAutorepeat, value: Int64(repeatFlag))
            if let event = InputMonitorService.tapSignal(type: .keyDown, event: press) { send?(event) }
        }
        expect(invocations == 3, "held Lab chords act once per physical press, not per system repeat")
    } else { expect(false, "synthetic key event available") }
    let beforeRevocation = invocations
    input.unsubscribe(lease)
    send?(.input(.keyDown(39, capsCommand, 0), capsCommand))
    expect(invocations == beforeRevocation, "a revoked Lab chord cannot fire on the existing input stream")
    events.removeAll()

    let shift = NSEvent.ModifierFlags.shift.rawValue
    send?(.input(.leftDown(.zero, 1), 0))
    send?(.input(.flagsChanged(56, shift, 2), shift))
    send?(.timeout)
    send?(.input(.leftUp(.zero, 3), 0))
    expect(events == ["down", "flags", "up"] && enabled == 1 && input.modifierFlags == 0,
           "timeout recovers, resynchronizes flags, and preserves ordered mouse-up")
    secure = true
    send?(.input(.keyDown(48, shift, 4), shift))
    expect(events.count == 3 && input.modifierFlags == 0, "secure keyboard input does not reach gesture consumers")
    secure = false
    send?(.input(.flagsChanged(56, 0, 5), 0))
    expect(events.last == "flags" && input.modifierFlags == 0, "leaving secure input restores the observed modifier state")
    send?(.userDisabled)
    send?(.timeout)
    send?(.input(.leftDown(.zero, 6), 0))
    expect(enabled == 1 && fallbacks == 0 && pointerStops == 2 && events.count == 4,
           "user-disabled input is not re-enabled or replaced with a global fallback")
    let prior = send
    seam.stop()
    input.stop()
    _ = input.subscribe(collect)
    input.start()
    prior?(.input(.leftDown(.zero, 7), 0))
    expect(events.count == 4, "a queued tap callback from an earlier engine run is discarded")
    for _ in 0..<3 { send?(.timeout) }
    send?(.input(.leftDown(.zero, 8), 0))
    for _ in 0..<3 { send?(.timeout) }
    expect(enabled == 7 && fallbacks == 0, "healthy input resets the consecutive timeout budget")
    send?(.timeout)
    fallback?(.input(.leftUp(.zero, 9), 0))
    expect(enabled == 7 && removed == 2 && fallbacks == 1 && events.suffix(2) == ["down", "up"],
           "repeated timeout retires the tap after three retries and fallback still delivers release")
    events.removeAll()
    _ = input.subscribe { event in
        if case .leftDown = event { fallback?(.input(.leftUp(.zero, 11), 0)) }
    }
    var nextListener: [String] = []
    _ = input.subscribe { event in
        switch event {
        case .leftDown: nextListener.append("down")
        case .leftUp: nextListener.append("up")
        default: break
        }
    }
    fallback?(.input(.leftDown(.zero, 10), 0))
    expect(nextListener == ["down", "up"], "nested broker delivery preserves button order for every subscriber")
    send?(.userDisabled)
    fallback?(.input(.leftDown(.zero, 12), 0))
    expect(fallbackStops == 1 && events == ["down", "up"],
           "a queued user disable retires the fallback for that same tap run")
    input.stop()
    fallback?(.input(.leftDown(.zero, 10), 0))
    expect(fallbackStops == 1 && events.last == "up", "fallback teardown rejects late callbacks")
}

@main enum Replay {
    static func main() {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/")
        else { fatalError("Missing isolated home") }
        let world = ReplayWorld.shared
        let clock = world.clock, control = world.control, spaces = world.spaces, surface = world.surface
        var assertions = 0
        var failures: [String] = []
        func expect(_ value: Bool, _ message: String) {
            assertions += 1
            if !value { failures.append(message) }
        }
        func report() {
            if !failures.isEmpty {
                for failure in failures { fputs("FAIL: \(failure)\n", stderr) }
            } else {
                print("PASS: session recovery replay (\(assertions) assertions).")
            }
        }
        do {
            let session = makeSession()
            var unavailable = 0
            session.onControlUnavailable = { _ in unavailable += 1 }
            let destroyed = kAXUIElementDestroyedNotification as String
            session.binding.enqueueNotification(destroyed, element: world.element, generation: session.windowBindingGeneration)
            session.rebindWindow(appElement: world.element, windowElement: world.element)
            clock.drain()
            expect(unavailable == 0 && !session.awaitingWindowControl, "a queued destruction cannot detach a rebound window")
            control.metadata = [kAXTitleAttribute as String: "Fixture", kAXDocumentAttribute as String: "file:///isolated/Test%20File.txt"]
            expect(session.readWindowTitle() == "Fixture" && session.readDocumentName() == "Test File.txt",
                   "binding returns transient title and document basename only")
            var moved = 0
            session.binding.onWindowMoved = { moved += 1 }
            session.binding.enqueueNotification(kAXMovedNotification as String, element: world.element,
                                                generation: session.windowBindingGeneration)
            clock.drain()
            expect(moved == 1 && unavailable == 0, "typed move delivery cannot become a destroy notification")
            session.binding.enqueueNotification(destroyed, element: world.element, generation: session.windowBindingGeneration)
            clock.drain()
            expect(unavailable == 1 && session.awaitingWindowControl && session.readWindowTitle() == nil,
                   "the new binding still receives destruction and then refuses metadata")
            control.metadata = [:]
        }
        do {
            let session = outer()
            let frame = ReplayDisplays.initialFrame
            session.showMarker(windowQuartz: frame)
            session.hideMarker()
            let oldDismissal = session.marker.finishDismissal
            session.showMarker(windowQuartz: frame)
            oldDismissal?()
            expect(oldDismissal != nil && session.marker.isVisible, "a stale fade must not order out a re-presented marker")
            session.hideMarker()
            session.marker.finishDismissal?()
            expect(!session.marker.isVisible, "the current dismissal still orders out the marker")
        }
        do {
            let driver = ConfirmationDriver()
            let request = (WindowWriteConfirmation(now: clock.uptime), StashSessionPhase.collapsed, CGRect.zero, false)
            driver.minimizeConfirmation = request
            let earlier = driver.generation
            driver.cancelAll()
            driver.minimizeConfirmation = request
            expect(driver.observeMinimize(minimized: true, now: clock.uptime, generation: earlier) == nil
                   && driver.observeMinimize(minimized: true, now: clock.uptime, generation: driver.generation) == .confirmed,
                   "a cancelled confirmation cannot commit the next hide at the same epoch")
        }
        do {
            let session = makeSession("test.denied-collapse", expanded: true)
            session.startLeaveWatch()
            control.canMinimize = false
            let refused = !session.collapse()
            control.canMinimize = true
            expect(refused && !session.busy && session.leaveWatcher.leaveTimer?.isValid == true,
                   "an immediate collapse refusal resumes the expanded leave poll after the busy gate clears")
        }
        do {
            var session: StashSession? = makeSession("test.leave", edge: .right, expanded: true)
            session!.startLeaveWatch()
            let first = session!.leaveWatcher.leaveTimer
            expect(first?.isValid == true, "expanded unpinned session owns its leave poll")
            session!.togglePin()
            expect(first?.isValid == false && session!.leaveWatcher.leaveTimer == nil, "pin synchronously cancels its leave poll")
            session!.togglePin()
            let beforeCancel = session!.leaveWatcher.leaveTimer
            session!.prepareForScreenSetChange()
            expect(beforeCancel?.isValid == false && session!.leaveWatcher.leaveTimer == nil, "animation cancellation stops the leave poll")
            session!.resumeAfterScreenSetChange()
            let beforeCollapse = session!.leaveWatcher.leaveTimer
            let accepted = session!.collapse()
            expect(accepted && beforeCollapse?.isValid == false && session!.leaveWatcher.leaveTimer == nil,
                   "collapse cancels the expanded leave poll")
            session = makeSession("test.finalize", edge: .right, expanded: true)
            session!.startLeaveWatch()
            let finalTimer = session!.leaveWatcher.leaveTimer
            weak var oldSession = session
            session = nil
            expect(oldSession == nil && finalTimer?.isValid == false, "teardown releases the session and cancels its leave poll")
        }
        do {
            let first = makeSession(), second = makeSession(), sibling = makeSession()
            let engine = StashEngine(services: ReplayWorld.shared.services, environmentGate: ReplayWorld.shared.gate)
            engine.inventory.remember(second)
            engine.inventory.remember(sibling)
            expect(engine.inventory.preferred(in: [first, second], bundleID: first.bundleID) === second
                   && engine.inventory.preferred(in: [first, second, sibling], bundleID: first.bundleID) === sibling,
                   "a process switch keeps its own last window, while a bundle command keeps the overall last")
            expect(engine.inventory.preferred(in: [first, makeSession()], bundleID: first.bundleID) === first,
                   "a newly discovered window inherits no departed window's rank")
        }

        do {
            let first = ScreenSetCoordinator(), second = ScreenSetCoordinator()
            first.beginQuiet()
            first.handleDisplayReconfiguration(display: 1, began: true, flags: 0)
            first.environmentGate.state.isApplying = true
            second.invalidate()
            expect(first.environmentGate.state.isApplying && first.environmentGate.state.isQuiet
                   && first.environmentGate.state.isReconfiguringDisplays && !second.environmentGate.state.blocksUserGeometry,
                   "production coordinator gates isolate all three flags and invalidation")
            first.invalidate()
        }

        // Reject configuration of the new application reference before any attribute IPC.
        for priority: AXProcessLanes.Priority in [.animation, .interactive, .discovery] {
            let pid: pid_t = 2_000_000
            let target = AXUIElementCreateApplication(pid)
            var handles: [AXUIElement] = [], timeouts: [Float] = []
            let lanes = AXProcessLanes { handle, timeout in
                handles.append(handle)
                timeouts.append(timeout)
                return handles.count == 1 ? .success : .invalidUIElement
            }
            let port = LiveWindowControlPort(lanes: lanes)
            let finished = DispatchGroup()
            var accepted = true
            finished.enter()
            precondition(lanes.enqueue(pid: pid, priority: priority) {
                accepted = port.setFrame(target, ReplayDisplays.initialFrame)
                finished.leave()
            })
            finished.wait()
            let expected: Float = priority == .animation ? 0.15 : (priority == .interactive ? 0.35 : 0.5)
            expect(!accepted && timeouts == [expected, expected] && handles[0] === target
                   && handles[1] !== target && CFEqual(handles[1], target),
                   "frame writes configure both distinct handle references at the active lane timeout")
        }

        func pendingRecovery(expanded: Bool = false, outer: Bool = false, blockFrame: Bool = false) -> StashSession {
            clock.time = 100
            clock.pending = []
            world.gate.state.isApplying = false
            control.minimized = false
            control.currentFrame = CGRect(x: 1440, y: 50, width: 500, height: 400)
            control.writes = []
            control.frameWrites = 0
            control.syncDeminimize = true
            control.blockFrameWrites = blockFrame
            control.clampMenuBarOffset = 0
            surface.observedAlpha = expanded ? 0 : 1
            spaces.preparations = 0
            spaces.confirmations = 0
            spaces.delayPreparation = false
            spaces.delayedPreparations = []
            let session = makeSession()
            if outer { session.edge = .right; session.presentation = .slideOffscreen; session.usingSharedMinimize = false }
            if expanded { session.phase = .expanded; session.usingSharedMinimize = false }
            let intent = session.recoveryIntent!
            expect(session.reconcileScreenSetPresentation() == .waitingForControl,
                   "accepted recovery writes wait for observed appearance")
            session.pendingScreenSetRecovery = intent
            session.recoveryEpochActive = true
            session.needsScreenSetRepair = true
            expect(session.busy && session.pendingPresentation != nil, "recovery confirmation owns the busy gate")
            return session
        }
        func confirm(_ session: StashSession) -> ScreenSetApplicationResult {
            clock.time = 100.624
            world.gate.state.isApplying = true
            let result = session.reconcileScreenSetPresentation()
            world.gate.state.isApplying = false
            return result
        }

        // MARK: session_recovery latest named request survives delayed minimize.
        let delayed = pendingRecovery()
        guard delayed.busy else { report(); exit(1) }
        let frameWrites = control.frameWrites
        expect(delayed.expand(fromDock: true), "a shortcut queues during recovery")
        expect(delayed.phase == .collapsed && delayed.pendingPresentation != nil && control.writes == [true],
               "stale false cannot commit an external Dock reveal or cancel the owned minimize")
        let target = delayed.pendingScreenSetRecovery!
        expect(delayed.applyScreenSetSlot(displayID: "external", edge: .left, intent: target) == .waitingForControl
               && control.frameWrites == frameWrites && delayed.desiredPresentationIsExpanded,
               "same-target retry is read-only and preserves the queued shortcut")
        control.minimized = true
        expect(confirm(delayed) == .succeeded && delayed.phase == .collapsed && !delayed.busy,
               "confirmation commits before replaying the shortcut")
        expect(spaces.preparations == 0 && clock.pending.count == 1,
               "a named reveal waits until the coordinator write guard ends")
        clock.drain()
        expect(delayed.phase == .expanded && !delayed.busy && control.writes == [true, false],
               "the delayed minimize is followed by the queued safe reveal")
        expect(spaces.preparations == 1 && spaces.confirmations == 4,
               "replay rechecks the target Space after final physical readback")
        expect(ManagedMinimizeNotificationPolicy.action(for: .miniaturized, phase: delayed.phase,
            ownsCollapsedMinimize: delayed.usingSharedMinimize, revealInFlight: delayed.restoringShared,
            observedMinimized: control.minimized, presentation: delayed.presentation) == .ignore,
               "the late minimize notification cannot recollapse the completed reveal")

        let toggled = pendingRecovery()
        expect(toggled.expand(fromDock: true) && toggled.collapse(), "opposite named requests are accepted while waiting")
        control.minimized = true
        expect(confirm(toggled) == .succeeded, "the owned write still confirms after a toggle")
        clock.drain()
        expect(toggled.phase == .collapsed && control.writes == [true]
               && spaces.preparations == 0, "the newest collapse cancels the older queued reveal")

        let expanded = pendingRecovery(expanded: true)
        expect(expanded.collapse() && expanded.expand(fromDock: true), "expanded recovery keeps one newest target too")
        surface.observedAlpha = 1
        expect(confirm(expanded) == .succeeded, "expanded appearance confirms")
        clock.drain()
        expect(expanded.phase == .expanded && control.writes.isEmpty,
               "the newest expand cancels a queued collapse without a minimize")

        // macOS 27 field regression: CGWindowList reports alpha == 1 even after
        // acknowledged setAlpha(0); zero-overlap offscreen parking confirms immediately.
        do {
            clock.time = 100
            control.minimized = false
            control.currentFrame = CGRect(x: 1440, y: 50, width: 500, height: 400)
            control.writes = []
            control.frameWrites = 0
            control.blockFrameWrites = false
            surface.observedAlpha = 1
            let outerImmediate = makeSession()
            outerImmediate.edge = .right
            outerImmediate.presentation = .slideOffscreen
            outerImmediate.usingSharedMinimize = false
            expect(outerImmediate.reconcileScreenSetPresentation() == .succeeded
                   && !outerImmediate.busy && outerImmediate.pendingPresentation == nil,
                   "outer-edge zero-overlap parking confirms without deadlocking on kCGWindowAlpha == 1")
        }

        // Route A lazy conversion: exposing a collapsed minimized seam edge keeps it minimized without writes.
        do {
            control.minimized = true
            control.writes = []
            control.frameWrites = 0
            let lazySeam = makeSession()
            lazySeam.edge = .right
            lazySeam.presentation = .systemMinimize
            lazySeam.usingSharedMinimize = true
            expect(lazySeam.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
                   && lazySeam.presentation == .systemMinimize && lazySeam.usingSharedMinimize
                   && control.writes.isEmpty && control.frameWrites == 0,
                   "Route A lazy conversion keeps an already-minimized collapsed seam window minimized when its edge becomes exposed")
        }

        // Async seam reveal (Stickies ~0.6s AXMinimized lag) + menu-bar Y clamp acceptance.
        do {
            clock.time = 100
            control.minimized = true
            control.syncDeminimize = false
            control.blockFrameWrites = false
            control.clampMenuBarOffset = 24
            control.writes = []
            control.frameWrites = 0
            spaces.preparations = 0
            spaces.confirmations = 0
            let asyncSeam = makeSession()
            expect(asyncSeam.expand(fromDock: true) && asyncSeam.busy && asyncSeam.restoringShared
                   && asyncSeam.pendingSeamReveal != nil && control.writes == [false],
                   "async AX deminimize waits in pendingSeamReveal without prematurely re-minimizing")
            clock.time = 100.3
            expect(asyncSeam.reconcilePendingWindowWrites() && asyncSeam.isCollapsed && control.writes == [false],
                   "delayed AXMinimized stays pending while still true")
            clock.time = 100.624
            control.minimized = false
            expect(asyncSeam.reconcilePendingWindowWrites() && asyncSeam.isExpanded && !asyncSeam.busy
                   && !asyncSeam.usingSharedMinimize && control.writes == [false],
                   "async seam reveal commits cleanly once deminimize settles, tolerating menu-bar Y clamping")
            control.syncDeminimize = true
            control.clampMenuBarOffset = 0
        }

        control.canMinimize = false
        let expired = pendingRecovery(outer: true, blockFrame: true)
        expect(expired.expand(fromDock: true), "outer recovery also queues the named reveal")
        clock.time = 101.5
        expect(expired.reconcileScreenSetPresentation() == .failed && !expired.busy
               && expired.pendingPresentation == nil, "persistent unparked frame mismatch expires and clears the busy gate")
        clock.drain()
        expect(expired.phase == .collapsed && !expired.desiredPresentationIsExpanded,
               "failed confirmation cannot replay an unverified transition")
        control.canMinimize = true
        control.blockFrameWrites = false

        let superseded = pendingRecovery()
        _ = superseded.expand(fromDock: false)
        control.minimized = true
        _ = confirm(superseded)
        expect(superseded.expand(fromDock: true), "a newer explicit action may run after confirmation")
        clock.drain()
        expect(superseded.phase == .expanded && spaces.preparations == 1,
               "revision ownership rejects the older deferred replay")

        let cancelled = pendingRecovery()
        _ = cancelled.expand(fromDock: true)
        cancelled.prepareForScreenSetChange()
        expect(cancelled.pendingPresentation == nil && !cancelled.busy
               && !cancelled.desiredPresentationIsExpanded && cancelled.unconfirmedOwnedMinimize,
               "environment cancellation clears pending input but retains unconfirmed visibility debt")

        let deferred = pendingRecovery()
        _ = deferred.expand(fromDock: true)
        control.minimized = true
        _ = confirm(deferred)
        deferred.prepareForScreenSetChange()
        clock.drain()
        expect(deferred.phase == .collapsed && spaces.preparations == 0,
               "environment cancellation also rejects an already deferred replay")

        // MARK: presentation_ownership live handoff rejects lost toggles and explicit no-ops.
        let gap = pendingRecovery()
        gap.toggleFromShortcut()
        control.minimized = true
        _ = confirm(gap)
        expect(gap.desiredPresentationIsExpanded, "deferred recovery target remains visible to the second toggle")
        gap.toggleFromShortcut()
        clock.drain()
        expect(gap.phase == .collapsed && !gap.desiredPresentationIsExpanded && control.writes == [true],
               "two toggles across the actual recovery/main-queue boundary end collapsed without another write")
        let explicit = pendingRecovery()
        _ = explicit.expand(fromDock: true)
        control.minimized = true
        _ = confirm(explicit)
        expect(explicit.collapse(), "new explicit close is accepted even when the committed phase is already collapsed")
        clock.drain()
        expect(explicit.phase == .collapsed && !explicit.presentationRequests.hasOutstandingRequest,
               "newer no-op close invalidates the older deferred reveal")

        // Outer slides present unminimized windows. Retire the previous seam fixture's true read.
        control.minimized = false
        for followUp in [nil, PresentationSource.shortcut, .hover] {
            let session = outer()
            session.animator.delays = true
            let engine = StashEngine(services: world.services, environmentGate: world.gate)
            engine.inventory.sessions = [session]
            engine.wireServices()
            engine.inventory.attach(session)
            EngineCommand.pin(id: session.mergeID, source: .explicit).execute(in: engine)
            if let followUp { EngineCommand.peek(id: session.mergeID, source: followUp).execute(in: engine) }
            let complete = session.animator.pending
            session.animator.pending = nil
            complete?()
            expect(session.isExpanded && session.isPinned == (followUp != .shortcut),
                   followUp == .shortcut ? "a newer named peek supersedes a pending pin" :
                       "a pin survives its asynchronous reveal, including after a rejected passive peek")
        }
        // MARK: command_scope live engine and entire merge projection preserve named targets.
        for reversed in [false, true] {
            let first = outer(), second = outer()
            first.animator.delays = true; second.animator.delays = true
            let engine = MergeReplay([first, second])
            engine.shortcut("test.app")
            expect(first.desiredPresentationIsExpanded && second.desiredPresentationIsExpanded,
                   "one application command names both merged members before completion")
            for session in reversed ? [second, first] : [first, second] {
                let completion = session.animator.pending
                session.animator.pending = nil
                completion?()
                engine.host.handle(.sessionChanged(session.mergeID))
            }
            expect(first.isExpanded && second.isExpanded && !first.busy && !second.busy,
                   "both merged members stay expanded under either completion order")
            first.animator.delays = false; second.animator.delays = false
            engine.shortcut("test.app")
            expect(first.isCollapsed && second.isCollapsed, "the next application command collapses both members")
            engine.host.shutdown()
        }
        do {
            let first = outer("test.merge.one"), second = outer("test.merge.two")
            let mergeClock = FakeClock()
            let replay = MergeReplay([first, second], clock: mergeClock)
            let firstID = ObjectIdentifier(first)
            let baseline = first.presentationRequests.revision
            guard let oldClick = replay.strip.onClickSegment, let oldHover = replay.strip.onHoverSegment else {
                expect(false, "a merged strip installs its two input handlers"); report(); exit(1)
            }
            func replayRetired(_ click: (ObjectIdentifier) -> Void, _ hover: (ObjectIdentifier?) -> Void) -> Bool {
                hover(firstID)
                mergeClock.advance(by: 10)
                click(firstID)
                return first.isCollapsed && first.presentationRequests.revision == baseline
                    && replay.strip.model?.hoveredID == nil
            }
            let suppressed: Set<String> = [first.mergeID, second.mergeID]
            expect(replay.host.suppressedMarkerSessionIDs() == suppressed && first.markerSuppressed && second.markerSuppressed,
                   "the hosted merge feature suppresses both individual markers")
            replay.host.handle(.spaceWillChange)
            expect(replayRetired(oldClick, oldHover), "retired rail callbacks cannot mutate a window during a Space reset")
            replay.host.handle(.sessionChanged(first.mergeID))
            expect(replay.host.suppressedMarkerSessionIDs().isEmpty && !first.markerSuppressed && !second.markerSuppressed,
                   "a Space reset releases both markers until settling, even after a stale change")
            replay.host.handle(.spaceDidSettle)
            expect(replay.host.suppressedMarkerSessionIDs() == suppressed, "settling rebuilds the hosted merge strip")
            expect(replayRetired(oldClick, oldHover),
                   "stale callbacks cannot act on the same group key and strip instance after a Space rebuild")
            guard let beforeDisableClick = replay.strip.onClickSegment, let beforeDisableHover = replay.strip.onHoverSegment else {
                expect(false, "the rebuilt strip publishes fresh input callbacks"); report(); exit(1)
            }
            Preferences.shared.mergesStrips = false
            replay.host.handle(.preferencesChanged([.general]))
            expect(replay.host.suppressedMarkerSessionIDs().isEmpty && !first.markerSuppressed && !second.markerSuppressed,
                   "disabling merged strips immediately restores individual markers")
            expect(replayRetired(beforeDisableClick, beforeDisableHover),
                   "a disabled merge setting rejects previously retained click and hover callbacks")
            Preferences.shared.mergesStrips = true
            replay.host.handle(.preferencesChanged([.general]))
            expect(replayRetired(beforeDisableClick, beforeDisableHover),
                   "re-enabling merge does not revive callbacks captured before it was disabled")
            replay.strip.onClickSegment?(firstID)
            expect(first.desiredPresentationIsExpanded, "the recreated group still accepts its current click")
            replay.host.shutdown()
            expect(!first.markerSuppressed && !second.markerSuppressed, "deactivating merge releases both individual markers")
        }
        let crossA = outer("app.A"), crossB = outer("app.B")
        let cross = MergeReplay([crossA, crossB])
        cross.shortcut("app.A")
        cross.shortcut("app.B")
        expect(crossA.isExpanded && crossB.isExpanded, "an app B command cannot collapse unnamed app A through merge reconciliation")
        cross.shortcut("app.A")
        cross.shortcut("app.B")
        cross.engine.applyShowAll(to: cross.sessions)
        expect(crossA.isExpanded && crossB.isExpanded, "global show-all preserves every application's merged member")
        crossA.togglePin()
        cross.host.handle(.sessionChanged(crossA.mergeID))
        expect(crossA.isPinned && crossB.isExpanded && cross.highlightedID == ObjectIdentifier(crossA), "a pinned highlight does not turn projection into a sibling close command")
        cross.host.shutdown()

        let unavailable = makeSession("test.app", edge: .right, expanded: true), healthy = outer()
        unavailable.markWindowControlUnavailable()
        let beforeSkips = ReplayWorld.shared.events.filter { $0 == "session.command-skipped" }.count
        let partial = MergeReplay([unavailable, healthy])
        for expectedExpanded in [true, false, true] {
            partial.shortcut("test.app")
            expect(healthy.isExpanded == expectedExpanded && unavailable.isExpanded,
                   "each app shortcut advances the healthy sibling while the unavailable member remains untouched")
        }
        expect(ReplayWorld.shared.events.filter { $0 == "session.command-skipped" }.count == beforeSkips + 3,
               "partial batch refusal is diagnosed instead of silently blocking the group")
        Preferences.shared.applyAppStash(bundleID: "test.app", stashOn: true, tint: "adaptive")
        Preferences.shared.setShortcutWindowScope(.recentWindow, bundleID: "test.app")
        expect(Preferences.shared.chordScope(for: "test.app") == .recentWindow, "recent scope selected in isolated preferences")
        partial.shortcut("test.app")
        expect(healthy.isCollapsed, "recent-window scope also chooses a controllable managed member")
        Preferences.shared.setShortcutWindowScope(.allManagedWindows, bundleID: "test.app")
        partial.engine.applyShowAll(to: partial.sessions)
        expect(healthy.isExpanded && unavailable.isExpanded
               && world.events.filter { $0 == "session.command-skipped" }.count == beforeSkips + 4,
               "show-all expands healthy members and skips unavailable siblings")
        partial.host.shutdown()

        // MARK: merged_hover live timers cannot replace newer explicit intent.
        ReplayWorld.shared.control.minimized = true
        ReplayWorld.shared.spaces.delayPreparation = true
        let hovered = makeSession(), sibling = makeSession()
        ReplayWorld.shared.pressedMouseButtons = 1
        let hoverEngine = MergeReplay([hovered, sibling])
        expect(hoverEngine.host.seamApproachSegments().count == 2
               && hoverEngine.hover(hovered) == nil,
               "button-down reconciliation keeps approach geometry but cannot arm hover")
        ReplayWorld.shared.pressedMouseButtons = 0
        hovered.clickCollapseLockActive = true
        guard let oldDwell = hoverEngine.hover(hovered) else {
            expect(false, "settled merged window must arm a dwell"); report(); exit(1)
        }
        expect(!hovered.canBeginHoverReveal() && hovered.canBeginHoverReveal(merged: true),
               "merged visits use their own click lock after an individual marker becomes suppressed")
        _ = hovered.expand(fromDock: true)
        expect(hovered.busy && hoverEngine.hover(hovered) == nil,
               "merged hover cannot rearm during an owned Space reveal")
        hovered.toggleFromShortcut()
        ReplayWorld.shared.clock.time += 1
        oldDwell()
        expect(!hovered.desiredPresentationIsExpanded && hovered.busy,
               "old merged dwell cannot overwrite the newer shortcut collapse")
        ReplayWorld.shared.spaces.delayPreparation = false
        let preparations = ReplayWorld.shared.spaces.delayedPreparations
        ReplayWorld.shared.spaces.delayedPreparations = []
        preparations.forEach { $0(.success(1)) }
        ReplayWorld.shared.control.minimized = true
        _ = hovered.reconcilePendingWindowWrites()
        expect(hovered.isCollapsed && !hovered.busy, "the preserved close actually completes after Space preparation")
        hoverEngine.leave()
        expect(hoverEngine.hover(hovered) != nil, "a fresh settled pointer visit can reveal again")
        hoverEngine.host.shutdown()

        control.minimized = false
        let hoverA = outer("app.A"), explicitB = outer("app.B")
        let competing = MergeReplay([hoverA, explicitB])
        let otherDwell = competing.hover(hoverA)!
        competing.shortcut("app.B")
        ReplayWorld.shared.clock.time += 1
        otherDwell()
        expect(hoverA.isCollapsed && explicitB.isExpanded,
               "explicit input for another merged member cancels the group's earlier pending dwell")
        competing.host.shutdown()

        // MARK: presentation_ownership callbacks, failures and pins share operation identity.
        let reentrant = outer()
        let beforeReentrantWrites = control.frameWrites
        reentrant.onPresentationRequested = { session, request in
            if request.expanded { _ = session.collapse() }
        }
        _ = reentrant.expand(fromDock: true)
        expect(reentrant.isCollapsed && !reentrant.busy && !reentrant.presentationRequests.hasOutstandingRequest
               && control.frameWrites == beforeReentrantWrites,
               "a request callback superseding admission cannot execute the old reveal afterward")

        let refused = outer()
        refused.phase = .expanded
        world.journal.saveHook = {
            world.journal.saveHook = nil
            _ = refused.expand(fromDock: true)
            return false
        }
        expect(!refused.collapse() && refused.isExpanded && !refused.busy
               && !refused.presentationRequests.hasOutstandingRequest,
               "native refusal clears its operation and queued input even when input revision advanced")

        let pinnedDeferred = pendingRecovery(expanded: true)
        _ = pinnedDeferred.collapse(merged: true, source: .mergeClick)
        surface.observedAlpha = 1
        _ = confirm(pinnedDeferred)
        pinnedDeferred.isPinned = true
        clock.drain()
        expect(pinnedDeferred.isExpanded && pinnedDeferred.isPinned && !pinnedDeferred.busy
               && !pinnedDeferred.presentationRequests.hasOutstandingRequest,
               "execution rechecks pin protection before a deferred close can write")

        let replaced = outer()
        replaced.animator.delays = true
        _ = replaced.expand(fromDock: true)
        let oldCompletion = replaced.animator.pending!
        replaced.prepareForScreenSetChange()
        _ = replaced.expand(fromDock: true)
        let newCompletion = replaced.animator.pending!
        let newOperation = replaced.presentationRequests.operation
        oldCompletion()
        expect(replaced.busy && replaced.isCollapsed && replaced.presentationRequests.owns(operation: newOperation),
               "cancelled animation completion cannot consume a replacement operation")
        newCompletion()
        expect(replaced.isExpanded && !replaced.busy && !replaced.presentationRequests.hasOutstandingRequest,
               "the replacement operation alone may commit its final phase")

        do {
            let session = makeSession()
            session.usingSharedMinimize = false
            session.edge = .right
            let full = ReplayDisplays.external.frame
            let behindDock = CGRect(x: full.maxX - 500, y: 100, width: 500, height: 400)
            let usable = CGRect(x: full.minX, y: 24, width: full.width - 80, height: full.height - 24)
            let desktop = RescueDesktop([DisplayGeometry(id: "external", frame: full, visibleFrame: usable)])
            session.restoreFrame = behindDock
            control.frameWrites = 0
            control.blockFrameWrites = false
            expect(!session.undoVisibleFallback(on: RescueDesktop([])) && control.frameWrites == 0
                   && session.pendingVisibleFallbackOrigin == behindDock.origin,
                   "a failed slide keeps its landing pending while display geometry is unavailable")
            expect(!desktop.contains(behindDock) && session.undoVisibleFallback(on: desktop)
                   && control.frameWrites == 1 && desktop.contains(control.currentFrame)
                   && session.pendingVisibleFallbackOrigin == nil,
                   "fallback places a window inside the usable desktop when its edge placement overlaps the Dock")
            control.rejectFrameWrites = true
            expect(!session.undoVisibleFallback(on: desktop) && control.frameWrites == 2
                   && session.pendingVisibleFallbackOrigin == nil,
                   "a rejected fallback write to a usable landing consumes the attempt")
            control.rejectFrameWrites = false
        }

        do {
            let session = makeSession()
            session.phase = .expanded
            session.hideMarkerForSpaceChange()
            expect(session.markerHiddenForSpace && session.mergeMember == nil,
                   "an expanded seam waits for the settled Space snapshot")
            session.adoptSeamRecollapse()
            expect(session.isCollapsed && !session.markerHiddenForSpace && session.mergeMember != nil,
                   "a seam that recollapses during a Space switch can show its beacon before the rebuild")
        }

        replayRescueLifecycle(expect)
        replayDeferredRescue(world, expect)
        // A timeout can report failure after the target has committed the write.
        do {
            surface.pid = 2_000_000
            control.currentFrame = ReplayDisplays.initialFrame
            control.minimized = false
            control.writes = []
            control.minimizeWriteStatus = .cannotComplete
            let session = makeSession(expanded: true)
            let reads = control.observations
            expect(session.collapse() && session.isCollapsed && !session.awaitingWindowControl
                   && control.observations > reads && control.writes == [true],
                   "timeout after commit is resolved by observed minimize, never an inverse write")
            let revealed = makeSession()
            control.minimized = true
            control.writes = []
            expect(revealed.expand(fromDock: false) && revealed.isExpanded && control.writes == [false],
                   "committed deminimize with a lost acknowledgement must not be reversed")
            control.minimized = false
            control.writes = []
            let recovering = makeSession()
            expect(recovering.reconcileScreenSetPresentation() == .succeeded && recovering.isCollapsed
                   && control.writes == [true], "recovery observes a committed minimize instead of abandoning its stash")
            control.minimizeWriteStatus = .success
            control.minimized = false
            control.currentFrame = ReplayDisplays.initialFrame.offsetBy(dx: 64, dy: 0)
            control.frameWrites = 0
            control.frameTimeoutAfterCommit = true
            let frameCommit = makeSession(expanded: true)
            expect(frameCommit.collapse() && control.frameWrites == 1 && frameCommit.busy
                   && control.currentFrame.minX == ReplayDisplays.external.frame.minX,
                   "a committed frame with a lost acknowledgement is not rolled back before minimizing")
            control.frameTimeoutAfterCommit = false
        }
        do {
            control.minimized = true
            control.writes = []
            spaces.delayPreparation = true
            let session = makeSession()
            _ = session.expand(fromDock: true)
            let late = spaces.delayedPreparations.removeFirst()
            session.shutdown(event: .windowDestroyed, desktop: { RescueDesktop([ReplayDisplays.external]) })
            let generation = session.lifecycleGeneration, phase = session.phase
            let dossiers = world.journal.dossiers, saves = world.journal.saves
            let writes = control.writes, frames = control.frameWrites, events = world.events.count
            late(.success(1))
            expect(session.phase == phase && session.lifecycleGeneration == generation && !session.busy
                   && world.journal.dossiers == dossiers && world.journal.saves == saves
                   && control.writes == writes && control.frameWrites == frames && world.events.count == events,
                   "Space completion delivered after teardown cannot mutate the session, window or rescue record")
            spaces.delayPreparation = false
        }
        do {
            for (destination, expectedWrites) in [([false], [Bool]()), ([true, true, false], [false, true])] {
                control.minimized = true
                control.writes = []
                spaces.destinationDecisions = destination
                let session = makeSession()
                _ = session.expand(fromDock: false)
                expect(session.isCollapsed && !session.busy && control.writes == expectedWrites,
                       "destination is verified before deminimize and after placement, with compensation after a Space change")
            }
        }
        do {
            let session = pendingRecovery()
            let saved = world.journal.dossiers
            let ownRecord = session.savedRescue
            session.shutdown(event: .appDisabled, desktop: { RescueDesktop([ReplayDisplays.external]) })
            expect(control.writes == [true, false] && !saved.isEmpty && world.journal.dossiers == saved,
                   "cancelling an unconfirmed minimize reverses it once and retains the rescue dossier")
            clock.time += 1.499
            _ = session.reconcilePendingWindowWrites()
            expect(world.journal.dossiers == saved, "an immediate inverse acknowledgement cannot clear recovery debt")
            clock.time += 0.002
            _ = session.reconcilePendingWindowWrites()
            expect(!session.hasPendingWriteConfirmation && ownRecord != nil
                   && world.journal.dossiers == saved.filter { $0 != ownRecord },
                   "settled minimize release clears the verified visible rescue and no other lifetime")
        }
        do {
            control.minimized = false
            control.currentFrame = ReplayDisplays.initialFrame
            control.blockFrameWrites = true
            surface.observedAlpha = 1
            let session = makeSession(edge: .right)
            // A clamped lip with visible overlap cannot confirm hidden unless
            // setAlpha(0) both succeeds and actually drops observed alpha to 0.
            control.currentFrame.origin.x = ReplayDisplays.external.frame.maxX - 3
            surface.rejectAlphaWrites = true
            expect(session.reconcileScreenSetPresentation() == .failed && !session.busy,
                   "a parked window with visible overlap fails recovery if setAlpha(0) is rejected")
            surface.rejectAlphaWrites = false
            expect(session.reconcileScreenSetPresentation() == .waitingForControl && session.busy,
                   "an acknowledged setAlpha(0) cannot confirm a clamped lip while CGWindowList still reports alpha 1")
            surface.observedAlpha = 0
            expect(session.reconcileScreenSetPresentation() == .succeeded && !session.busy,
                   "confirmed zero alpha readback confirms a clamped parked lip")
            control.blockFrameWrites = false
            surface.observedAlpha = 1
        }
        do {
            control.currentFrame = ReplayDisplays.initialFrame
            control.minimized = false
            let session = makeSession(expanded: true)
            _ = world.rescue.persist(session: session)
            let dossiers = world.journal.dossiers
            control.writes = []
            world.journal.saveHook = { false }
            expect(!session.collapse() && control.writes.isEmpty && !dossiers.isEmpty && world.journal.dossiers == dossiers,
                   "refused persistence blocks a new hide without overwriting an unresolved rescue")
            world.journal.saveHook = nil
        }
        // A 150 ms dwell must not depend on how far the synthetic epoch is
        // from the host's current date.
        do {
            let previousDelay = Preferences.shared.revealDelayMS
            Preferences.shared.revealDelayMS = 150
            defer { Preferences.shared.revealDelayMS = previousDelay }
            for epoch: TimeInterval in [100, 14_400.25] {
                let clock = FakeClock()
                clock.time = epoch
                let first = outer(), second = outer()
                let replay = MergeReplay([first, second], clock: clock)
                defer { replay.host.shutdown() }
                _ = replay.hover(first)
                guard let due = clock.deadlines.last else {
                    expect(false, "a settled visit schedules its virtual dwell")
                    continue
                }
                expect(abs(due - epoch - 0.150) < 0.000001,
                       "dwell delay is measured against the injected clock")
                clock.advance(by: 0.149)
                expect(first.isCollapsed && second.isCollapsed, "hover cannot reveal before its virtual deadline")
                clock.advance(by: 0.002)
                expect(first.isExpanded && second.isCollapsed, "only the hovered member opens when the virtual deadline passes")
            }
        }


        do {
            let saved = control.currentFrame
            let savedFallback = Preferences.shared.fallbackToMinimizeWhenClamped
            Preferences.shared.fallbackToMinimizeWhenClamped = false
            defer { Preferences.shared.fallbackToMinimizeWhenClamped = savedFallback }
            control.currentFrame.origin.x = ReplayDisplays.external.frame.maxX - 3
            control.minimized = false
            control.blockFrameWrites = true
            for (alphaWriteOK, readbackAlpha, expectedCollapsed) in [
                (false, Float(1), false),
                (true, Float(1), false),
                (true, Float(0), true)
            ] {
                surface.rejectAlphaWrites = !alphaWriteOK
                surface.observedAlpha = readbackAlpha
                let parked = makeSession("fixture.park", edge: .right, expanded: true)
                parked.animator.delays = true
                _ = parked.collapse()
                // The isolated fallback must not enumerate physical displays.
                world.gate.state.isReconfiguringDisplays = true
                parked.animator.pending?()
                parked.animator.pending = nil
                world.gate.state.isReconfiguringDisplays = false
                expect(parked.isCollapsed == expectedCollapsed,
                       "normal outer parking commits a clamped lip only after confirmed zero-alpha readback")
            }
            surface.rejectAlphaWrites = false
            control.blockFrameWrites = false
            control.currentFrame = saved
            surface.observedAlpha = 1
        }
        do {
            let recorder = PerformanceRecordingController.shared
            let settings = SettingsRepository.shared
            let engine = StashEngine(services: world.services, environmentGate: world.gate, settings: settings)
            let host = engine.featureHost, child = FeatureCatalog.perfRecorder.id
            let parent = "labs.diagnostics"
            let original = settings.document.enabledLabs
            defer {
                host.shutdown()
                settings.update { $0.enabledLabs = original }
            }
            func set(_ changes: [String: Bool]) {
                settings.update { $0.enabledLabs.merge(changes, uniquingKeysWith: { _, new in new }) }
                host.reconcile(desired: settings.document.enabledLabs)
            }
            set([parent: false, child: true, FeatureCatalog.menuBarCenter.id: false])
            expect(host.menuBarItems().isEmpty && !recorder.inspecting
                   && host.settingsView(for: child, context: .init(settings: settings)) == nil,
                   "an off parent contributes no recorder menu, refresh or settings view")
            set([parent: true])
            let startTitle = L10n.text("performance.start")
            expect(host.menuBarItems().contains { $0.title == startTitle }
                   && host.settingsView(for: child, context: .init(settings: settings)) != nil,
                   "an enabled recorder contributes its own Start and Labs settings")
            set([parent: false])
            expect(settings.document.enabledLabs[child] == true && host.menuBarItems().isEmpty
                   && host.settingsView(for: child, context: .init(settings: settings)) == nil,
                   "turning diagnostics off synchronously removes idle recorder controls without erasing child intent")
            set([parent: true])
            expect(host.menuBarItems().contains { $0.title == startTitle },
                   "restoring the diagnostics parent restores the retained child's menu immediately")
            // A topology pause may defer activation but may never keep an opted-out action live.
            engine.isRunning = true
            world.gate.state.isQuiet = true
            let labsChange = Notification(name: PreferenceSignal.didChange, object: settings,
                userInfo: ["domains": Set([PreferenceChangeDomain.labs(parent)])])
            settings.update { $0.enabledLabs[parent] = false }
            engine.preferencesChanged(labsChange)
            expect(host.menuBarItems().isEmpty && settings.document.enabledLabs[child] == true,
                   "a parent opt-out takes effect before the current topology change settles")
            settings.update { $0.enabledLabs[parent] = true }
            engine.preferencesChanged(labsChange)
            expect(host.menuBarItems().isEmpty, "new activations wait while geometry is unavailable")
            world.gate.state.isQuiet = false
            engine.preferencesChanged(labsChange)
            engine.isRunning = false
            // Only change the controller state; never start a helper or present the Save panel.
            recorder.phase = .recording
            set([parent: false])
            let stopTitle = L10n.text("performance.stop")
            let finishing = host.menuBarItems()
            expect(host.settingsView(for: child, context: .init(settings: settings)) != nil
                   && host.settingsView(for: parent, context: .init(settings: settings)) == nil,
                   "only the recorder child keeps its finishing settings slot when diagnostics is disabled")
            expect(finishing.contains { $0.title == stopTitle } && !finishing.contains { $0.title == startTitle },
                   "disabling diagnostics retains the in-flight Stop action without offering Start")
            set([parent: true])
            expect(host.menuBarItems().filter { $0.title == stopTitle }.count == 1,
                   "reactivating diagnostics does not duplicate the finishing recorder's menu item")
            set([parent: false])
            recorder.phase = .idle
            expect(host.menuBarItems().isEmpty,
                   "after the recording finishes, the disabled diagnostics branch contributes nothing")
            expect(host.settingsView(for: child, context: .init(settings: settings)) == nil,
                   "the finishing settings slot disappears as soon as the disabled recorder returns to idle")
        }
        runFourStateReplay(expect)
        runInventoryReplay(expect)
        runObserverReplay(expect)
        runPocketArbitrationReplay(expect)
        runEngineServiceReplay(expect)
        runOuterParkAndShortcutReplay(expect)
        report()
        if !failures.isEmpty { exit(1) }
    }
}

@MainActor
private func runAnchoredSeamRecoveryReplay(reset: () -> Void, expect: (Bool, String) -> Void) {
    let world = ReplayWorld.shared
    let control = world.control, spaces = world.spaces, clock = world.clock
    let visible = ReplayDisplays.initialFrame
    func fixture(delayed: Bool = true, pinned: Bool = false) -> (StashSession, ScreenSetRecoveryIntent) {
        reset()
        clock.time = 100
        control.currentFrame = visible.offsetBy(dx: 150, dy: 0)
        control.minimized = true
        control.syncDeminimize = !delayed
        let session = makeSession(expanded: true)
        session.isPinned = pinned
        let intent = session.recoveryIntent!
        session.retainRecoveryIntent(intent)
        return (session, intent)
    }
    func resume(_ session: StashSession, _ intent: ScreenSetRecoveryIntent) -> ScreenSetApplicationResult {
        world.gate.state.isApplying = true
        defer { world.gate.state.isApplying = false }
        return session.applyScreenSetSlot(displayID: "external", edge: .left, intent: intent)
    }
    func finishMove(_ result: Result<UInt64, DisplaySpacePreparationError>) {
        let finish = spaces.delayedPreparations.last
        expect(spaces.delayedPreparations.count == 1, "one Space move owns one pending callback")
        spaces.delayedPreparations.removeAll()
        spaces.delayPreparation = false
        finish?(result)
        clock.drain()
    }
    for delayed in [true, false] {
        let (session, intent) = fixture(delayed: delayed)
        control.blockFrameWrites = true
        expect(resume(session, intent) == .waitingForControl && session.busy && control.writes == [false],
               "anchored recovery waits for the physical destination, including after synchronous restore")
        expect(session.collapse(source: .shortcut) && !session.desiredPresentationIsExpanded,
               "a named target queues throughout the anchored recovery")
        control.minimized = false
        clock.time += 0.62
        expect(resume(session, intent) == .waitingForControl && control.frameWrites == 1
               && control.writes == [false] && !session.desiredPresentationIsExpanded,
               "an acknowledged but delayed frame is not rewritten or immediately compensated")
        control.currentFrame = visible.offsetBy(dx: 0, dy: 24)
        control.blockFrameWrites = false
        clock.time += 0.35
        expect(resume(session, intent) == .succeeded && session.isExpanded && !session.busy
               && session.restoreFrame == control.currentFrame && control.frameWrites == 1 && control.writes == [false]
               && !session.desiredPresentationIsExpanded && world.focusRequests.isEmpty,
               "the observed menu-bar clamp commits before the newest target replays")
        clock.drain()
        expect(control.writes == [false, true] && session.pendingMinimize != nil,
               "the queued collapse runs once after leaving the coordinator guard")
    }
    for changeSpace in [true, false] {
        let (session, intent) = fixture(delayed: false, pinned: true)
        world.surface.observedAlpha = 0
        expect(resume(session, intent) == .waitingForControl && control.writes == [false],
               "missing opacity confirmation is not immediate failure in seam recovery")
        if changeSpace { spaces.destinationDecisions = [false] }
        clock.time += changeSpace ? 0.25 : 1.51
        expect(resume(session, intent) == .blockedSpace && session.isCollapsed && !session.busy
               && session.pendingScreenSetRecovery?.pinned == true && session.confirmations.compensation != nil
               && control.writes == [false, true] && control.frameWrites == 1 && world.focusRequests.isEmpty,
               "a changed Space or expired readback compensates once, keeping pin and original intent")
    }
    do {
        let (session, intent) = fixture(pinned: true)
        var resumes = 0
        session.onControlReady = { _ in resumes += 1 }
        expect(resume(session, intent) == .waitingForControl && control.writes == [false],
               "a minimized expanded target enters asynchronous anchored recovery")
        session.cancelPendingSpaceReveal()
        session.reconcileMinimized()
        expect(session.isCollapsed && !session.busy && !session.restoringShared && control.writes == [false, true]
               && session.confirmations.compensation != nil && resumes == 0,
               "Space cancellation reverses a pending recovery restore despite a stale minimized read")
        control.minimized = false
        clock.time += 0.6
        session.reconcileMinimized()
        control.minimized = true
        clock.time += 0.3
        session.reconcileMinimized()
        expect(resumes == 1 && !session.hasPendingWriteConfirmation && control.frameWrites == 0
               && session.pendingScreenSetRecovery?.pinned == true,
               "late deminimize cannot place or activate, and the inverse wakes the recovery owner once")
        control.syncDeminimize = true
        expect(resume(session, intent) == .succeeded && session.isExpanded && session.isPinned
               && !session.recoveryEpochActive && control.writes == [false, true, false] && world.focusRequests.isEmpty,
               "recovery may start over on the current destination without claiming focus")
    }
    do {
        let (session, intent) = fixture(delayed: false)
        spaces.delayPreparation = true
        spaces.destinationDecisions = [false]
        expect(resume(session, intent) == .waitingForControl && session.desiredPresentationIsExpanded,
               "an asynchronous migration owns its real recovery target, not the disabled beacon state")
        session.toggleFromShortcut()
        finishMove(.success(1))
        expect(resume(session, intent) == .succeeded && session.isExpanded && !session.desiredPresentationIsExpanded,
               "a same-target preparation completion does not erase a queued toggle")
        clock.drain()
        expect(control.writes == [false, true] && world.focusRequests.isEmpty,
               "no second migration or activation is needed for the queued collapse")
    }
    for moveSucceeded in [true, false] {
        reset()
        let session = makeSession()
        control.minimized = true
        spaces.delayPreparation = true
        session.expandFromDock()
        control.minimized = false
        control.rejectFrameWrites = !moveSucceeded
        finishMove(moveSucceeded ? .success(1) : .failure(.destinationChanged))
        expect(session.isExpanded && !session.busy && !session.presentationRequests.hasOutstandingRequest
               && control.writes.isEmpty && world.focusRequests.isEmpty,
               "a system restore during migration cannot become a named deminimize or activation")
    }
    for delayed in [true, false] {
        let (session, intent) = fixture(delayed: delayed)
        control.frameTimeoutAfterCommit = true
        var outcome = resume(session, intent)
        if delayed {
            control.minimized = false
            clock.time += 0.6
            outcome = resume(session, intent)
        }
        expect(outcome == .succeeded && session.isExpanded && control.writes == [false]
               && control.frameWrites == 1 && world.focusRequests.isEmpty,
               "a lost frame acknowledgement cannot reverse a physically verified anchored restore")
    }
    for placed in [true, false] {
        let (session, intent) = fixture()
        spaces.delayPreparation = true
        spaces.destinationDecisions = [false]
        _ = resume(session, intent)
        session.toggleFromShortcut()
        control.minimized = false
        if placed { control.currentFrame = visible }
        finishMove(.success(1))
        expect(resume(session, intent) == .succeeded && session.isExpanded && !session.busy
               && !session.desiredPresentationIsExpanded && control.writes.isEmpty
               && control.frameWrites == (placed ? 0 : 1) && world.focusRequests.isEmpty,
               "a Dock restore during recovery completes or places once without losing the newest target")
        clock.drain()
        expect(control.writes == [true], "an externally completed recovery still drains the queued collapse once")
    }
    do {
        let (session, intent) = fixture()
        var resumed = false
        session.onControlReady = { _ in resumed = true }
        spaces.delayPreparation = true
        spaces.destinationDecisions = [false]
        _ = resume(session, intent)
        session.cancelPendingRecovery()
        finishMove(.success(1))
        expect(!resumed && !session.busy && !session.presentationRequests.hasOutstandingRequest
               && control.writes.isEmpty && session.pendingScreenSetRecovery == nil,
               "canceling a pending Space move retires its owner and callback before any write")
    }
    do {
        let (session, intent) = fixture(delayed: false, pinned: true)
        spaces.destinationDecisions = [true, false]
        expect(resume(session, intent) == .blockedSpace && session.isCollapsed && control.writes.isEmpty,
               "destination changes before deminimize leave the original pinned target pending")
        session.prepareForScreenSetChange()
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
               && session.isExpanded && session.isPinned && control.writes == [false] && world.focusRequests.isEmpty,
               "a healthy disabled beacon on a second wake is not the requested expanded presentation")
    }
    for stayHidden in [true, false] {
        let (session, intent) = fixture(pinned: true)
        _ = resume(session, intent)
        world.gate.state.isQuiet = true
        session.prepareForScreenSetChange()
        world.gate.state.isQuiet = false
        session.reconcileMinimized()
        if stayHidden { session.setPresentation(expanded: false, source: .shortcut) }
        clock.time += 1.51
        session.reconcileMinimized()
        control.syncDeminimize = true
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
               && session.isCollapsed == stayHidden && session.isPinned != stayHidden
               && control.writes == (stayHidden ? [false, true] : [false, true, false]),
               "a display pause preserves the original target only until a newer explicit request")
    }
    for cancel in [true, false] {
        reset()
        let session = makeSession()
        control.minimized = true
        control.syncDeminimize = false
        _ = session.expand(fromDock: false)
        world.surface.pid += 1
        clock.time += 1.51
        if cancel { session.cancelPendingSpaceReveal() } else { session.reconcileMinimized() }
        expect(session.awaitingWindowControl && control.writes == [false] && control.frameWrites == 0,
               "cancellation or expiry cannot issue an inverse to a changed WindowServer owner")
    }
    do {
        reset()
        let session = makeSession()
        control.minimized = true
        control.syncDeminimize = false
        _ = session.expand(fromDock: false)
        world.gate.state.isQuiet = true
        session.prepareForScreenSetChange()
        session.reconcileMinimized()
        expect(control.writes == [false], "no inverse writes run while the display set is frozen")
        world.gate.state.isQuiet = false
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .waitingForControl,
               "a stale true cannot finish a wake that interrupted an acknowledged restore")
        session.reconcileMinimized()
        session.prepareForScreenSetChange()
        session.reconcileMinimized()
        expect(control.writes == [false, true] && session.confirmations.compensation != nil,
               "a second display pause preserves one compensating write and its original deadline")
        clock.time += 1.51
        session.reconcileMinimized()
        expect(!session.hasPendingWriteConfirmation && !session.busy && !session.presentationRequests.hasOutstandingRequest,
               "the deferred inverse settles without another owner or an endless wait")
    }
    for beforePreparation in [true, false] {
        reset()
        let session = makeSession()
        control.minimized = true
        spaces.delayPreparation = true
        let preparations = spaces.preparations
        if beforePreparation { world.surface.pid += 1 }
        _ = session.expand(fromDock: false)
        world.surface.pid += 1
        spaces.delayedPreparations.forEach { $0(.success(1)) }
        spaces.delayedPreparations = []
        expect(session.awaitingWindowControl && !session.busy && control.writes.isEmpty && control.frameWrites == 0
               && world.surface.alphaWrites.isEmpty && spaces.preparations == preparations + (beforePreparation ? 0 : 1),
               "a changed WindowServer owner cannot inherit migration or deminimize rights")
    }
    do {
        reset()
        let session = makeSession(expanded: true)
        session.isPinned = true
        control.minimized = true
        session.adoptSeamRecollapse()
        session.mergeReveal()
        expect(session.isExpanded && !session.isPinned && control.writes == [false],
               "an external minimize of a pinned seam returns to a reachable unpinned stash")
    }
    reset()
}

@MainActor
private func runOuterTransportReplay(reset: () -> Void, expect: (Bool, String) -> Void) {
    let w = ReplayWorld.shared, control = w.control, surface = w.surface
    let fallback = Preferences.shared.fallbackToMinimizeWhenClamped
    let previousMouse = ReplayInput.mouseLocation
    let pressed = w.pressedMouseButtons
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.pressedMouseButtons = 0
    defer {
        Preferences.shared.fallbackToMinimizeWhenClamped = fallback
        ReplayInput.mouseLocation = previousMouse
        w.pressedMouseButtons = pressed
        surface.reflectsOpacity = false
        reset()
    }
    let primary = ReplayDisplays.primary
    func fixture() -> StashSession {
        reset()
        w.clock.time = 70
        ReplayDisplays.displays = [primary]
        let session = makeSession("fixture.outer", edge: .right, expanded: true)
        let visible = CGRect(x: 940, y: 40, width: 500, height: 400)
        session.displayID = primary.id
        session.restoreFrame = visible
        session.rescueVisibleFrame = visible
        session.rescueDisplayFrame = primary.frame
        control.currentFrame = visible
        return session
    }

    // Exercise the real display-link writer, controlling its clock directly.
    // No fake animation can hide a near-edge jump before alpha takes effect.
    for motion in [StashWindowMotion.nudge, .fade] {
        for reflected in [false, true] {
            for collapsing in [false, true] {
                reset()
                let visible = CGPoint(x: 940, y: 80), parked = CGPoint(x: 1440, y: 80)
                let start = collapsing ? visible : parked, end = collapsing ? parked : visible
                control.currentFrame.origin = start
                surface.reflectsOpacity = reflected
                let plan = StashPresentationPlan(motion: motion, origin: start, destination: end,
                    size: control.currentFrame.size, collapsing: collapsing, edge: .right,
                    reduceMotion: false, canSetOpacity: true)
                let animator = StashAnimator()
                var settled: Bool?
                animator.begin(.init(target: w.element, span: 1, refundsClock: false, plan: plan,
                    windowID: 42, services: w.services, pid: surface.pid)) { settled = $0 }
                if !collapsing && !reflected {
                    expect(control.frameWrites == 0 && control.currentFrame.origin == parked,
                           "an ineffective zero-alpha write never teleports the opaque window to the reveal edge")
                }
                let began = animator.beganAt
                let finished = animator.advance(now: began + 0.5)
                let midpoint = reflected ? plan.sample(0.5).position : CGPoint(x: 1190, y: 80)
                expect(!finished && control.currentFrame.origin == midpoint
                       && animator.active?.plan.motion == (reflected ? motion : .slide),
                       "one real mid-animation read distinguishes a supported material motion from a no-op")
                _ = animator.advance(now: began + 0.75)
                if !reflected {
                    expect(surface.alphaWrites.count == 2 && surface.alphaWrites.last == 1,
                           "after the failed opacity probe the rest of the path has no fade RPCs")
                }
                if animator.advance(now: began + 1.1) { animator.finish() }
                expect(settled == true && control.currentFrame.origin == end,
                       "motion fallback keeps the original deadline and physical endpoint")
            }
        }
    }
    surface.reflectsOpacity = false

    do {
        reset()
        control.frameTimeoutAfterCommit = true
        let plan = StashPresentationPlan(motion: .slide, origin: control.currentFrame.origin,
            destination: CGPoint(x: 3360, y: 50), size: control.currentFrame.size, collapsing: true,
            edge: .right, reduceMotion: false, canSetOpacity: false)
        let animator = StashAnimator()
        var settled: Bool?
        animator.begin(.init(target: w.element, span: 1, refundsClock: true, plan: plan,
            windowID: 42, services: w.services, pid: surface.pid)) { settled = $0 }
        let start = animator.beganAt
        _ = animator.advance(now: start + 0.2)
        _ = animator.advance(now: start + 0.7)
        expect(control.frameWrites == 1 && settled == nil,
               "a timed-out animation sample cannot cascade into a size write or queued intermediate moves")
        control.frameTimeoutAfterCommit = false
        if animator.advance(now: start + 1.1) { animator.finish() }
        expect(control.frameWrites == 2 && control.currentFrame.origin == plan.destination && settled == true,
               "the original motion deadline retains just one checked final placement")
    }
    for anchored in [false, true] {
        reset()
        let session = makeSession("fixture.delayed-surface", edge: anchored ? .left : .right)
        control.minimized = anchored
        let parked = ReplayDisplays.initialFrame.offsetBy(dx: 1920, dy: 0)
        control.currentFrame = parked
        surface.reportedFrame = .zero
        let accepted = session.expand(fromDock: false, source: .shortcut)
        expect(accepted && session.busy && session.isCollapsed && control.frameWrites == 1 && w.focusRequests.isEmpty,
               "AX placement and a live PID are not sufficient before WindowServer publishes a visible frame")
        w.clock.time += 0.5
        surface.reportedFrame = parked
        _ = session.reconcilePendingWindowWrites()
        expect(session.busy && control.frameWrites == 1 && w.focusRequests.isEmpty,
               "a late parked surface must not receive a second position, compensation or premature activation")
        w.clock.time += 0.5
        surface.reportedFrame = nil
        _ = session.reconcilePendingWindowWrites()
        expect(session.isExpanded && !session.busy && control.frameWrites == 1 && control.writes == (anchored ? [false] : []),
               "a real visible observation completes a pending slide or an anchored reveal once")
    }
    for edge in [DisplayEdge.left, .right] {
        reset()
        w.clock.time = 80
        let left = edge == .left
        let display = DisplayGeometry(id: "outer", frame: left ?
            CGRect(x: -1080, y: -90, width: 1080, height: 1080) :
            CGRect(x: 1440, y: -960, width: 2000, height: 1200))
        let visible = left ? CGRect(x: -1080, y: -14, width: 570, height: 458)
                           : CGRect(x: 3087, y: -879, width: 353, height: 169)
        ReplayDisplays.displays = [primary, display]
        let session = makeSession("fixture.terminal", edge: edge, expanded: true)
        session.phase = .idle
        control.currentFrame = visible
        var submitted: [CGRect] = []
        control.clampFrame = { frame in
            submitted.append(frame)
            return frame.origin.x == (left ? -1650 : 3440) ? frame.offsetBy(dx: left ? 40 : -40, dy: 0) : frame
        }
        let accepted = session.capture(edge: edge, frame: visible, display: display,
            screen: ReplayScreen(geometry: display), primaryHeight: 1080)
        expect(accepted && submitted == [visible.offsetBy(dx: (left ? -1 : 1) * visible.width, dy: 0)]
               && control.writes == [true] && session.pendingMinimize != nil && session.busy,
               "both historical negative coordinates submit one hidden frame and one minimize, never a visible bounce")
        control.minimized = true
        _ = session.reconcilePendingWindowWrites()
        expect(session.isCollapsed && session.marker.kind == .outerStrip && session.marker.enabled
               && !session.needsSeamApproach && session.makeSnapshot().railKind == .outerStrip
               && session.mergeMember?.railKind == .outerStrip && session.presentation == .systemMinimize,
               "a forced outer hide changes transport, not the marker, Lab identity, merge or approach geometry")
        session.seamSpaceAvailability = .disabledFullScreen
        session.showMarker(windowQuartz: visible)
        expect(!session.marker.enabled && session.mergeMember == nil && !session.canBeginHoverReveal(),
               "a disabled outer minimize keeps its own visible rail without admitting a hover")
        session.seamSpaceAvailability = .ready(spaceID: 1)
        session.showMarker(windowQuartz: visible)
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
               && session.outerMinimizeFallbackAnchor?.edge == edge && control.writes == [true] && submitted.count == 1,
               "a healthy wake preserves a clamped anchor without another frame or minimize")
        ReplayInput.mouseLocation = CGPoint(x: visible.midX, y: 1080 - visible.midY)
        session.marker.onHoverEntered?()
        w.clock.advance(by: 1.0)
        expect(session.isExpanded && control.writes == [true, false] && submitted.last == visible,
               "a direct outer hover still goes through the anchored reveal transaction")
        let resized = CGRect(x: visible.minX + (left ? 0 : -30), y: visible.minY,
                             width: visible.width + 30, height: visible.height + 12)
        control.currentFrame = resized
        session.adoptExpandedGeometry(frame: resized, display: display)
        session.togglePin()
        ReplayInput.mouseLocation = CGPoint(x: 300, y: 50)
        w.clock.advance(by: 1)
        expect(session.isPinned && control.writes == [true, false] && session.presentation == .systemMinimize,
               "resize and pin preserve the sticky outer transport")
        session.togglePin()
        let frameCount = submitted.count
        w.clock.advance(by: 1)
        expect(control.writes == [true, false, true] && submitted.count == frameCount && session.busy,
               "the leave watcher recollapses directly without re-running the failed slide")
        control.minimized = true
        session.confirmOwnedMinimize()
        expect(session.isCollapsed && session.restoreFrame == resized && session.marker.kind == .outerStrip,
               "a second completed cycle keeps the resized visible frame and the same rail")
    }

    do {
        let session = fixture()
        control.clampFrame = { $0.minX == primary.frame.maxX ? $0.offsetBy(dx: -40, dy: 0) : $0 }
        _ = session.collapse()
        control.minimized = true
        session.confirmOwnedMinimize()
        let companion = outer("fixture.clean")
        companion.displayID = primary.id
        companion.restoreFrame = session.restoreFrame?.offsetBy(dx: 0, dy: 8)
        let mixed = MergeReplay([session, companion])
        expect(mixed.strip.model?.segments.count == 2
               && mixed.strip.model?.segments.allSatisfy { $0.kind == .outerStrip } == true
               && mixed.host.seamApproachSegments().isEmpty,
               "a clean slide and clamped minimize share an outer strip with no hidden approach band")
        let dwell = mixed.hover(session)
        w.clock.time += 1
        dwell?()
        expect(dwell != nil && session.isExpanded && companion.isCollapsed && control.writes == [true, false],
               "a direct mixed-rail hover reveals just the clamped member via its anchored transport")
        mixed.host.shutdown()
    }
    do {
        reset()
        let seam = makeSession()
        control.minimized = true
        seam.marker.hasPointerInside = true
        seam.rearmMarkerHoverAfterMouseUp()
        expect(seam.chrome.hoverDelayTimer == nil && control.writes.isEmpty,
               "mouse-up on a seam panel cannot arm a second direct dwell after seam arbitration")
        let subject = makeSession(expanded: true)
        control.minimized = false
        var changes: [String] = []
        subject.onCollapsed = { _ in changes.append("suppress") }
        subject.onChanged = { _ in changes.append("reevaluate") }
        _ = subject.collapse()
        control.minimized = true
        subject.confirmOwnedMinimize()
        expect(changes.suffix(2) == ["suppress", "reevaluate"],
               "suppress a newly collapsed seam before the generic change signal can re-arm a zero-delay reveal")
    }
    do {
        reset()
        let target = DisplayGeometry(id: "above", frame: CGRect(x: 1440, y: -1080, width: 900, height: 800),
            visibleFrame: CGRect(x: 1440, y: -1050, width: 900, height: 750))
        ReplayDisplays.displays = [primary, target]
        let session = outer("fixture.cross-display-pocket")
        session.phase = .idle
        let raw = CGRect(x: 10, y: 200, width: 1000, height: 900)
        control.currentFrame = CGRect(x: 60, y: 150, width: 400, height: 300)
        let accepted = session.capture(edge: .right, frame: raw, display: target,
            screen: ReplayScreen(geometry: target), primaryHeight: 1080)
        expect(accepted && session.isCollapsed && session.preferredSize == raw.size
               && session.restoreFrame == target.visibleFrame
               && control.currentFrame == CGRect(x: 2340, y: -1050, width: 900, height: 750),
               "a cross-display pocket uses one admitted size and parks on the selected display's negative-Y span")
    }
    do {
        let session = fixture()
        control.clampFrame = { $0.minX == primary.frame.maxX ? $0.offsetBy(dx: -40, dy: 0) : $0 }
        _ = session.collapse()
        control.minimized = true
        session.confirmOwnedMinimize()
        _ = session.expand(fromDock: false)
        Preferences.shared.fallbackToMinimizeWhenClamped = false
        control.clampFrame = nil
        _ = session.collapse()
        expect(session.isCollapsed && session.presentation == .slideOffscreen
               && session.outerMinimizeFallbackAnchor == nil && control.writes == [true, false],
               "an explicit opt-out clears the sticky transport on the next natural collapse")
        Preferences.shared.fallbackToMinimizeWhenClamped = true
    }

    do {
        let session = fixture()
        control.blockFrameWrites = true
        _ = session.collapse()
        let alphaCount = surface.alphaWrites.count
        expect(session.confirmations.outerPark != nil && session.busy && control.writes.isEmpty
               && session.expand(fromDock: false, source: .shortcut),
               "an acknowledged unchanged frame waits and admits the newest named target")
        w.clock.time += 0.5
        surface.reportedFrame = .zero
        control.currentFrame.origin.x = primary.frame.maxX
        _ = session.reconcilePendingWindowWrites()
        expect(session.busy && control.frameWrites == 1 && alphaCount == surface.alphaWrites.count && control.writes.isEmpty,
               "an unpublished WindowServer frame causes a read-only poll, not a second hide")
        control.blockFrameWrites = false
        surface.reportedFrame = nil
        w.clock.time += 0.5
        _ = session.reconcilePendingWindowWrites()
        expect(session.isExpanded && !session.busy && !session.hasPendingWriteConfirmation
               && control.frameWrites == 2 && control.writes.isEmpty,
               "only after physical agreement can the queued outer reveal run once")
    }
    do {
        let session = fixture()
        control.blockFrameWrites = true
        _ = session.collapse()
        session.prepareForScreenSetChange()
        w.clock.time += 2
        expect(!session.reconcilePendingWindowWrites() && control.frameWrites == 1
               && control.writes.isEmpty && !session.busy && !session.presentationRequests.hasOutstandingRequest,
               "a display pause invalidates the pending outer readback, including its fallback")
    }
    do {
        let session = fixture()
        session.animator.delays = true
        _ = session.collapse()
        surface.pid += 1
        session.animator.pending?()
        expect(session.awaitingWindowControl && !session.busy && surface.alphaWrites.isEmpty && control.writes.isEmpty,
               "a reassigned number cannot receive a stale terminal opacity or minimize write")
    }
    do {
        let session = fixture()
        session.phase = .collapsed
        control.currentFrame.origin.x = 1360
        control.minimizeWriteStatus = .failure
        _ = w.rescue.persist(session: session)
        session.handleWindowGeometryNotification()
        w.clock.advance(by: 1)
        expect(session.awaitingWindowControl && !session.busy && session.unconfirmedOwnedMinimize
               && !session.presentationRequests.hasOutstandingRequest && session.savedRescue != nil
               && control.writes == [true] && control.frameWrites == 0,
               "a rejected late 80pt clamp minimize retains rescue without a redundant frame or concurrent writer")
    }
    for stale in [false, true] {
        let session = fixture()
        session.phase = .collapsed
        control.currentFrame.origin.x = 1400
        control.holdLane = true
        let reads = control.observations
        session.handleWindowGeometryNotification()
        w.clock.advance(by: 1)
        expect(control.deferredRead != nil && control.observations == reads
               && !session.awaitingWindowControl && control.writes.isEmpty,
               "a held PID lane defers a geometry sample instead of invalidating a live binding")
        if stale { session.prepareForScreenSetChange() }
        control.holdLane = false
        control.deferredRead?()
        control.deferredRead = nil
        expect(control.writes == (stale ? [] : [true]) && !session.awaitingWindowControl,
               "only a still-current deferred sample may upgrade the late clamp")
    }
    for fromRecovery in [false, true] {
        let session = fixture()
        control.clampFrame = { $0.minX == primary.frame.maxX ? $0.offsetBy(dx: -40, dy: 0) : $0 }
        if fromRecovery {
            session.phase = .collapsed
            _ = session.reconcileScreenSetPresentation()
        } else {
            session.phase = .idle
            _ = session.capture(edge: .right, frame: control.currentFrame, display: primary,
                screen: ReplayScreen(geometry: primary), primaryHeight: 1080)
        }
        session.prepareForScreenSetChange()
        session.prepareForScreenSetChange()
        w.clock.time += 0.4
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .waitingForControl
               && session.hasPendingWriteConfirmation && !session.busy && control.writes == [true],
               "a topology pause retires stale coordinates, not the existing acknowledged hide deadline")
        var callbacks = 0
        session.onControlReady = { _ in callbacks += 1 }
        control.minimized = true
        _ = session.reconcilePendingWindowWrites()
        expect(callbacks == 1 && session.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
               && session.isCollapsed && control.writes == [true] && !session.hasPendingWriteConfirmation,
               "one delayed minimize wakes the coordinator without replaying an old collapse or writing again")
    }
    for anchored in [false, true] {
        let session = fixture()
        if anchored { session.presentation = .systemMinimize; session.outerMinimizeFallbackAnchor = (primary.id, .right) }
        _ = w.rescue.persist(session: session)
        control.minimized = true
        _ = session.collapse(source: .automatic)
        expect((anchored ? session.isCollapsed : session.isIdle) && !session.busy && control.writes.isEmpty,
               "a late external miniaturize notification cannot turn a leave tick into another hide")
    }
    do {
        let session = fixture()
        session.phase = .collapsed
        control.rejectFrameWrites = true
        expect(session.reconcileScreenSetPresentation() == .waitingForControl
               && session.pendingPresentation?.presentation == .systemMinimize
               && control.writes == [true] && control.frameWrites == 1,
               "a refused offscreen placement during recovery uses the same fallback without retrying the frame")
        control.minimized = true
        expect(session.reconcileScreenSetPresentation() == .succeeded && !session.busy && session.isCollapsed,
               "recovery can complete directly from the verified system hide")
    }
    do {
        let session = fixture()
        control.minimized = true
        _ = w.rescue.persist(session: session)
        session.prepareForScreenSetChange()
        w.gate.state.isApplying = true
        let result = session.reconcileScreenSetPresentation(inspectFirst: true)
        w.gate.state.isApplying = false
        expect(result == .succeeded && session.isIdle && control.minimized == true && control.writes.isEmpty,
               "an external minimize of an expanded slide during a pause is not a request to deminimize")
    }
    do {
        reset()
        let session = makeSession("fixture.changed-seam")
        control.minimized = true
        ReplayDisplays.displays = [ReplayDisplays.external]
        expect(session.reconcileScreenSetPresentation(inspectFirst: true) == .succeeded
               && session.usingSharedMinimize && session.railKind == .outerStrip && !session.needsSeamApproach
               && session.outerMinimizeFallbackAnchor == nil && control.writes.isEmpty,
               "hotplug exposes a shared edge without inventing a sticky clamp or eagerly restoring it")
        _ = session.expand(fromDock: false)
        _ = session.collapse()
        expect(session.isCollapsed && session.presentation == .slideOffscreen && control.writes == [false],
               "the lazy former seam converts to a clean outer slide after the next reveal")
    }
}

@MainActor
private func runOuterParkAndShortcutReplay(_ expect: (Bool, String) -> Void) {
    let w = ReplayWorld.shared
    func resetWorld() {
        w.control.minimized = false
        w.control.currentFrame = ReplayDisplays.initialFrame
        w.control.writes = []
        w.control.frameWrites = 0
        w.control.syncDeminimize = true
        w.control.blockFrameWrites = false
        w.control.frameTimeoutAfterCommit = false
        w.control.rejectFrameWrites = false
        w.control.clampMenuBarOffset = 0
        w.control.clampFrame = nil
        w.control.minimizeWriteStatus = .success
        w.control.committedMinimizeRead = nil
        w.control.canMinimize = true
        w.control.windowNumber = 42
        w.control.standardWindow = true
        w.control.fullScreen = false
        w.control.focusedOverride = nil
        w.surface.observedAlpha = 1
        w.surface.pid = 2_000_000
        w.surface.windowID = 42
        w.surface.rejectAlphaWrites = false
        w.surface.reportedFrame = nil
        w.surface.alphaWrites = []
        w.spaces.delayPreparation = false
        w.spaces.destinationDecisions = []
        w.clock.pending = []
        w.clock.clearScheduled()
        w.gate.state = EnvironmentGateState()
        w.events = []
        w.focusRequests = []
        w.gate.revealFocus = nil
        ReplayDisplays.displays = [ReplayDisplays.primary, ReplayDisplays.external]
    }
    defer { resetWorld() }


    runAnchoredSeamRecoveryReplay(reset: resetWorld, expect: expect)
    runOuterTransportReplay(reset: resetWorld, expect: expect)

    // Observe the consequences of a failed Space commit beyond the first inverse write.
    func deliverMinimize(_ value: Bool, to session: StashSession) {
        w.control.minimized = value
        let name = value ? kAXWindowMiniaturizedNotification : kAXWindowDeminiaturizedNotification
        session.binding.enqueueNotification(name as String, element: w.element, generation: session.windowBindingGeneration)
        w.clock.drain()
    }
    for useAX in [true, false] {
        for action in ["none", "toggle", "twice", "show", "changed-again", "system-restore"] {
            resetWorld()
            w.clock.time = 100
            w.spaces.confirmations = 0
            w.spaces.destinationDecisions = [true, true, false]
            let s = makeSession()
            var opens = 0
            s.onExpanded = { _ in opens += 1 }
            w.control.minimized = true
            _ = s.expand(fromDock: false)
            expect(!s.busy && s.hasPendingWriteConfirmation && s.isCollapsed && w.control.writes == [false, true],
                   "a failed commit retires the old reveal but tracks its inverse")
            w.clock.time = 100.05
            if useAX { deliverMinimize(false, to: s) } else { s.reconcileMinimized() }
            expect(s.isCollapsed && w.control.frameWrites == 1 && opens == 0,
                   "neither a stale AX restore nor a poll reopens the cancelled reveal")
            w.clock.time = 100.075
            switch action {
            case "show", "changed-again": s.setPresentation(expanded: true, source: .shortcut)
            case "toggle": s.toggleFromShortcut()
            case "twice": s.toggleFromShortcut(); s.toggleFromShortcut()
            default: break
            }
            if action == "changed-again" { w.spaces.destinationDecisions = [false] }
            expect(s.isCollapsed && w.control.writes == [false, true],
                   "later commands coalesce without racing the compensation")
            w.clock.time = 100.15
            deliverMinimize(true, to: s)
            w.clock.drain()
            let retry = action == "toggle" || action == "show"
            expect(s.isExpanded == retry && !s.busy && !s.hasPendingWriteConfirmation
                   && opens == (retry ? 1 : 0) && w.control.writes == (retry ? [false, true, false] : [false, true])
                   && w.spaces.confirmations == (retry ? 7 : action == "changed-again" ? 4 : 3),
                   "only fresh intent replays after compensation and rechecks the destination (\(action), AX \(useAX))")
            if action == "system-restore" {
                w.clock.time = 100.2
                deliverMinimize(false, to: s)
                expect(s.isExpanded && opens == 1, "a distinct restore after a confirmed hide is adopted immediately")
            }
        }
    }
    for accepted in [true, false] {
        resetWorld()
        let s = makeSession()
        w.control.minimized = true
        w.control.syncDeminimize = false
        s.scheduleDeferredGeometryReconciliation()
        let staleGeometry = s.pendingGeometryDetach
        _ = s.expand(fromDock: false)
        if !accepted { w.control.minimizeWriteStatus = .failure }
        s.cancelPendingSpaceReveal()
        if accepted {
            let reads = w.control.observations
            staleGeometry?.perform()
            expect(staleGeometry != nil && w.control.observations == reads && s.hasPendingWriteConfirmation,
                   "a geometry callback queued before cancellation cannot take over the compensating write")
            s.reconcileMinimized()
            expect(s.hasPendingWriteConfirmation, "a true read may predate both writes during cancellation")
            w.clock.time += 0.4
            deliverMinimize(false, to: s)
            expect(s.isCollapsed && w.control.frameWrites == 0, "late deminimize stays owned until confirmed or expired")
            w.clock.time += 2
            s.reconcileMinimized()
            expect(!s.busy && !s.isExpanded && (s.awaitingWindowControl || s.isIdle),
                   "unsettled compensation has a bounded recovery outcome")
        } else {
            expect(s.isIdle || s.awaitingWindowControl, "a rejected compensation cannot hide behind a stale true read")
        }
    }

    // Current displays can have a gap narrower than the parked window.
    for path in ["inspect", "reflow", "first", "narrow"] {
        resetWorld()
        let a = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let b = CGRect(x: 0, y: -1080, width: 2560, height: 1080)
        let c = CGRect(x: 2560, y: -100, width: 1920, height: 1080)
        ReplayDisplays.displays = [.init(id: "primary", frame: a), .init(id: "b", frame: b), .init(id: "c", frame: c)]
        let width: CGFloat = path == "narrow" ? 600 : 1200
        let target = CGRect(x: a.maxX - width, y: 200, width: width, height: 500)
        let s = makeSession(edge: .right, expanded: path == "first")
        s.displayID = "primary"
        s.restoreFrame = target
        s.rescueVisibleFrame = target
        s.rescueDisplayFrame = a
        s.lockedWidth = width
        w.control.currentFrame = path == "inspect" ? target.offsetBy(dx: width, dy: 0) : target
        if path == "first" {
            var attempts: [CGRect] = []
            w.control.clampFrame = { attempts.append($0); return $0 }
            s.startLeaveWatch()
            _ = s.collapse(source: .automatic)
            expect(s.isIdle && s.leaveTimer == nil && w.control.currentFrame == target
                   && attempts.allSatisfy { !$0.intersects(c) },
                   "unsafe parking returns to a visible desktop without writing onto the neighbor or retrying leave")
        } else {
            let result = s.reconcileScreenSetPresentation(inspectFirst: path == "inspect")
            expect(path == "narrow" ? (result == .succeeded && w.control.frameWrites == 1)
                    : (result == .failed && w.control.frameWrites == 0),
                   "all-display preflight agrees for wake and reflow, including a safe narrow window")
        }
    }
    for recover in [true, false] {
        resetWorld()
        let s = makeSession(edge: .right)
        let visible = CGRect(x: 2860, y: 50, width: 500, height: 400)
        let hidden = visible.offsetBy(dx: 500, dy: 0)
        s.restoreFrame = visible
        s.rescueVisibleFrame = visible
        w.control.currentFrame = hidden
        w.control.blockFrameWrites = true
        var opens = 0
        s.onExpanded = { _ in opens += 1 }
        _ = s.expand(fromDock: false)
        let writes = w.control.frameWrites
        expect(opens == 0 && s.isCollapsed && s.hasPendingWriteConfirmation, "acknowledged writes wait for placement")
        if recover { w.control.currentFrame = visible }
        w.clock.time += recover ? 0.4 : 2
        s.reconcileMinimized()
        expect(!s.busy && !s.hasPendingWriteConfirmation && s.isExpanded == recover
               && opens == (recover ? 1 : 0) && (!recover || w.control.frameWrites == writes),
               "a late placement settles read-only, while a stuck window cannot publish expansion")
    }

    for sibling in [false, true] {
        resetWorld()
        let s = makeSession(expanded: true)
        w.surface.hits = []
        if sibling {
            w.control.focusedOverride = AXUIElementCreateApplication(2_000_001)
            ReplayWorkspace.shared.frontmostApplication = s.application
        }
        s.startLeaveWatch()
        w.clock.advance(by: 0.2)
        expect(w.control.writes.isEmpty, "the initial outside sample preserves the leave dwell")
        w.clock.advance(by: 0.4)
        expect(w.control.writes == [true], "the dwell belongs to one window regardless of focused sibling")
        ReplayWorkspace.shared.frontmostApplication = nil
        s.leaveWatcher.stop()
    }
    resetWorld()


    // Foreground rights belong to input, even when placement finishes out of order.
    for batch in [false, true] {
        for reverse in [false, true] {
            resetWorld()
            let first = outer("first"), last = outer("last")
            first.preferredOrder = 11
            first.animator.delays = true
            last.animator.delays = true
            let engine = StashEngine(services: w.services, environmentGate: w.gate)
            if batch {
                engine.applyPresentationCommand([last, first], expanded: true, source: .shortcut)
            } else {
                engine.applyPresentationCommand([first], expanded: true, source: .shortcut)
                engine.applyPresentationCommand([last], expanded: true, source: .shortcut)
            }
            expect(w.focusRequests.isEmpty, "activation must wait for confirmed placement")
            for member in reverse ? [last, first] : [first, last] { member.animator.pending?() }
            expect(first.isExpanded && last.isExpanded && w.focusRequests == [batch ? first.mergeID : last.mergeID],
                   "one selected window requests focus regardless of completion order")
        }
    }
    resetWorld()
    do {
        let a = outer("first"), b = outer("second")
        let engine = StashEngine(services: w.services, environmentGate: w.gate)
        engine.applyPresentationCommand([a, b], expanded: true, source: .shortcut)
        expect(a.isExpanded && b.isExpanded && w.focusRequests == [a.mergeID],
               "a synchronous batch without recency selects only the first command member")
    }
    resetWorld()
    do {
        let s = makeSession()
        w.control.minimized = false
        s.expandFromDock()
        expect(s.isExpanded && w.focusRequests.isEmpty && w.gate.revealFocus == nil,
               "a system-restored window drops any unused activation choice")
    }
    for takeover in ["key", "otherApplication", "cancel", "alreadyOpen"] {
        resetWorld()
        let s = outer()
        s.animator.delays = true
        let engine = StashEngine(services: w.services, environmentGate: w.gate)
        engine.applyPresentationCommand([s], expanded: true, source: .shortcut)
        engine.inventory.noteUserInput(at: w.clock.uptime - 1)
        expect(s.ownsRevealFocus, "delayed delivery of the triggering keystroke preserves focus ownership")
        switch takeover {
        case "key": engine.inventory.noteUserInput(at: w.clock.uptime + 0.1)
        case "otherApplication":
            ReplayWorkspace.shared.frontmostApplication = ReplayApplication(pid: 2_000_001, bundleID: "test.other")
        case "alreadyOpen":
            let visible = makeSession("other", edge: .right, expanded: true)
            engine.applyPresentationCommand([visible], expanded: true, source: .shortcut)
        default: s.cancelPendingSpaceReveal()
        }
        s.animator.pending?()
        expect(s.isExpanded && w.focusRequests.isEmpty, "a later interaction or environment change retires old activation")
        ReplayWorkspace.shared.frontmostApplication = nil
    }
    for action in ["opacity", "cancel", "dock"] {
        resetWorld()
        let s = makeSession()
        w.control.minimized = true
        if action == "dock" { w.spaces.destinationDecisions = [true, true, false] }
        else { w.surface.observedAlpha = 0 }
        _ = s.expand(fromDock: false)
        expect(s.isCollapsed && w.focusRequests.isEmpty && s.hasPendingWriteConfirmation,
               "neither opaque-state lag nor Space failure can grant premature activation")
        let writes = w.control.frameWrites
        if action == "cancel" {
            s.prepareForScreenSetChange()
            w.surface.observedAlpha = 1
            s.reconcileMinimized()
            expect(s.isCollapsed && !s.hasPendingWriteConfirmation && w.focusRequests.isEmpty,
                   "cancelled readback cannot resume or claim focus")
        } else if action == "dock" {
            s.noteSystemThumbnailRestore()
            w.clock.time += 2
            s.reconcileMinimized()
            expect(s.isExpanded && !s.busy && w.focusRequests.isEmpty,
                   "independent thumbnail evidence survives compensation without stealing focus")
        } else {
            w.surface.observedAlpha = 1
            s.reconcileMinimized()
            expect(s.isExpanded && w.control.frameWrites == writes && w.focusRequests == [s.mergeID],
                   "late opacity is verified without a second placement")
        }
    }
    resetWorld()

    for covering in [true, false] {
        resetWorld()
        let s = makeSession(expanded: true)
        let frame = ReplayDisplays.initialFrame
        ReplayInput.mouseLocation = CGPoint(x: frame.midX, y: ReplayDisplays.primary.frame.height - frame.midY)
        let own = WindowSurfaceHit(windowID: 42, pid: s.pid, frame: frame)
        let sibling = WindowSurfaceHit(windowID: 77, pid: s.pid, frame: frame)
        w.surface.hits = covering ? [sibling, own] : [own, sibling]
        s.startLeaveWatch()
        w.clock.advance(by: 0.6)
        expect(w.control.writes == (covering ? [true] : []),
               "only the topmost sibling owns the pointer at overlapping window coordinates")
        s.leaveWatcher.stop()
        ReplayInput.mouseLocation = .zero
        w.surface.hits = []
    }

    for postWrite in [true, false] {
        resetWorld()
        let s = makeSession(edge: .right)
        let visible = CGRect(x: 2860, y: 50, width: 500, height: 400)
        let hidden = visible.offsetBy(dx: 500, dy: 0)
        s.restoreFrame = visible
        s.rescueVisibleFrame = visible
        ReplayDisplays.displays.append(.init(id: "third", frame: CGRect(x: 3360, y: 460, width: 1440, height: 900)))
        w.control.currentFrame = postWrite ? visible : hidden.offsetBy(dx: 0, dy: 24)
        if postWrite { w.control.clampMenuBarOffset = 24 }
        let result = s.reconcileScreenSetPresentation(inspectFirst: true)
        if postWrite {
            expect(result == .waitingForControl, "post-write bleed cannot commit even outside the home display")
            w.clock.time += 2
            expect(s.reconcileScreenSetPresentation() == .failed && w.control.frameWrites == 1,
                   "persistent post-write bleed expires without spending retries on intermediate observations")
        } else {
            expect(result == .succeeded && w.control.currentFrame == hidden && w.control.frameWrites == 1,
                   "wake repairs a 14-point overlap with another display instead of acknowledging the drift")
        }
    }

    for delay in [0.576, 0.605, 0.624, 0.647, 0.649, 0.653, 0.693] {
        resetWorld()
        let s = makeSession(expanded: true)
        s.phase = .captured
        expect(s.collapse(source: .capture) && s.hasPendingWriteConfirmation &&
               s.isManaged && !w.journal.dossiers.isEmpty, "delayed Stickies capture retains membership and rescue")
        w.clock.time += 0.5
        s.reconcileMinimized()
        w.clock.time += delay - 0.5
        deliverMinimize(true, to: s)
        s.toggleFromShortcut()
        expect(s.isExpanded && w.control.writes == [true, false],
               "the next shortcut can still reveal the delayed capture")
    }

    do {
        resetWorld()
        let s = makeSession()
        w.control.minimized = true
        w.spaces.destinationDecisions = [true, true, false]
        _ = s.expand(fromDock: false)
        s.toggleFromShortcut()
        s.cancelPendingSpaceReveal()
        s.cancelPendingSpaceReveal()
        deliverMinimize(true, to: s)
        expect(s.isCollapsed && !s.busy && !s.hasPendingWriteConfirmation && w.control.writes == [false, true]
               && w.focusRequests.isEmpty, "further Space changes retire input but keep the outstanding inverse")
    }
    resetWorld()
    // 1a. Clamped outer-edge collapse (16pt sliver) succeeds as slideOffscreen only when WindowServer confirms alpha == 0
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    let savedFallbackDefault = Preferences.shared.fallbackToMinimizeWhenClamped
    defer { Preferences.shared.fallbackToMinimizeWhenClamped = savedFallbackDefault }
    let clampedRight = CGRect(x: 940, y: 80, width: 500, height: 400)
    w.control.currentFrame = clampedRight
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.surface.observedAlpha = 0.0
    let transparentClamped = makeSession("com.apple.Finder", edge: .right, expanded: true)
    transparentClamped.displayID = ReplayDisplays.primary.id
    transparentClamped.restoreFrame = clampedRight
    transparentClamped.rescueVisibleFrame = clampedRight
    transparentClamped.rescueDisplayFrame = ReplayDisplays.primary.frame
    expect(transparentClamped.collapse(source: .explicit)
           && transparentClamped.phase == .collapsed
           && transparentClamped.presentation == .slideOffscreen
           && !transparentClamped.usingSharedMinimize
           && w.surface.alphaWrites.contains(0),
           "clamped 16pt outer-edge collapse stays slideOffscreen when WindowServer confirms alpha == 0")

    // 1b. macOS 27 regression: 16pt clamped sliver where CGSSetWindowAlpha returns success but kCGWindowAlpha stays 1.0
    // With fallback ON (default), cleanly upgrades to INV-9 systemMinimize instead of leaving an opaque strip sticking out.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.control.currentFrame = clampedRight
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.surface.observedAlpha = 1.0
    let opaqueClamped = makeSession("com.apple.Finder", edge: .right, expanded: true)
    opaqueClamped.displayID = ReplayDisplays.primary.id
    opaqueClamped.restoreFrame = clampedRight
    opaqueClamped.rescueVisibleFrame = clampedRight
    opaqueClamped.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = opaqueClamped.collapse(source: .explicit)
    w.control.minimized = true
    w.clock.time += 0.5
    opaqueClamped.confirmOwnedMinimize()
    let mac27Failures = StashDiagnostics.failureSnapshot().entries
    expect(opaqueClamped.phase == .collapsed
           && opaqueClamped.presentation == .systemMinimize
           && opaqueClamped.usingSharedMinimize
           && w.surface.alphaWrites.last == 1.0
           && mac27Failures.contains(where: { $0.category == .outerParkFallbackMinimize && $0.reason == "alphaIneffective" }),
           "clamped 16pt outer window with unreflected alpha == 1.0 falls back to INV-9 minimize when fallback is ON")

    // 1c. With fallback OFF, 16pt opaque clamped sliver rolls back cleanly with alphaIneffective instead of sticking out.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = false
    w.control.currentFrame = clampedRight
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.surface.observedAlpha = 1.0
    let opaqueRejected = makeSession("com.apple.Finder", edge: .right, expanded: true)
    opaqueRejected.displayID = ReplayDisplays.primary.id
    opaqueRejected.restoreFrame = clampedRight
    opaqueRejected.rescueVisibleFrame = clampedRight
    opaqueRejected.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = opaqueRejected.collapse(source: .explicit)
    let rejectedEntries = StashDiagnostics.failureSnapshot().entries
    expect(opaqueRejected.phase == .idle
           && rejectedEntries.contains(where: { $0.category == .outerParkRejected && $0.reason == "alphaIneffective" }),
           "clamped 16pt outer window with unreflected alpha == 1.0 rejects cleanly when fallback is OFF")

    // 2. Strongly clamped outer-edge collapse (80pt > 48pt tolerance) with fallback OFF records failure and rolls back
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = false
    w.control.currentFrame = clampedRight
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 80, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    let blockedSession = makeSession("com.example.ClampedApp", edge: .right, expanded: true)
    blockedSession.displayID = ReplayDisplays.primary.id
    blockedSession.restoreFrame = clampedRight
    blockedSession.rescueVisibleFrame = clampedRight
    blockedSession.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = blockedSession.collapse(source: .explicit)
    let offFailures = StashDiagnostics.failureSnapshot().entries
    expect(blockedSession.phase == .idle
           && offFailures.contains(where: { $0.category == .outerParkRejected && $0.reason == "clampedBeyondTolerance" && $0.appBundleID == "com.example.ClampedApp" }),
           "strongly clamped outer-edge collapse with fallback OFF restores cleanly and records outerParkRejected")

    // 3. Strongly clamped outer-edge collapse with Strategy B fallback ON falls back to INV-9 systemMinimize
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.control.currentFrame = clampedRight
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 80, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.control.minimized = false
    let fallbackSession = makeSession("com.example.ClampedApp", edge: .right, expanded: true)
    fallbackSession.displayID = ReplayDisplays.primary.id
    fallbackSession.restoreFrame = clampedRight
    fallbackSession.rescueVisibleFrame = clampedRight
    fallbackSession.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = fallbackSession.collapse(source: .explicit)
    // Simulate async minimize readback completion on the 0.5s poll.
    w.control.minimized = true
    w.clock.time += 0.5
    fallbackSession.confirmOwnedMinimize()
    let onFailures = StashDiagnostics.failureSnapshot().entries
    expect(fallbackSession.phase == .collapsed
           && fallbackSession.presentation == .systemMinimize
           && fallbackSession.usingSharedMinimize
           && fallbackSession.outerMinimizeFallbackAnchor?.displayID == ReplayDisplays.primary.id
           && fallbackSession.outerMinimizeFallbackAnchor?.edge == .right
           && w.surface.alphaWrites.last == 1.0
           && onFailures.contains(where: { $0.category == .outerParkFallbackMinimize && $0.reason == "clampedBeyondTolerance" }),
           "Strategy B fallback ON restores alpha=1, minimizes clamped outer window via INV-9, and records outerParkFallbackMinimize")

    // 3b. An agreed opaque lip need not remain visible for the full recovery timeout.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.clock.time = 300
    w.control.minimized = false
    w.control.currentFrame = CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: 100, width: 500, height: 400)
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.surface.observedAlpha = 1.0
    let recoveryClamped = makeSession("com.example.RecoveryClamp", edge: .right, expanded: false)
    recoveryClamped.displayID = ReplayDisplays.primary.id
    recoveryClamped.presentation = .slideOffscreen
    recoveryClamped.restoreFrame = clampedRight
    recoveryClamped.rescueVisibleFrame = clampedRight
    recoveryClamped.rescueDisplayFrame = ReplayDisplays.primary.frame
    expect(recoveryClamped.reconcileScreenSetPresentation() == .waitingForControl && recoveryClamped.busy
           && w.control.writes == [true] && w.control.frameWrites == 1,
           "clamped opaque outer recovery submits the system hide immediately without a visible frame rewrite")
    w.clock.time = 300.75
    w.control.minimized = false
    let upgraded = recoveryClamped.reconcileScreenSetPresentation()
    expect(upgraded == .waitingForControl
           && recoveryClamped.presentation == .systemMinimize
           && recoveryClamped.usingSharedMinimize
           && recoveryClamped.outerMinimizeFallbackAnchor?.displayID == ReplayDisplays.primary.id
           && recoveryClamped.outerMinimizeFallbackAnchor?.edge == .right,
           "readback of an upgraded opaque clamp retains its original INV-9 hide")
    w.control.minimized = true
    expect(recoveryClamped.reconcileScreenSetPresentation() == .succeeded
           && recoveryClamped.phase == .collapsed && !recoveryClamped.busy,
           "upgraded clamped outer recovery confirms once minimized")

    // 3c. Late post-collapse AXMoved clamping acquires presentation ownership so queued user input survives,
    // and cleanly restores presentation when minimize cannot start.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.clock.time = 400
    w.control.minimized = false
    w.control.currentFrame = CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: 100, width: 500, height: 400)
    w.surface.observedAlpha = 1.0
    let lateClamped = makeSession("com.example.LateClamp", edge: .right, expanded: false)
    lateClamped.displayID = ReplayDisplays.primary.id
    lateClamped.presentation = .slideOffscreen
    lateClamped.restoreFrame = clampedRight
    lateClamped.rescueVisibleFrame = clampedRight
    lateClamped.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = w.rescue.persist(session: lateClamped)
    lateClamped.handleWindowGeometryNotification()
    w.clock.advance(by: 1.0)
    expect(lateClamped.presentation == .systemMinimize
           && lateClamped.usingSharedMinimize
           && lateClamped.busy
           && lateClamped.presentationRequests.active != nil,
           "late AXMoved clamp upgrade acquires presentationRequests ownership before minimizing")
    expect(lateClamped.expand(fromDock: false, source: .shortcut)
           && lateClamped.presentationRequests.pending?.expanded == true,
           "explicit expand during late-clamp minimize queues cleanly instead of being dropped")
    w.control.minimized = true
    w.clock.time += 0.5
    lateClamped.confirmOwnedMinimize()
    expect(lateClamped.phase == .expanded && !lateClamped.usingSharedMinimize,
           "queued explicit expand replays after late-clamp minimize settles")

    // 3d. A new visible frame is unnecessary even if placement would be refused.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.clock.time = 450
    w.control.minimized = false
    w.control.rejectFrameWrites = true
    w.control.currentFrame = CGRect(x: ReplayDisplays.primary.frame.maxX - 16, y: 100, width: 500, height: 400)
    w.surface.observedAlpha = 1.0
    let lateFailed = makeSession("com.example.LateClampFail", edge: .right, expanded: false)
    lateFailed.displayID = ReplayDisplays.primary.id
    lateFailed.presentation = .slideOffscreen
    lateFailed.restoreFrame = clampedRight
    lateFailed.rescueVisibleFrame = clampedRight
    lateFailed.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = w.rescue.persist(session: lateFailed)
    lateFailed.handleWindowGeometryNotification()
    w.clock.advance(by: 1.0)
    expect(lateFailed.busy && lateFailed.presentationRequests.active != nil
           && lateFailed.outerMinimizeFallbackAnchor?.edge == .right
           && lateFailed.presentation == .systemMinimize && w.control.writes == [true] && w.control.frameWrites == 0,
           "late clamps never jump back to the desktop before minimizing, even when frame writes are refused")
    w.control.minimized = true
    lateFailed.confirmOwnedMinimize()
    expect(!lateFailed.busy && lateFailed.isCollapsed && lateFailed.presentationRequests.active == nil,
           "confirmed late clamp releases the presentation owner")
    w.control.rejectFrameWrites = false

    // 3e. Outer collapse where final offscreen placement write returns false while window stays readable on screen
    // still qualifies for INV-9 minimize fallback when fallback is ON.
    resetWorld()
    StashDiagnostics.clearFailures()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    Preferences.shared.fallbackToMinimizeWhenClamped = true
    w.clock.time = 500
    w.control.minimized = false
    w.control.currentFrame = clampedRight
    w.control.frameTimeoutAfterCommit = true
    w.control.clampFrame = { requested in
        if requested.minX >= ReplayDisplays.primary.frame.maxX - 1 {
            return CGRect(x: ReplayDisplays.primary.frame.maxX - 80, y: requested.minY,
                          width: requested.width, height: requested.height)
        }
        return requested
    }
    w.surface.observedAlpha = 1.0
    let rejectedPlace = makeSession("com.example.RefusedOffscreen", edge: .right, expanded: true)
    rejectedPlace.displayID = ReplayDisplays.primary.id
    rejectedPlace.restoreFrame = clampedRight
    rejectedPlace.rescueVisibleFrame = clampedRight
    rejectedPlace.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = rejectedPlace.collapse(source: .explicit)
    w.control.frameTimeoutAfterCommit = false
    w.control.minimized = true
    w.clock.time += 0.5
    rejectedPlace.confirmOwnedMinimize()
    expect(rejectedPlace.phase == .collapsed
           && rejectedPlace.presentation == .systemMinimize
           && rejectedPlace.usingSharedMinimize,
           "outer collapse whose offscreen frame write fails while clamped on screen falls back to INV-9 minimize")

    // 4. Recovery ConfirmationDriver rejects clamped lip when alpha == 1.0, confirms when alpha == 0.0 or overlap == 0
    let driver = ConfirmationDriver()
    let hiddenLeft = CGRect(x: -500, y: 80, width: 500, height: 400)
    let clampedLeft = CGRect(x: -484, y: 80, width: 500, height: 400)
    driver.presentationConfirmation = (
        WindowWriteConfirmation(now: 100),
        .collapsed,
        .slideOffscreen,
        hiddenLeft,
        ReplayDisplays.primary.frame,
        .left
    )
    expect(driver.observePresentation(frame: clampedLeft, surfaceFrame: clampedLeft, minimized: false, alpha: 1.0,
                                      now: 100.5, generation: driver.generation) == .waiting
           && driver.observePresentation(frame: clampedLeft, surfaceFrame: clampedLeft, minimized: false, alpha: 0.0,
                                         now: 100.6, generation: driver.generation) == .confirmed
           && driver.observePresentation(frame: hiddenLeft, surfaceFrame: hiddenLeft, minimized: false, alpha: 1.0,
                                         now: 100.7, generation: driver.generation) == .confirmed,
           "ConfirmationDriver requires real alpha == 0 on clamped lips while still confirming zero-overlap parks at alpha == 1")

    // 4b. Idle visibility-debt deadlock recovery (events #5-#28 regression):
    // A timed-out minimize release must not permanently brick capture once the window is confirmed visible.
    resetWorld()
    ReplayDisplays.displays = [ReplayDisplays.primary]
    w.clock.time = 200
    w.control.minimized = nil // Simulate AX -25204 timeout during minimize-release readback
    w.control.currentFrame = CGRect(x: 200, y: 120, width: 500, height: 400)
    w.surface.observedAlpha = 1.0
    let stuck = makeSession("com.example.SlowApp", edge: .left, expanded: false)
    stuck.phase = .idle
    stuck.usingSharedMinimize = true
    stuck.unconfirmedOwnedMinimize = true
    stuck.restoreFrame = CGRect(x: 200, y: 120, width: 500, height: 400)
    stuck.rescueVisibleFrame = stuck.restoreFrame
    stuck.rescueDisplayFrame = ReplayDisplays.primary.frame
    _ = w.rescue.persist(session: stuck)
    let ownRescue = stuck.savedRescue
    let otherRescues = w.journal.dossiers.filter { $0 != ownRescue }
    stuck.pendingMinimizeRelease = WindowWriteConfirmation(now: 200)
    w.clock.time = 202.0
    expect(stuck.reconcilePendingWindowWrites() && stuck.awaitingWindowControl && stuck.usingSharedMinimize,
           "AX timeout during minimize-release confirmation marks control unavailable instead of silently abandoning ownership")
    // Simulate discovery rebinding while the window is still minimized: must NOT clear rescue yet.
    w.control.minimized = true
    stuck.rebindWindow(appElement: w.element, windowElement: w.element)
    expect(!stuck.reconcileIdleVisibilityDebt() && stuck.usingSharedMinimize
           && ownRescue != nil && w.journal.dossiers.contains { $0 == ownRescue },
           "idle visibility reconciliation preserves minimize ownership and rescue dossier while window is still minimized")
    let inverseCount = w.control.writes.count, priorFrameWrites = w.control.frameWrites
    stuck.handleMinimizeNotification(.miniaturized, element: w.element)
    expect(stuck.isIdle && stuck.usingSharedMinimize && w.control.writes.count == inverseCount
           && w.control.frameWrites == priorFrameWrites && !w.journal.dossiers.isEmpty,
           "a delayed minimize cannot restart inverse writes or clear an idle release dossier")
    // Now window is visibly back on desktop: reconciliation clears stale ownership & rescue and unlocks recapture!
    w.control.minimized = false
    expect(stuck.reconcileIdleVisibilityDebt()
           && !stuck.usingSharedMinimize
           && !stuck.unconfirmedOwnedMinimize
           && !stuck.ownsWindowPresentation
           && w.journal.dossiers == otherRescues
           && stuck.isEligibleForCapture,
           "idle visibility reconciliation clears stale minimize ownership and rescue once visible, unlocking recapture")

    // 5. Deferred watchFocusedWindow prevents synchronous main-thread AXProcessLanes self-starvation
    resetWorld()
    let shortcutPID: pid_t = 2_000_011
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let lanes = AXProcessLanes { _, timeout in
        if !Thread.isMainThread, timeout == 0.5 {
            entered.signal()
            _ = release.wait(timeout: .now() + 0.5)
            return .cannotComplete
        }
        return .success
    }
    let livePort = LiveWindowControlPort(lanes: lanes)
    let shortcutServices = PlatformServices(control: livePort, surface: w.surface, spaces: w.spaces, clock: w.clock)
    let shortcutInventory = WindowInventoryService(services: shortcutServices, environmentGate: w.gate, settings: .shared)
    shortcutInventory.start()
    let stubApp = ReplayApplication(pid: shortcutPID, bundleID: "com.example.ShortcutApp", launchedAt: Date(timeIntervalSince1970: 500))
    let stubAppElement = AXUIElementCreateApplication(shortcutPID)
    let animating = StashSession(application: stubApp, appElement: stubAppElement,
        windowElement: stubAppElement, windowID: 42, bundleID: stubApp.bundleIdentifier!,
        services: shortcutServices, environmentGate: w.gate, interactsWithWorkspace: false)
    shortcutInventory.sessions = [animating]
    shortcutInventory.attach(animating)
    animating.busy = true
    shortcutInventory.watchFocusedWindow(app: stubApp, appElement: stubAppElement)
    // Immediately on the SAME main-thread turn, main-thread interactive AX access must NOT be starved by observer registration.
    let immediateAccessOK = lanes.access(stubAppElement, priority: .interactive, unavailable: false) { true }
    expect(immediateAccessOK,
           "deferring observer registration in watchFocusedWindow keeps the PID lane idle for immediate shortcut capture")
    // Draining the first turn during an animation must not steal the lane.
    w.clock.drain()
    expect(shortcutInventory.deferredObserverPIDs.contains(shortcutPID)
           && lanes.access(stubAppElement, priority: .animation, unavailable: false) { true },
           "a deferred observer yields to the entire transition, not only the first turn")
    animating.busy = false
    animating.pendingMinimizeRelease = WindowWriteConfirmation(now: w.clock.uptime)
    animating.notifyChanged()
    w.clock.drain()
    shortcutInventory.scheduleScans([stubApp], afterValidation: nil)
    expect(shortcutInventory.deferredObserverPIDs.contains(shortcutPID)
           && shortcutInventory.pendingReads[shortcutPID] == nil
           && lanes.access(stubAppElement, unavailable: false) { true },
           "a pending inverse readback keeps observer and periodic discovery off this PID")
    animating.pendingMinimizeRelease = nil
    w.clock.drain()
    expect(entered.wait(timeout: .now() + 0.5) == .success,
           "completion resumes deferred observer registration on the next main turn")
    var skipped = WindowInventoryService.Readback(numbered: [(stubAppElement, 42, 500)], complete: true)
    skipped.checkBindings([(stubAppElement, 42)], work: Progress(totalUnitCount: 1), role: livePort.roleAlive)
    expect(skipped.failedRoles.isEmpty && skipped.complete && skipped.numbered.count == 1 && !skipped.stalled,
           "local lane contention is not an AX timeout and cannot invalidate a cached binding")
    let retired = WindowBinding(application: stubApp, appElement: stubAppElement, windowElement: stubAppElement,
        windowID: 43, bundleID: stubApp.bundleIdentifier!, services: shortcutServices)
    var delivered: [String] = []
    retired.onWindowMiniaturized = { _ in delivered.append("retired") }
    animating.binding.onWindowMiniaturized = { _ in delivered.append("minimized") }
    animating.binding.onWindowDeminiaturized = { _ in delivered.append("restored") }
    for binding in [retired, animating.binding] {
        binding.enqueueNotification(kAXWindowMiniaturizedNotification, element: stubAppElement,
                                    generation: binding.windowBindingGeneration)
    }
    animating.binding.enqueueNotification(kAXWindowDeminiaturizedNotification, element: stubAppElement,
                                          generation: animating.windowBindingGeneration)
    w.clock.drain()
    retired.uninstallObserver()
    expect(delivered.isEmpty, "minimize notifications wait for a locally occupied PID rather than losing control")
    release.signal()
    let callbackDeadline = Date(timeIntervalSinceNow: 0.5)
    while delivered.isEmpty && Date() < callbackDeadline { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.001)) }
    expect(delivered == ["restored"] && !livePort.hasPendingAXWork(pid: shortcutPID),
           "only the latest observation per still-current binding runs after the lane drains")
    shortcutInventory.stopObservingAppFocus()

    var observed = 0
    let stalled = LiveWindowControlPort(lanes: AXProcessLanes { _, _ in
        observed += 1
        return .cannotComplete
    })
    var failed = WindowInventoryService.Readback(numbered: [(stubAppElement, 42, 500)], complete: true)
    failed.checkBindings([(stubAppElement, 42), (stubAppElement, 43)], work: Progress(totalUnitCount: 1),
                         role: stalled.roleAlive)
    expect(failed.failedRoles.first?.1 == .cannotComplete && !failed.complete && failed.numbered.isEmpty
           && failed.stalled && observed == 1,
           "the first transport timeout ends this PID's liveness sweep and cannot validate its own cached number")
    expect(stalled.dockHit(in: stubAppElement, point: .zero, classify: { _, _ in (nil, nil) }) == nil
           && observed == 2, "Dock hit testing requires a configured lane before any native hit or metadata read")
    var scanTimeouts: [Float] = []
    let scans = LiveWindowControlPort(lanes: AXProcessLanes { _, timeout in
        scanTimeouts.append(timeout)
        return .cannotComplete
    })
    _ = scans.windowsForCapture(of: stubAppElement)
    _ = scans.windowsResult(of: stubAppElement)
    expect(scanTimeouts == [0.35, 0.5], "a capture must not inherit the longer discovery timeout")
    let token = AXNotificationRegistration(pid: shortcutPID, element: stubAppElement,
        names: [kAXMovedNotification, kAXResizedNotification, kAXUIElementDestroyedNotification]) { _, _, _ in }
    var additions = 0
    let partial = token.registerNames { _ in additions += 1; return additions == 1 ? .success : .cannotComplete }
    expect(partial == .cannotComplete && additions == 2,
           "a partial observer cannot become permanent or repeat a timed-out registration")
    expect(token.registerNames { $0 == kAXMovedNotification ? .notificationUnsupported : .success } == .success,
           "unsupported optional notifications do not block a valid observer")
    var focusAttempts = 0, raises = 0
    StashAX.requestFocus(stubAppElement, write: { _, _, _ in focusAttempts += 1; return .cannotComplete },
                         raiseWindow: { _ in raises += 1; return true })
    expect(focusAttempts == 1 && raises == 0, "a stalled AXMain must not cascade into AXFocused and AXRaise")
    StashAX.requestFocus(stubAppElement, write: { _, _, _ in focusAttempts += 1; return .attributeUnsupported },
                         raiseWindow: { _ in raises += 1; return true })
    expect(focusAttempts == 3 && raises == 1, "a missing focus attribute still permits the next supported action")
    expect(StashAX.element(kCFBooleanTrue) == nil, "non-element focus and parent results must not be force-cast")

    // A move across displays can require both a first size and one clamp
    // correction. No later operation in the transaction follows a timeout.
    let target = ReplayDisplays.initialFrame.offsetBy(dx: -1650, dy: -879)
    let order = ["read", "move", "size", "move", "read", "size", "move"]
    for failureAt in 0...order.count {
        var calls: [String] = []
        func invoke(_ kind: String) -> AXError {
            calls.append(kind)
            return calls.count - 1 == failureAt ? .cannotComplete : .success
        }
        let result = StashAX.applyOrderedFrame(target, read: {
            if invoke("read") == .cannotComplete { return .failure(.cannotComplete) }
            return .value(calls.count == 1 ? ReplayDisplays.initialFrame : target.insetBy(dx: 16, dy: 0))
        }, move: { invoke("move") }, resize: { invoke("size") })
        expect(calls == Array(order.prefix(failureAt + 1)), "a stalled cross-display frame transaction stops at the first timeout")
        if failureAt == order.count { expect(result.sized && result.moved, "a healthy crossing still corrects an initial size clamp") }
    }
    let fixedSize = StashAX.applyOrderedFrame(target, read: { .value(target) },
        move: { .success }, resize: { .attributeUnsupported })
    expect(fixedSize.sized && fixedSize.moved, "a fixed-size window still accepts movement with unchanged size")

    do {
        let app = ReplayApplication(pid: w.surface.pid, bundleID: "fixture.revalidation")
        let element = AXUIElementCreateApplication(app.processIdentifier)
        w.control.focusedOverride = stubAppElement
        let crossPID = WindowInventoryService.readWindows(control: w.control, appElement: element,
                                                          known: [], trackedNumbers: nil)
        w.control.focusedOverride = nil
        expect(crossPID.focused == nil && !crossPID.complete && crossPID.numbered.count == 1
               && crossPID.numbered.first?.0 === element,
               "a foreign focus handle cannot add a sibling or authorize all-stashed activation")
        var roleReads = 0
        w.control.enumeratedWindows = (0..<8).map { _ in AXUIElementCreateApplication(app.processIdentifier) }
        w.control.onSubroleRead = {
            roleReads += 1
            return .failure(roleReads == 1 ? .attributeUnsupported : .cannotComplete)
        }
        let interrupted = WindowInventoryService.readWindows(control: w.control, appElement: element,
                                                              known: [], trackedNumbers: nil, discoveryPriority: true)
        w.control.enumeratedWindows = nil
        w.control.onSubroleRead = nil
        expect(interrupted.stalled && !interrupted.complete && roleReads == 2,
               "an unsupported subrole skips one window, a timeout stops the rest of this process's scan")
        let session = StashSession(application: app, appElement: element, windowElement: element, windowID: 42,
            bundleID: app.bundleIdentifier!, services: w.services, environmentGate: w.gate, interactsWithWorkspace: false)
        session.markTemporary()
        session.binding.awaitingWindowControl = true
        session.binding.processLaunchDate = nil
        let replacement = ReplayApplication(pid: app.processIdentifier, bundleID: app.bundleIdentifier!,
                                             launchedAt: Date(timeIntervalSince1970: 55))
        expect(!session.binding.matchesProcessLifetime(replacement) && session.processLaunchDate == nil
               && session.binding.matchesProcessLifetime(app) && session.processLaunchDate == app.launchDate,
               "an initially unavailable launch time may be learned only from the original running application")
        let inventory = WindowInventoryService(services: w.services, environmentGate: w.gate)
        inventory.start()
        inventory.sessions = [session]
        func check(_ candidate: AXUIElement) {
            let read = WindowInventoryService.Readback(numbered: [(candidate, 42, 500)], complete: true, status: .success)
            _ = inventory.reconcile(read, app: app, bundleID: session.bundleID, appElement: element)
        }
        check(stubAppElement)
        expect(session.awaitingWindowControl, "a different PID cannot take over an exact numbered binding")
        w.control.windowNumber = 43
        check(element)
        expect(session.awaitingWindowControl, "a stale number cannot rebind a changed AX reference")
        w.control.windowNumber = 42
        check(element)
        expect(!session.awaitingWindowControl, "a fresh exact read and server ownership restore window control")
        inventory.stopObservingAppFocus()
    }

    // 6. Multi-PID registerNotifications groups by PID instead of sharing batch.first?.pid
    let pidA: pid_t = 2_000_012, pidB: pid_t = 2_000_013
    let elA = AXUIElementCreateApplication(pidA), elB = AXUIElementCreateApplication(pidB)
    let enteredA = DispatchSemaphore(value: 0), releaseA = DispatchSemaphore(value: 0)
    let enteredB = DispatchSemaphore(value: 0)
    let multiLanes = AXProcessLanes { element, timeout in
        if !Thread.isMainThread, timeout == 0.5 {
            if element === elA { enteredA.signal(); _ = releaseA.wait(timeout: .now() + 0.5) }
            if element === elB { enteredB.signal() }
        }
        return .cannotComplete
    }
    let multiPort = LiveWindowControlPort(lanes: multiLanes)
    let regA = AXNotificationRegistration(pid: pidA, element: elA, names: [kAXMovedNotification]) { _, _, _ in }
    let regB = AXNotificationRegistration(pid: pidB, element: elB, names: [kAXMovedNotification]) { _, _, _ in }
    multiPort.registerNotifications([regA, regB])
    expect(enteredA.wait(timeout: .now() + 0.5) == .success && enteredB.wait(timeout: .now() + 0.5) == .success,
           "multi-PID registerNotifications dispatches each PID onto its own lane independently")
    releaseA.signal()
    regA.invalidate()
    regB.invalidate()

    // 7. Failure Diagnostics Labs feature lifecycle and Markdown report rendering
    resetWorld()
    let settings = SettingsRepository.shared
    let diagEngine = StashEngine(services: w.services, environmentGate: w.gate, settings: settings)
    let host = diagEngine.featureHost
    let diagParent = "labs.diagnostics"
    let failureChild = FeatureCatalog.failureDiagnostics.id
    let savedLabs = settings.document.enabledLabs
    defer {
        host.shutdown()
        settings.update { $0.enabledLabs = savedLabs }
    }
    settings.update {
        $0.enabledLabs[diagParent] = true
        $0.enabledLabs[failureChild] = true
        $0.enabledLabs[FeatureCatalog.menuBarCenter.id] = false
    }
    host.reconcile(desired: settings.document.enabledLabs)
    let exportTitle = L10n.text("diagnostics.failure.export")
    expect(host.menuBarItems().contains { $0.title == exportTitle }
           && host.settingsView(for: failureChild, context: .init(settings: settings)) != nil,
           "enabling Labs Diagnostics exposes Failure Diagnostics menu export and settings controls")
    let md = FailureDiagnosticsController.shared.renderReportMarkdown()
    expect(md.contains("# EdgeStash Failure Diagnostic Report") && md.contains("## Environment & Health"),
           "FailureDiagnosticsController renders a structured Markdown diagnostic report")
    settings.update { $0.enabledLabs[diagParent] = false }
    host.reconcile(desired: settings.document.enabledLabs)
    expect(!host.menuBarItems().contains { $0.title == exportTitle }
           && host.settingsView(for: failureChild, context: .init(settings: settings)) == nil,
           "disabling Labs Diagnostics removes Failure Diagnostics menu and settings controls")
}
