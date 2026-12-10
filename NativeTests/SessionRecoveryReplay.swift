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
    func drain() {
        let ready = pending
        pending = []
        ready.forEach { $0() }
    }
}

final class FakeWindowControl: WindowControlPort {
    var minimized: Bool? = false
    var currentFrame = ReplayDisplays.initialFrame
    var writes: [Bool] = []
    var frameWrites = 0
    var syncDeminimize = true
    var blockFrameWrites = false
    var frameTimeoutAfterCommit = false
    var rejectFrameWrites = false
    var clampMenuBarOffset: CGFloat = 0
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
        if !blockFrameWrites { currentFrame = value.offsetBy(dx: 0, dy: clampMenuBarOffset) }
        return !frameTimeoutAfterCommit
    }
    func applyFrame(_ element: AXUIElement, _ value: CGRect) -> (sized: Bool, moved: Bool) {
        let applied = setFrame(element, value); return (applied, applied)
    }
    func frame(of element: AXUIElement) -> CGRect? { currentFrame }
    func frameResult(of element: AXUIElement) -> StashAXRead<CGRect> { .value(currentFrame) }
    func boolResult(_ element: AXUIElement, _ name: String) -> StashAXRead<Bool> {
        isMinimized(element).map { .value($0) } ?? .failure(.noValue)
    }
    func setPositionStatus(_ element: AXUIElement, _ origin: CGPoint) -> AXError {
        setFrame(element, CGRect(origin: origin, size: currentFrame.size)) ? .success : .cannotComplete
    }
    func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool { setFrame(element, CGRect(origin: currentFrame.origin, size: size)) }
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]> { enumerationReads += 1; return .value([element]) }
    func roleAlive(_ element: AXUIElement) -> AXError { .success }
    var focusedOverride: AXUIElement?
    var standardWindow = true
    var fullScreen = false
    var enumerationReads = 0
    var onFocusRead: ((AXUIElement) -> Void)?
    func focusedWindow(of element: AXUIElement) -> AXUIElement? { onFocusRead?(element); return focusedOverride ?? element }
    func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> Bool { true }
    func raise(_ element: AXUIElement) -> Bool { true }
    func isFullScreen(_ element: AXUIElement) -> Bool? { fullScreen }
    func isStandardWindow(_ element: AXUIElement) -> Bool { standardWindow }
    func subrole(of element: AXUIElement) -> String? { kAXStandardWindowSubrole }
}

final class FakeWindowSurface: WindowSurfacePort {
    var observedAlpha: Float = 1
    var pid: pid_t = 2_000_000
    var windowID: UInt32 = 42
    func allWindows() -> [StashRecoverySurface]? { [.init(windowID: windowID, pid: pid, alpha: observedAlpha)] }
    func recoverySnapshot() -> [StashRecoverySurface]? { allWindows() }
    var hits: [WindowSurfaceHit] = []
    func onScreenWindows() -> [WindowSurfaceHit]? { hits }
    func invalidateRecoverySnapshot() {}
    func setAlpha(windowID: UInt32, alpha: Float) -> Bool { self.windowID == windowID }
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
    static var mouseLocation: CGPoint { .zero }
}
final class ReplayWorkspace {
    static let shared = ReplayWorkspace()
    let frontmostApplication: NSRunningApplication? = nil
    let accessibilityDisplayShouldReduceMotion = false
}
enum ReplayDiagnostics {
    static let isEnabled = true
    static var inspect: (([String: Any]) -> Void)?
    static func record(_ event: String, _ fields: [String: Any]) {
        ReplayWorld.shared.events.append(event)
        inspect?(fields)
    }
}

