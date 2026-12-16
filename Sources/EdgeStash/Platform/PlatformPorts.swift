import AppKit
import ApplicationServices
import EdgeStashLogic

protocol ClockPort {
    var uptime: TimeInterval { get }
    var now: Date { get }
    @discardableResult func scheduleMain(after: TimeInterval, _ work: @escaping () -> Void) -> AnyObject
    func asyncMain(_ work: @escaping () -> Void)
}

struct LiveClock: ClockPort {
    var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var now: Date { Date() }
    func scheduleMain(after delay: TimeInterval, _ work: @escaping () -> Void) -> AnyObject {
        let item = DispatchWorkItem(block: work)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }
    func asyncMain(_ work: @escaping () -> Void) { DispatchQueue.main.async(execute: work) }
}

protocol WindowControlPort {
    func frame(of element: AXUIElement) -> CGRect?
    func frameResult(of element: AXUIElement) -> StashAXRead<CGRect>
    func applyFrame(_ element: AXUIElement, _ frame: CGRect) -> (sized: Bool, moved: Bool)
    func setFrame(_ element: AXUIElement, _ frame: CGRect) -> Bool
    func setPositionStatus(_ element: AXUIElement, _ origin: CGPoint) -> AXError
    func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool
    func isMinimized(_ element: AXUIElement) -> Bool?
    func boolResult(_ element: AXUIElement, _ attribute: String) -> StashAXRead<Bool>
    func canSetMinimized(_ element: AXUIElement) -> Bool
    func requestMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool
    func setMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool
    func isFullScreen(_ element: AXUIElement) -> Bool?
    func isStandardWindow(_ element: AXUIElement) -> Bool
    func subrole(of element: AXUIElement) -> String?
    func focusedTopLevelRole(in app: AXUIElement) -> String?
    func attachedSheet(on window: AXUIElement) -> Bool?
    func readMetadata(_ element: AXUIElement, attribute: String) -> String?
    func registerNotifications(_ requests: [AXNotificationRegistration], whileIdle: @escaping () -> Bool)
    func windowID(of element: AXUIElement) -> UInt32?
    func requestFocus(_ element: AXUIElement)
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]>
    func windowsForCapture(of element: AXUIElement) -> StashAXRead<[AXUIElement]>
    func hasPendingAXWork(pid: pid_t) -> Bool
    func deferWhileAXBusy(pid: pid_t, owner: AnyObject, _ work: @escaping () -> Void) -> Bool
    /// No observation (the lane was busy) is distinct from a failed AX read.
    func roleAlive(_ element: AXUIElement) -> AXError?
    func focusedWindow(of element: AXUIElement) -> AXUIElement?
    func focusedWindowForDiscovery(of element: AXUIElement) -> AXUIElement?
    func windowIDResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<UInt32>
    func subroleResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<String>
    func frameResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<CGRect>
    func dockHit(in app: AXUIElement, point: CGPoint, classify: (String?, String?) -> StashDock.Hit?) -> StashDock.Hit?
}

extension WindowControlPort {
    func focusedTopLevelRole(in app: AXUIElement) -> String? { nil }
    func attachedSheet(on window: AXUIElement) -> Bool? { nil }
    func registerNotifications(_ requests: [AXNotificationRegistration], whileIdle: @escaping () -> Bool) {}
    func readMetadata(_ element: AXUIElement, attribute: String) -> String? { nil }
    func windowsForCapture(of element: AXUIElement) -> StashAXRead<[AXUIElement]> { windowsResult(of: element) }
    func hasPendingAXWork(pid: pid_t) -> Bool { false }
    func deferWhileAXBusy(pid: pid_t, owner: AnyObject, _ work: @escaping () -> Void) -> Bool { false }
    func focusedWindowForDiscovery(of element: AXUIElement) -> AXUIElement? { focusedWindow(of: element) }
    func windowIDResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<UInt32> {
        windowID(of: element).map { .value($0) } ?? .failure(.noValue)
    }
    func subroleResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<String> {
        subrole(of: element).map { .value($0) } ?? .failure(.noValue)
    }
    func frameResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<CGRect> {
        frameResult(of: element)
    }
    func dockHit(in app: AXUIElement, point: CGPoint, classify: (String?, String?) -> StashDock.Hit?) -> StashDock.Hit? { nil }
}

