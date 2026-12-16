import ApplicationServices
import CoreGraphics
import EdgeStashLogic
import Foundation

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: inout CGWindowID) -> AXError

enum StashAXRead<Value> {
    case value(Value)
    case failure(AXError)
    var value: Value? { if case let .value(value) = self { return value }; return nil }
    var status: AXError { if case let .failure(error) = self { return error }; return .success }
}

enum StashAX {
    static func isOwnProcess(_ element: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success && pid == getpid()
    }

    /// Bound synchronous cross-process AX IPCs so an unresponsive target app
    /// cannot freeze EdgeStash's main thread or disable the session event tap.
    static func configureDefaultTimeout(_ seconds: Float = 0.5) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
    }

    static func setTimeout(_ element: AXUIElement, seconds: Float) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    @discardableResult
    static func raise(_ element: AXUIElement) -> Bool {
        guard !isOwnProcess(element) else { return false }
        return AXUIElementPerformAction(element, kAXRaiseAction as CFString) == .success
    }

    static func read(_ element: AXUIElement, _ attribute: String) -> StashAXRead<CFTypeRef> {
        var value: CFTypeRef?
        let start = StashDiagnostics.isEnabled ? ProcessInfo.processInfo.systemUptime : nil
        let status = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        diagnoseResult(status, element: element, operation: "read", attribute: attribute, started: start)
        guard status == .success else { return .failure(status) }
        guard let value else { return .failure(.noValue) }
        return .value(value)
    }

    static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        read(element, attribute).value
    }

    @discardableResult
    static func set(_ element: AXUIElement, _ attribute: String, value: CFTypeRef) -> Bool {
        setStatus(element, attribute, value: value) == .success
    }

    private static func setStatus(_ element: AXUIElement, _ attribute: String, value: CFTypeRef) -> AXError {
        guard !isOwnProcess(element) else { return .cannotComplete }
        let start = StashDiagnostics.isEnabled ? ProcessInfo.processInfo.systemUptime : nil
        let status = AXUIElementSetAttributeValue(element, attribute as CFString, value)
        diagnoseResult(status, element: element, operation: "write", attribute: attribute, started: start)
        return status
    }

    static func transportFailed(_ status: AXError) -> Bool {
        status == .cannotComplete || status == .apiDisabled || status == .invalidUIElement
    }

    /// Some apps support only one of the focus attributes. Unsupported is
    /// not a timeout; once transport fails, don't issue two more stalled IPCs.
    static func requestFocus(_ element: AXUIElement,
                             write: (AXUIElement, String, CFTypeRef) -> AXError = setStatus,
                             raiseWindow: (AXUIElement) -> Bool = raise) {
        guard !isOwnProcess(element) else { return }
        for attribute in [kAXMainAttribute as String, kAXFocusedAttribute as String] {
            if transportFailed(write(element, attribute, kCFBooleanTrue)) { return }
        }
        _ = raiseWindow(element)
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }

    static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        boolResult(element, attribute).value
    }

    static func boolResult(_ element: AXUIElement, _ attribute: String) -> StashAXRead<Bool> {
        switch read(element, attribute) {
        case let .failure(error): return .failure(error)
        case let .value(value):
            if let flag = value as? Bool { return .value(flag) }
            if let number = value as? NSNumber { return .value(number.boolValue) }
            return .failure(.illegalArgument)
        }
    }

    @discardableResult
    static func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) -> Bool {
        set(element, attribute, value: flag as CFBoolean)
    }

    static func isStandardWindow(_ element: AXUIElement) -> Bool {
        string(element, kAXSubroleAttribute as String) == kAXStandardWindowSubrole
    }

    static func frame(of element: AXUIElement) -> CGRect? {
        frameResult(of: element).value
    }

    static func frameResult(of element: AXUIElement) -> StashAXRead<CGRect> {
        let position = read(element, kAXPositionAttribute as String)
        guard case let .value(positionValue) = position else { return .failure(position.status) }
        let sizeRead = read(element, kAXSizeAttribute as String)
        guard case let .value(sizeValue) = sizeRead else { return .failure(sizeRead.status) }
        guard CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return .failure(.illegalArgument)
        }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else {
            return .failure(.illegalArgument)
        }
        let frame = CGRect(origin: origin, size: size)
        guard WindowRecoveryPolicy.isUsableFrame(frame) else { return .failure(.illegalArgument) }
        return .value(frame)
    }

    @discardableResult
    static func setPosition(_ element: AXUIElement, _ origin: CGPoint) -> Bool {
        setPositionStatus(element, origin) == .success
    }

    @discardableResult
    static func setPositionStatus(_ element: AXUIElement, _ origin: CGPoint) -> AXError {
        var point = origin
        guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
        return setStatus(element, kAXPositionAttribute as String, value: value)
    }

    @discardableResult
    static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        setSizeStatus(element, size) == .success
    }

    private static func setSizeStatus(_ element: AXUIElement, _ size: CGSize) -> AXError {
        var next = size
        guard let value = AXValueCreate(.cgSize, &next) else { return .failure }
        return setStatus(element, kAXSizeAttribute as String, value: value)
    }

    /// Cross-display safe frame application. Disables AXEnhancedUserInterface
    /// temporarily (Chromium/Electron animation smoothing), moves before sizing
    /// when growing or crossing displays so AppKit does not clamp to the old
    /// display, and re-aligns position after resize.
    static func applyFrame(_ element: AXUIElement, _ frame: CGRect,
                           configureApplication: (AXUIElement) -> Bool = { _ in true }) -> (sized: Bool, moved: Bool) {
        guard !isOwnProcess(element) else { return (false, false) }
        guard WindowRecoveryPolicy.isUsableFrame(frame) else { return (false, false) }
        var pid: pid_t = 0
        var enhancedApp: AXUIElement?
        if AXUIElementGetPid(element, &pid) == .success, pid > 0 {
            let app = AXUIElementCreateApplication(pid)
            guard configureApplication(app) else { return (false, false) }
            if bool(app, "AXEnhancedUserInterface") == true {
                if setBool(app, "AXEnhancedUserInterface", false) {
                    enhancedApp = app
                }
            }
        }
        defer {
            if let enhancedApp {
                _ = setBool(enhancedApp, "AXEnhancedUserInterface", true)
            }
        }

        return applyOrderedFrame(frame, read: { frameResult(of: element) },
                                 move: { setPositionStatus(element, frame.origin) },
                                 resize: { setSizeStatus(element, frame.size) })
    }

    /// Stop a frame transaction at the first transport failure. An unsupported
    /// resize is different: a fixed-size window may already have the right size.
    static func applyOrderedFrame(_ frame: CGRect, read: () -> StashAXRead<CGRect>,
                                  move: () -> AXError, resize: () -> AXError) -> (sized: Bool, moved: Bool) {
        let before = read()
        guard !transportFailed(before.status) else { return (false, false) }
        let current = before.value
        let crossesOrGrows: Bool
        if let current {
            crossesOrGrows = frame.width > current.width + 1
                || frame.height > current.height + 1
                || abs(frame.minX - current.minX) > 200
                || abs(frame.minY - current.minY) > 200
        } else {
            crossesOrGrows = true
        }

        let sizeMatches: (CGRect?) -> Bool = { rect in
            guard let rect else { return false }
            return abs(rect.width - frame.width) <= 1 && abs(rect.height - frame.height) <= 1
        }
        var moved = false
        if crossesOrGrows {
            let first = move()
            guard !transportFailed(first) else { return (false, false) }
            moved = first == .success
        }
        let size = resize()
        guard !transportFailed(size) else { return (false, moved) }
        let position = move()
        var sized = size == .success
        guard !transportFailed(position) else { return (sized, moved) }
        if position == .success { moved = true }
        var observed: CGRect?
        if crossesOrGrows {
            // Aspect-ratio flips (e.g. portrait <-> landscape) can clamp one
            // axis on the first resize before the window finishes relocating.
            let afterRead = read()
            guard !transportFailed(afterRead.status) else { return (sized, moved) }
            observed = afterRead.value
            if let after = observed,
               abs(after.width - frame.width) > 4 || abs(after.height - frame.height) > 4 {
                observed = nil
                let retrySize = resize()
                guard !transportFailed(retrySize) else { return (sized, moved) }
                if retrySize == .success { sized = true }
                let retryPosition = move()
                guard !transportFailed(retryPosition) else { return (sized, moved) }
                if retryPosition == .success { moved = true }
            }
        }
        if !sized, sizeMatches(current), sizeMatches(observed ?? read().value) {
            sized = true
        }
        return (sized, moved)
    }

    @discardableResult
    static func setFrame(_ element: AXUIElement, _ frame: CGRect) -> Bool {
        let result = applyFrame(element, frame)
        return result.sized && result.moved
    }

    static func windows(of app: AXUIElement) -> [AXUIElement] {
        windowsResult(of: app).value ?? []
    }

    static func windowsResult(of app: AXUIElement) -> StashAXRead<[AXUIElement]> {
        switch read(app, kAXWindowsAttribute as String) {
        case let .failure(error): return .failure(error)
        case let .value(value):
            guard let windows = value as? [AXUIElement] else { return .failure(.illegalArgument) }
            return .value(windows)
        }
    }

    static func element(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        element(copy(app, kAXFocusedWindowAttribute as String))
    }

    static func parent(of element: AXUIElement) -> AXUIElement? {
        Self.element(copy(element, kAXParentAttribute as String))
    }

    static func windowID(of element: AXUIElement) -> UInt32? {
        windowIDResult(of: element).value
    }

    static func windowIDResult(of element: AXUIElement) -> StashAXRead<UInt32> {
        var identifier: CGWindowID = 0
        let start = StashDiagnostics.isEnabled ? ProcessInfo.processInfo.systemUptime : nil
        let status = _AXUIElementGetWindow(element, &identifier)
        diagnoseResult(status, element: element, operation: "resolve", attribute: "windowNumber", started: start)
        guard status == .success else { return .failure(status) }
        return identifier == 0 ? .failure(.noValue) : .value(identifier)
    }

    static func isMinimized(_ element: AXUIElement) -> Bool? {
        bool(element, kAXMinimizedAttribute as String)
    }

    static func isFullScreen(_ element: AXUIElement) -> Bool? {
        switch boolResult(element, "AXFullScreen") {
        case let .value(flag):
            return flag
        case .failure(.attributeUnsupported), .failure(.noValue):
            return false
        case .failure:
            return nil
        }
    }

    static func canSetMinimized(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        let start = StashDiagnostics.isEnabled ? ProcessInfo.processInfo.systemUptime : nil
        let status = AXUIElementIsAttributeSettable(element, kAXMinimizedAttribute as CFString, &settable)
        diagnoseResult(status, element: element, operation: "settable", attribute: kAXMinimizedAttribute as String, started: start)
        guard status == .success else {
            return false
        }
        return settable.boolValue
    }

    @discardableResult
    static func setMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool {
        guard requestMinimized(element, minimized) else { return false }
        if let observed = isMinimized(element) {
            if observed != minimized {
                StashDiagnostics.record("ax.minimize-mismatch", ["ax": String(CFHash(element)), "requested": minimized, "observed": observed])
            }
            return observed == minimized
        }
        return false
    }

    /// Submission acknowledgement only. Callers must confirm asynchronously
    /// before committing a hide; a stale false read is not rejection.
    static func requestMinimized(_ element: AXUIElement, _ minimized: Bool) -> Bool {
        guard !isOwnProcess(element), canSetMinimized(element) else { return false }
        return setBool(element, kAXMinimizedAttribute as String, minimized)
    }

    static func roleAlive(_ element: AXUIElement) -> AXError {
        read(element, kAXRoleAttribute as String).status
    }

    private static func diagnoseResult(_ status: AXError, element: AXUIElement, operation: String,
                                       attribute: String, started: TimeInterval? = nil) {
        let elapsed = started.map { ProcessInfo.processInfo.systemUptime - $0 } ?? 0
        let key = "\(CFHash(element)):\(operation):\(attribute):\(status.rawValue)"
        if status != .success,
           status != .attributeUnsupported,
           status != .noValue,
           attribute != "AXEnhancedUserInterface",
           attribute != "AXFullScreen",
           attribute != (kAXDocumentAttribute as String) {
            var pid: pid_t = 0
            let pidText = AXUIElementGetPid(element, &pid) == .success ? "\(pid)" : "unknown"
            StashDiagnostics.recordFailure(
                category: .axError,
                event: "ax.failure",
                reason: "axError_\(status.rawValue)",
                details: [
                    "operation": operation,
                    "attribute": attribute,
                    "error": "\(status.rawValue)",
                    "pid": pidText
                ],
                throttleKey: key
            )
        }
        guard StashDiagnostics.isEnabled else { return }
        // Diagnostic threshold only: one quarter of display stability's 1s;
        // no transport timeout or runtime behavior is changed.
        guard status != .success || elapsed >= 0.25 else { return }
        StashDiagnostics.record(status == .success ? "ax.slow" : "ax.failure",
                                ["ax": String(CFHash(element)), "operation": operation,
                                 "attribute": attribute, "error": status.rawValue, "elapsed": elapsed], throttleKey: key)
    }
}