// Headless leaf views accept the same presentation calls without creating an NSPanel.
final class ReplayMarker {
    var onHoverEntered: (() -> Void)?
    var onHoverExited: (() -> Void)?
    var onClicked: (() -> Void)?
    var hasPointerInside: Bool { false }
    private var fade = StashMarkerWindow.FadeState()
    var finishDismissal: (() -> Void)?
    private(set) var isVisible = false
    func present(kind: StashOverlayKind, edge: DisplayEdge, color: NSColor, material: StashMaterial,
                 frame: CGRect, title: String, enabled: Bool, disabledExplanation: String, reduceMotion: Bool) { fade.present(); isVisible = true }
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
        StashRescue(services: services, records: { self.dossiers }, remove: { pid, id in
            self.dossiers.removeAll { $0.subject.processID == pid && $0.subject.windowNumber == id }
        }, save: { record in
            self.saves += 1
            guard self.saveHook?() != false else { return false }
            if let i = self.dossiers.firstIndex(where: { $0.subject.processID == record.subject.processID &&
                                                         $0.subject.windowNumber == record.subject.windowNumber }) {
                self.dossiers[i] = record
            } else {
                self.dossiers.append(record)
            }
            return true
        })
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
        if session.presentation == .systemMinimize { engine.seam.onFeatureTarget?(session.mergeID) }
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
        for priority: AXProcessLanes.Priority in [.interactive, .discovery] {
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
            let expected: Float = priority == .interactive ? 0.15 : 0.5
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
        expect(spaces.preparations == 1 && spaces.confirmations == 3,
               "replay retains all Space preparation and commit gates")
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

        let expired = pendingRecovery(outer: true, blockFrame: true)
        expect(expired.expand(fromDock: true), "outer recovery also queues the named reveal")
        clock.time = 101.5
        expect(expired.reconcileScreenSetPresentation() == .failed && !expired.busy
               && expired.pendingPresentation == nil, "persistent unparked frame mismatch expires and clears the busy gate")
        clock.drain()
        expect(expired.phase == .collapsed && !expired.desiredPresentationIsExpanded,
               "failed confirmation cannot replay an unverified transition")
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
            session.shutdown(event: .appDisabled, desktop: { RescueDesktop([ReplayDisplays.external]) })
            expect(control.writes == [true, false] && !saved.isEmpty && world.journal.dossiers == saved,
                   "cancelling an unconfirmed minimize reverses it once and retains the rescue dossier")
            clock.time += 1.499
            _ = session.reconcilePendingWindowWrites()
            expect(world.journal.dossiers == saved, "an immediate inverse acknowledgement cannot clear recovery debt")
            clock.time += 0.002
            _ = session.reconcilePendingWindowWrites()
            expect(!session.hasPendingWriteConfirmation && world.journal.dossiers.isEmpty,
                   "settled minimize release clears the verified visible rescue")
        }
        do {
            control.minimized = false
            control.currentFrame = ReplayDisplays.initialFrame
            control.blockFrameWrites = true
            surface.observedAlpha = 1
            let session = makeSession(edge: .right)
            // A nonzero visible lip still depends on opacity readback. A fully
            // off-screen frame, covered above, does not.
            control.currentFrame.origin.x = ReplayDisplays.external.frame.maxX - 3
            expect(session.reconcileScreenSetPresentation() == .waitingForControl && session.busy,
                   "a parked window with visible overlap cannot confirm while alpha is one")
            surface.observedAlpha = 0
            expect(session.reconcileScreenSetPresentation() == .succeeded && !session.busy,
                   "zero alpha confirms the collapsed frame before the bounded deadline")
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
            control.currentFrame.origin.x = ReplayDisplays.external.frame.maxX - 3
            control.minimized = false
            control.blockFrameWrites = true
            for alpha: Float in [1, 0] {
                surface.observedAlpha = alpha
                let parked = makeSession("fixture.park", edge: .right, expanded: true)
                parked.animator.delays = true
                _ = parked.collapse()
                // The isolated fallback must not enumerate physical displays.
                world.gate.state.isReconfiguringDisplays = true
                parked.animator.pending?()
                parked.animator.pending = nil
                world.gate.state.isReconfiguringDisplays = false
                expect(parked.isCollapsed == (alpha == 0),
                       "normal outer parking commits a clamped lip only after observing zero opacity")
            }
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
        report()
        if !failures.isEmpty { exit(1) }
    }
}