struct LiveWindowControlPort: WindowControlPort {
    private let lanes: AXProcessLanes
    init(lanes: AXProcessLanes = AXProcessLanes()) {
        self.lanes = lanes
        if lanes.onIdleOnlyRejected == nil {
            lanes.onIdleOnlyRejected = { pid in
                let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                StashDiagnostics.recordFailure(
                    category: .axLaneBusy,
                    event: "ax.lane-busy",
                    reason: "mainThreadRejectedWhileLaneBusy",
                    appBundleID: bundleID,
                    details: ["pid": "\(pid)"],
                    throttleKey: "ax.lane-busy:\(pid)"
                )
            }
        }
    }
    func registerNotifications(_ requests: [AXNotificationRegistration], whileIdle: @escaping () -> Bool = { true }) {
        let batch = requests.filter { $0.begin() }
        for group in Dictionary(grouping: batch, by: \.pid).values {
            registerNext(group[...], whileIdle: whileIdle)
        }
    }

    private func registerNext(_ group: ArraySlice<AXNotificationRegistration>, whileIdle: @escaping () -> Bool) {
        guard let request = group.first else { return }
        let submitted = whileIdle() && lanes.enqueue(pid: request.pid, priority: .discovery, onMain: { result in
            request.finish(result.observer)
            // A stalled app must not consume another timeout for each of its windows.
            if result.timedOut {
                group.dropFirst().forEach { $0.finish(nil) }
            } else {
                registerNext(group.dropFirst(), whileIdle: whileIdle)
            }
        }) {
            lanes.access(request.element, priority: .discovery, unavailable: AXNotificationRegistration.Preparation(),
                         configurationFailure: { .init(timedOut: $0 == .cannotComplete) }) { request.prepare() }
        }
        if !submitted { group.forEach { $0.finish(nil) } }
    }
    func frame(of element: AXUIElement) -> CGRect? {
        lanes.access(element, unavailable: nil) { StashAX.frame(of: element) }
    }
    func frameResult(of element: AXUIElement) -> StashAXRead<CGRect> {
        frameResult(of: element, priority: .discovery)
    }
    func applyFrame(_ element: AXUIElement, _ frame: CGRect) -> (sized: Bool, moved: Bool) {
        lanes.access(element, unavailable: (false, false)) {
            StashAX.applyFrame(element, frame) { app in
                lanes.access(app, unavailable: false) { true }
            }
        }
    }
    func setFrame(_ element: AXUIElement, _ frame: CGRect) -> Bool {
        let result = applyFrame(element, frame)
        return result.sized && result.moved
    }
    func setPositionStatus(_ element: AXUIElement, _ origin: CGPoint) -> AXError {
        lanes.access(element, priority: .animation, unavailable: .cannotComplete) { StashAX.setPositionStatus(element, origin) }
    }
    func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        lanes.access(element, priority: .animation, unavailable: false) { StashAX.setSize(element, size) }
    }
    func isMinimized(_ element: AXUIElement) -> Bool? {
        lanes.access(element, unavailable: nil) { StashAX.isMinimized(element) }
    }
    func boolResult(_ element: AXUIElement, _ attribute: String) -> StashAXRead<Bool> {
        lanes.access(element, priority: .discovery, unavailable: .failure(.cannotComplete)) { StashAX.boolResult(element, attribute) }
    }
    func canSetMinimized(_ element: AXUIElement) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.canSetMinimized(element) }
    }
    func requestMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.requestMinimized(element, minimized) }
    }
    func setMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.setMinimized(element, minimized) }
    }
    func isFullScreen(_ element: AXUIElement) -> Bool? {
        lanes.access(element, unavailable: nil) { StashAX.isFullScreen(element) }
    }
    func isStandardWindow(_ element: AXUIElement) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.isStandardWindow(element) }
    }
    func windowID(of element: AXUIElement) -> UInt32? {
        windowIDResult(of: element, priority: .interactive).value
    }
    func requestFocus(_ element: AXUIElement) {
        lanes.access(element, unavailable: ()) { StashAX.requestFocus(element) }
    }
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]> {
        lanes.access(element, priority: .discovery, unavailable: .failure(.cannotComplete)) { StashAX.windowsResult(of: element) }
    }
    func windowsForCapture(of element: AXUIElement) -> StashAXRead<[AXUIElement]> {
        lanes.access(element, unavailable: .failure(.cannotComplete)) { StashAX.windowsResult(of: element) }
    }
    func hasPendingAXWork(pid: pid_t) -> Bool { lanes.hasPendingWork(pid: pid) }
    func deferWhileAXBusy(pid: pid_t, owner: AnyObject, _ work: @escaping () -> Void) -> Bool {
        lanes.deferIfBusy(pid: pid, owner: owner, work)
    }
    func roleAlive(_ element: AXUIElement) -> AXError? {
        lanes.access(element, priority: .discovery, unavailable: nil,
                     configurationFailure: { $0 }) { StashAX.roleAlive(element) }
    }
    func focusedTopLevelRole(in app: AXUIElement) -> String? {
        lanes.access(app, priority: .discovery, unavailable: nil) {
            guard let focused = StashAX.element(StashAX.copy(app, kAXFocusedUIElementAttribute as String)) else { return nil }
            return lanes.access(focused, priority: .discovery, unavailable: nil) {
                guard let top = StashAX.element(StashAX.copy(focused, kAXTopLevelUIElementAttribute as String)) else { return nil }
                return lanes.access(top, priority: .discovery, unavailable: nil) {
                    StashAX.string(top, kAXRoleAttribute as String)
                }
            }
        }
    }
    func attachedSheet(on window: AXUIElement) -> Bool? {
        lanes.access(window, priority: .discovery, unavailable: nil) {
            var raw: CFArray?
            let deadline = ProcessInfo.processInfo.systemUptime + 0.15
            guard AXUIElementCopyAttributeValues(window, kAXChildrenAttribute as CFString, 0, 25, &raw) == .success,
                  let children = raw as? [AXUIElement] else { return nil }
            return Self.attachedSheet(in: children) { child in
                guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
                return lanes.access(child, priority: .interactive, unavailable: nil) {
                    var value: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &value) == .success else { return nil }
                    return value as? String
                }
            }
        }
    }

    static func attachedSheet(in children: [AXUIElement], role: (AXUIElement) -> String?) -> Bool? {
        guard children.count <= 24 else { return nil }
        for child in children {
            guard let role = role(child) else { return nil }
            if role == kAXSheetRole as String { return true }
        }
        return false
    }

    func subrole(of element: AXUIElement) -> String? {
        subroleResult(of: element, priority: .discovery).value
    }
    func readMetadata(_ element: AXUIElement, attribute: String) -> String? {
        guard attribute == kAXTitleAttribute as String || attribute == kAXDocumentAttribute as String else { return nil }
        return lanes.access(element, priority: .discovery, unavailable: nil) {
            guard let value = StashAX.copy(element, attribute) else { return nil }
            if let string = value as? String { return string }
            return (value as? URL)?.absoluteString
        }
    }
    func focusedWindow(of element: AXUIElement) -> AXUIElement? {
        lanes.access(element, unavailable: nil) { StashAX.focusedWindow(of: element) }
    }
    func focusedWindowForDiscovery(of element: AXUIElement) -> AXUIElement? {
        lanes.access(element, priority: .discovery, unavailable: nil) { StashAX.focusedWindow(of: element) }
    }
    func windowIDResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<UInt32> {
        lanes.access(element, priority: priority, unavailable: .failure(.cannotComplete),
                     configurationFailure: { .failure($0) }) { StashAX.windowIDResult(of: element) }
    }
    func subroleResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<String> {
        lanes.access(element, priority: priority, unavailable: .failure(.cannotComplete),
                     configurationFailure: { .failure($0) }) {
            switch StashAX.read(element, kAXSubroleAttribute as String) {
            case let .failure(status): return .failure(status)
            case let .value(value): return (value as? String).map { .value($0) } ?? .failure(.illegalArgument)
            }
        }
    }
    func frameResult(of element: AXUIElement, priority: AXProcessLanes.Priority) -> StashAXRead<CGRect> {
        lanes.access(element, priority: priority, unavailable: .failure(.cannotComplete),
                     configurationFailure: { .failure($0) }) { StashAX.frameResult(of: element) }
    }
    func dockHit(in app: AXUIElement, point: CGPoint,
                 classify: (String?, String?) -> StashDock.Hit?) -> StashDock.Hit? {
        lanes.access(app, unavailable: nil) {
            var current: AXUIElement?
            guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &current) == .success else {
                return nil
            }
            for _ in 0..<8 {
                guard let node = current else { break }
                current = nil
                // Configure each concrete handle and never follow a reference
                // to a different process returned by hit testing.
                let hit: StashDock.Hit? = lanes.access(node, unavailable: nil) {
                    let role = StashAX.read(node, kAXSubroleAttribute as String)
                    guard !StashAX.transportFailed(role.status) else { return nil }
                    let title = StashAX.read(node, kAXTitleAttribute as String)
                    guard !StashAX.transportFailed(title.status) else { return nil }
                    if let hit = classify(role.value as? String, title.value as? String) { return hit }
                    current = StashAX.parent(of: node)
                    return nil
                }
                if let hit { return hit }
            }
            return nil
        }
    }
}

