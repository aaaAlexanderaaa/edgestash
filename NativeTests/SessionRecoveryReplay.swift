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
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]> { .value([element]) }
    func roleAlive(_ element: AXUIElement) -> AXError { .success }
    var onFocusRead: ((AXUIElement) -> Void)?
    func focusedWindow(of element: AXUIElement) -> AXUIElement? { onFocusRead?(element); return element }
    func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> Bool { true }
    func raise(_ element: AXUIElement) -> Bool { true }
    func isFullScreen(_ element: AXUIElement) -> Bool? { false }
    func isStandardWindow(_ element: AXUIElement) -> Bool { true }
    func subrole(of element: AXUIElement) -> String? { kAXStandardWindowSubrole }
}

final class FakeWindowSurface: WindowSurfacePort {
    var observedAlpha: Float = 1
    var pid: pid_t = 2_000_000
    var windowID: UInt32 = 42
    func allWindows() -> [StashRecoverySurface]? { [.init(windowID: windowID, pid: pid, alpha: observedAlpha)] }
    func recoverySnapshot() -> [StashRecoverySurface]? { allWindows() }
    func onScreenWindows() -> [WindowSurfaceHit]? { [] }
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
    static func record(_ event: String, _ fields: [String: Any]) { ReplayWorld.shared.events.append(event) }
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

private final class MergeReplay {
    let sessions: [StashSession]
    let engine: StashEngine
    let merged: StashMergeCoordinator
    private let strip: ReplayMergeStrip

    init(_ sessions: [StashSession]) {
        self.sessions = sessions
        // Every scenario here has at most one group. Capture the strip model,
        // and send pointer input through the same callbacks as the real rail.
        let strip = ReplayMergeStrip()
        self.strip = strip
        let world = ReplayWorld.shared
        let merged = StashMergeCoordinator(clock: world.clock, makeStrip: { strip },
            buttonPressed: { world.pressedMouseButtons != 0 }, primaryHeight: { 1080 })
        self.merged = merged
        engine = StashEngine(services: world.services, environmentGate: world.gate, mergeCoordinator: merged)
        for session in sessions {
            session.onPresentationRequested = { [weak merged] session, request in
                merged?.notePresentationRequest(session, request: request)
            }
            session.onChanged = { [weak self] _ in
                guard let self else { return }
                self.merged.reconcile(sessions: self.sessions)
            }
        }
        merged.reconcile(sessions: sessions)
    }

    func shortcut(_ bundleID: String) { engine.applyAppShortcut(bundleID, sessions: sessions) }
    func hover(_ session: StashSession) -> (() -> Void)? {
        let id = ObjectIdentifier(session)
        guard strip.model?.segments.contains(where: { $0.id == id }) == true else { return nil }
        strip.onHoverSegment?(id)
        guard let key = merged.groupSessions.first(where: { $0.value[session.mergeID] != nil })?.key,
              let ticket = merged.interactions[key]?.pending, ticket.targetID == session.mergeID else { return nil }
        let revision = session.presentationRequests.revision
        // Deliver even after cancellation to exercise the receiver's stale-ticket guard.
        return { self.merged.fireHover(ticket, key: key, session: session, revision: revision) }
    }

    func leave() { strip.onHoverSegment?(nil) }
    var highlightedID: ObjectIdentifier? { strip.model?.activeID }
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
    let app = AXUIElementCreateApplication(healthy.processIdentifier)
    inventory.onSessionDiscovered = { _ in inventory.stopObservingAppFocus(); inventory.endAllSessions(.appQuitting) }
    let read = WindowInventoryService.Readback(focused: app, numbered: [(app, 42, 200)], complete: true, status: .success)
    let result = inventory.reconcile(read, app: healthy, bundleID: "fixture.healthy", appElement: app, forTemporaryShortcut: true)
    expect(inventory.sessions.isEmpty && result.focusedSession == nil && !result.complete,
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
    let merged = StashMergeCoordinator(clock: w.clock, makeStrip: { ReplayMergeStrip() },
                                       buttonPressed: { false }, primaryHeight: { 1080 })
    let seam = SeamApproachController(inventory: inventory, input: input, merged: merged,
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
                engine.merged.reconcile(sessions: engine.sessions)
            }
            expect(first.isExpanded && second.isExpanded && !first.busy && !second.busy,
                   "both merged members stay expanded under either completion order")
            first.animator.delays = false; second.animator.delays = false
            engine.shortcut("test.app")
            expect(first.isCollapsed && second.isCollapsed, "the next application command collapses both members")
            engine.merged.tearDown()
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
        cross.merged.reconcile(sessions: cross.sessions)
        expect(crossA.isPinned && crossB.isExpanded && cross.highlightedID == ObjectIdentifier(crossA), "a pinned highlight does not turn projection into a sibling close command")
        cross.merged.tearDown()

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
        partial.merged.tearDown()

        // MARK: merged_hover live timers cannot replace newer explicit intent.
        ReplayWorld.shared.control.minimized = true
        ReplayWorld.shared.spaces.delayPreparation = true
        let hovered = makeSession(), sibling = makeSession()
        ReplayWorld.shared.pressedMouseButtons = 1
        let hoverEngine = MergeReplay([hovered, sibling])
        expect(hoverEngine.merged.seamApproachSegments.count == 2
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
        hoverEngine.merged.tearDown()

        let hoverA = outer("app.A"), explicitB = outer("app.B")
        let competing = MergeReplay([hoverA, explicitB])
        let otherDwell = competing.hover(hoverA)!
        competing.shortcut("app.B")
        ReplayWorld.shared.clock.time += 1
        otherDwell()
        expect(hoverA.isCollapsed && explicitB.isExpanded,
               "explicit input for another merged member cancels the group's earlier pending dwell")
        competing.merged.tearDown()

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
                let strip = ReplayMergeStrip()
                let coordinator = StashMergeCoordinator(clock: clock, makeStrip: { strip },
                    buttonPressed: { false }, primaryHeight: { 1080 })
                let first = outer(), second = outer()
                coordinator.reconcile(sessions: [first, second])
                defer { coordinator.tearDown() }
                strip.onHoverSegment?(ObjectIdentifier(first))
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
        runInventoryReplay(expect)
        runObserverReplay(expect)
        runEngineServiceReplay(expect)
        report()
        if !failures.isEmpty { exit(1) }
    }
}
