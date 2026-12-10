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
    func registerNotifications(_ requests: [AXNotificationRegistration])
    func windowID(of element: AXUIElement) -> UInt32?
    func raise(_ element: AXUIElement) -> Bool
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]>
    func roleAlive(_ element: AXUIElement) -> AXError
    func focusedWindow(of element: AXUIElement) -> AXUIElement?
    func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> Bool
}

extension WindowControlPort {
    func focusedTopLevelRole(in app: AXUIElement) -> String? { nil }
    func attachedSheet(on window: AXUIElement) -> Bool? { nil }
    func registerNotifications(_ requests: [AXNotificationRegistration]) {}
    func readMetadata(_ element: AXUIElement, attribute: String) -> String? { nil }
}

struct LiveWindowControlPort: WindowControlPort {
    private let lanes: AXProcessLanes
    init(lanes: AXProcessLanes = AXProcessLanes()) { self.lanes = lanes }
    func registerNotifications(_ requests: [AXNotificationRegistration]) {
        let batch = requests.filter { $0.begin() }
        guard let pid = batch.first?.pid else { return }
        if !lanes.enqueue(pid: pid, priority: .discovery, {
            for request in batch {
                let observer = lanes.access(request.element, priority: .discovery, unavailable: nil as AXObserver?) {
                    request.prepare()
                }
                DispatchQueue.main.async { request.finish(observer) }
            }
        }) {
            // A busy lane is retried by the next scan, never behind interactive work.
            batch.forEach { $0.finish(nil) }
        }
    }
    func frame(of element: AXUIElement) -> CGRect? {
        lanes.access(element, unavailable: nil) { StashAX.frame(of: element) }
    }
    func frameResult(of element: AXUIElement) -> StashAXRead<CGRect> {
        lanes.access(element, priority: .discovery, unavailable: .failure(.cannotComplete)) { StashAX.frameResult(of: element) }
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
        lanes.access(element, unavailable: .cannotComplete) { StashAX.setPositionStatus(element, origin) }
    }
    func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.setSize(element, size) }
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
        lanes.access(element, unavailable: nil) { StashAX.windowID(of: element) }
    }
    func raise(_ element: AXUIElement) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.raise(element) }
    }
    func windowsResult(of element: AXUIElement) -> StashAXRead<[AXUIElement]> {
        lanes.access(element, priority: .discovery, unavailable: .failure(.cannotComplete)) { StashAX.windowsResult(of: element) }
    }
    func roleAlive(_ element: AXUIElement) -> AXError {
        lanes.access(element, priority: .discovery, unavailable: .cannotComplete) { StashAX.roleAlive(element) }
    }
    func focusedTopLevelRole(in app: AXUIElement) -> String? {
        lanes.access(app, priority: .discovery, unavailable: nil) {
            func element(_ value: CFTypeRef?) -> AXUIElement? {
                guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                return (value as! AXUIElement)
            }
            guard let focused = element(StashAX.copy(app, kAXFocusedUIElementAttribute as String)) else { return nil }
            return lanes.access(focused, priority: .discovery, unavailable: nil) {
                guard let top = element(StashAX.copy(focused, kAXTopLevelUIElementAttribute as String)) else { return nil }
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
        lanes.access(element, priority: .discovery, unavailable: nil) { StashAX.string(element, kAXSubroleAttribute as String) }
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
    func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> Bool {
        lanes.access(element, unavailable: false) { StashAX.setBool(element, attribute, flag) }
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