protocol WindowSurfacePort {
    func allWindows() -> [StashRecoverySurface]?
    func onScreenWindows() -> [WindowSurfaceHit]?
    func recoverySnapshot() -> [StashRecoverySurface]?
    func invalidateRecoverySnapshot()
    func setAlpha(windowID: UInt32, alpha: Float) -> Bool
    func belongsToProcess(windowID: UInt32, pid: pid_t) -> Bool
    func recoverySurface(windowID: UInt32, pid: pid_t) -> StashRecoverySurface?
}

struct LiveWindowSurfacePort: WindowSurfacePort {
    func allWindows() -> [StashRecoverySurface]? {
        StashSurface.allWindows()
    }
    func onScreenWindows() -> [WindowSurfaceHit]? {
        StashSurface.onScreenWindows()
    }
    func recoverySnapshot() -> [StashRecoverySurface]? {
        StashSurface.recoverySnapshot()
    }
    func invalidateRecoverySnapshot() {
        StashSurface.invalidateRecoverySnapshot()
    }
    func setAlpha(windowID: UInt32, alpha: Float) -> Bool {
        StashSurface.setAlpha(windowID: windowID, alpha: alpha)
    }
    func belongsToProcess(windowID: UInt32, pid: pid_t) -> Bool {
        StashSurface.belongsToProcess(windowID: windowID, pid: pid)
    }
    func recoverySurface(windowID: UInt32, pid: pid_t) -> StashRecoverySurface? {
        StashSurface.recoverySurface(windowID: windowID, pid: pid)
    }
}

protocol SpaceTransportPort {
    var isAvailable: Bool { get }
    func availability(for displayID: CGDirectDisplayID) -> SeamSpaceAvailability
    func confirmsDestination(windowID: UInt32, displayID: CGDirectDisplayID, targetSpaceID: UInt64) -> Bool
    func prepareMinimizedWindow(windowID: UInt32, for displayID: CGDirectDisplayID,
                                completion: @escaping (Result<UInt64, DisplaySpacePreparationError>) -> Void)
}

extension DisplaySpaceTransport: SpaceTransportPort {}

struct PlatformServices {
    let control: WindowControlPort
    let surface: WindowSurfacePort
    let spaces: SpaceTransportPort
    let clock: ClockPort
    static let live = PlatformServices(control: LiveWindowControlPort(), surface: LiveWindowSurfacePort(),
                                       spaces: DisplaySpaceTransport.shared, clock: LiveClock())
}

struct EnvironmentGateState {
    var isApplying = false
    var isQuiet = false
    var isReconfiguringDisplays = false
    var blocksUserGeometry: Bool { isApplying || isQuiet || isReconfiguringDisplays }
}

/// Mutated by the coordinator on the main thread; shared only with its own sessions.
final class EnvironmentGate {
    var revealFocus: RevealFocusClaim?

    var state = EnvironmentGateState() {
        willSet { dispatchPrecondition(condition: .onQueue(.main)) }
    }
    var onRequestWaitForControl: ((StashSession) -> Void)?
    var onCancelRestoration: ((StashSession) -> Void)?
    var onForgetPlacement: ((UInt32, String, Bool) -> Void)?
    var onReconcileUnannouncedTopology: (() -> Bool)?

    func releaseDesktop(_ displays: @autoclosure () -> [DisplayGeometry] = DisplayCatalog.adjacencyGeometries()) -> RescueDesktop {
        RescueDesktop(state.isReconfiguringDisplays ? [] : displays())
    }
}
