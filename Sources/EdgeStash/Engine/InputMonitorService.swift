import AppKit
import Carbon
import EdgeStashLogic

/// A single ordered stream for button and modifier transitions. Movement is opt-in.
final class InputMonitorService {
    enum Event {
        case leftDown(CGPoint, TimeInterval), leftUp(CGPoint, TimeInterval), otherDown(CGPoint, right: Bool, TimeInterval)
        case keyDown(UInt16, UInt, TimeInterval), flagsChanged(UInt16, UInt, TimeInterval)
        case resync(UInt, TimeInterval)
    }

    enum Signal {
        case input(Event, UInt), keyReleased(UInt16, TimeInterval), timeout, userDisabled, refresh
    }

    struct Tap {
        let enable: () -> Void
        let remove: () -> Void
    }

    struct Sources {
        let tap: (@escaping (Signal) -> Void) -> Tap?
        let fallback: (@escaping (Signal) -> Void) -> () -> Void
        let pointer: (@escaping (CGPoint) -> Void) -> () -> Void
        let flags: () -> UInt
        let secure: () -> Bool

        var releases: (@escaping (UInt16, TimeInterval) -> Void) -> () -> Void = { _ in {} }

        static let live = Sources(tap: installTap, fallback: installFallback, pointer: installPointer,
            flags: { UInt(CGEventSource.flagsState(.combinedSessionState).rawValue) },
            secure: { IsSecureEventInputEnabled() }, releases: { receive in
                monitors(.keyUp) { receive($0.keyCode, $0.timestamp) }
            })
    }

    private var removeReleases: (() -> Void)?
    private var releaseEpoch: UInt = 0
    private struct HeldKey {
        let code: UInt16
        let modifiers: UInt
        let ended: () -> Void
    }
    private var heldKeys: [UUID: HeldKey] = [:]
    private let keyIsDown: (UInt16) -> Bool
    private let sources: Sources
    private var listeners: [(UUID, (Event) -> Void)] = []
    private var pointers: [(UUID, (CGPoint) -> Void)] = []
    private var tap: Tap?
    private var removeFallback: (() -> Void)?
    private var removePointer: (() -> Void)?
    private var modifierCheck: Timer?
    private var run: UInt = 0
    private var pointerRun: UInt = 0
    private var pendingMotion: (point: CGPoint, recipients: [(UUID, (CGPoint) -> Void)])?
    private var timeouts = 0
    private var queuedSignals: [(UInt, Signal)] = []
    private var delivering = false
    private var running = false
    private var userDisabled = false
    private var wasSecure = false
    private(set) var modifierFlags: UInt = 0
    var healthStatus: String {
        if !running { return "stopped" }
        if userDisabled { return "userDisabled" }
        return tap != nil ? "eventTap" : "fallback"
    }
    private static let gestureFlags = NSEvent.ModifierFlags([.shift, .command, .control, .option]).rawValue

    init(sources: Sources = .live,
         keyIsDown: @escaping (UInt16) -> Bool = { CGEventSource.keyState(.combinedSessionState, key: $0) }) {
        self.sources = sources
        self.keyIsDown = keyIsDown
    }
    deinit { stop() }

    @discardableResult
    func subscribe(_ receive: @escaping (Event) -> Void) -> UUID {
        let id = UUID()
        listeners.append((id, receive))
        return id
    }

    func watchKeyRelease(_ code: UInt16, modifiers: UInt, _ ended: @escaping () -> Void) -> UUID? {
        guard running, !userDisabled, !sources.secure() else { return nil }
        let id = UUID()
        heldKeys[id] = HeldKey(code: code, modifiers: modifiers, ended: ended)
        updateReleaseInterest()
        // A quick physical up may have preceded dispatch of the queued down.
        DispatchQueue.main.async { [weak self] in self?.checkHeldKey(id) }
        return id
    }

    private func checkHeldKey(_ id: UUID) {
        guard let held = heldKeys[id] else { return }
        if sources.secure() || !keyIsDown(held.code) || modifierFlags & held.modifiers != held.modifiers {
            endHold(id)
        }
    }

    private func endHold(_ id: UUID) {
        guard let held = heldKeys.removeValue(forKey: id) else { return }
        updateReleaseInterest()
        held.ended()
    }

    private func updateReleaseInterest() {
        if heldKeys.isEmpty {
            releaseEpoch &+= 1
            removeReleases?()
            removeReleases = nil
        } else if removeReleases == nil {
            let epoch = releaseEpoch
            removeReleases = sources.releases { [weak self] code, time in
                guard let self, self.releaseEpoch == epoch, self.heldKeys.values.contains(where: { $0.code == code }) else { return }
                self.handle(.keyReleased(code, time))
            }
        }
        updateModifierCheck()
    }

    @discardableResult
    func trackPointer(_ receive: @escaping (CGPoint) -> Void) -> UUID {
        let id = UUID()
        pointers.append((id, receive))
        updatePointer()
        return id
    }

    func unsubscribe(_ id: UUID) {
        if heldKeys.removeValue(forKey: id) != nil { updateReleaseInterest() }
        listeners.removeAll { $0.0 == id }
        pointers.removeAll { $0.0 == id }
        updatePointer()
    }

    func start() {
        guard !running else { return }
        running = true
        let generation = run
        tap = sources.tap { [weak self] signal in
            guard let self, self.run == generation else { return }
            if self.tap == nil, case .userDisabled = signal { self.handle(signal); return }
            guard self.tap != nil else { return }
            self.handle(signal)
        }
        if tap == nil {
            StashDiagnostics.recordFailure(
                category: .inputMonitorDegraded,
                event: "input.monitor-degraded",
                reason: "tapUnavailableFallback",
                throttleKey: "input.degraded.start"
            )
            installFallbackForCurrentRun()
        }
        handle(.refresh)
        updatePointer()
    }

    func stop() {
        run &+= 1
        running = false
        tap?.remove()
        tap = nil
        removeFallback?()
        removeFallback = nil
        pointers.removeAll()
        updatePointer()
        listeners.removeAll()
        heldKeys.removeAll()
        updateReleaseInterest()
        modifierCheck?.invalidate()
        modifierCheck = nil
        modifierFlags = 0
        timeouts = 0
        wasSecure = false
        userDisabled = false
    }

    private func installFallbackForCurrentRun() {
        let generation = run
        removeFallback = sources.fallback { [weak self] signal in
            guard let self, self.run == generation, self.running else { return }
            self.handle(signal)
        }
    }

    private func handle(_ signal: Signal) {
        guard running, !userDisabled else { return }
        queuedSignals.append((run, signal))
        guard !delivering else { return }
        delivering = true
        var index = 0
        while index < queuedSignals.count {
            let next = queuedSignals[index]
            index += 1
            if next.0 == run { process(next.1) }
        }
        queuedSignals.removeAll(keepingCapacity: true)
        delivering = false
    }

    private func process(_ signal: Signal) {
        guard running, !userDisabled else { return }
        switch signal {
        case let .keyReleased(code, _):
            for id in heldKeys.compactMap({ $0.value.code == code ? $0.key : nil }) { endHold(id) }
        case .refresh:
            resync()
        case .timeout:
            guard let tap else { return }
            if timeouts < 3 {
                timeouts += 1
                tap.enable()
            } else {
                tap.remove()
                self.tap = nil
                StashDiagnostics.recordFailure(
                    category: .inputMonitorDegraded,
                    event: "input.monitor-degraded",
                    reason: "tapTimeoutFallback",
                    details: ["timeouts": "\(timeouts)"],
                    throttleKey: "input.degraded.timeout"
                )
                installFallbackForCurrentRun()
            }
            resync()
        case .userDisabled:
            userDisabled = true
            StashDiagnostics.recordFailure(
                category: .inputMonitorDegraded,
                event: "input.monitor-degraded",
                reason: "tapDisabledByUser",
                throttleKey: "input.degraded.user"
            )
            removeFallback?()
            removeFallback = nil
            tap?.remove()
            tap = nil
            updatePointer()
            modifierCheck?.invalidate()
            modifierCheck = nil
            modifierFlags = 0
            for id in Array(heldKeys.keys) { endHold(id) }
            deliver(.resync(0, ProcessInfo.processInfo.systemUptime))
        case .input(let event, let flags):
            timeouts = 0
            let secure = sources.secure()
            let effective = secure ? 0 : flags
            let now = event.timestamp
            let flagTransition: Bool
            if case .flagsChanged = event { flagTransition = true } else { flagTransition = false }
            let staleFlags = (effective ^ modifierFlags) & Self.gestureFlags != 0
            let needsResync = wasSecure != secure || (!flagTransition && staleFlags)
            wasSecure = secure
            modifierFlags = effective
            if secure || flagTransition || needsResync {
                for (id, held) in heldKeys where secure || effective & held.modifiers != held.modifiers { endHold(id) }
            }
            updateModifierCheck()
            if needsResync {
                let generation = run
                deliver(.resync(effective, now))
                guard running, run == generation, !userDisabled else { return }
            }
            if secure {
                switch event { case .keyDown, .flagsChanged: return; default: break }
            }
            deliver(event)
        }
    }

    private func deliver(_ event: Event) {
        // A handler can stop the engine or remove another subscriber.
        for (id, _) in listeners {
            listeners.first { $0.0 == id }?.1(event)
        }
    }

    private func resync() {
        wasSecure = sources.secure()
        modifierFlags = wasSecure ? 0 : sources.flags()
        for id in Array(heldKeys.keys) { checkHeldKey(id) }
        updateModifierCheck()
        deliver(.resync(modifierFlags, ProcessInfo.processInfo.systemUptime))
    }

    private func updateModifierCheck() {
        // Secure Event Input can suppress a physical modifier release entirely.
        // A subsequent event resyncs after secure input; do not poll while idle.
        if running, !userDisabled, !wasSecure, (modifierFlags & Self.gestureFlags != 0 || !heldKeys.isEmpty) {
            guard modifierCheck == nil else { return }
            let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
                guard let self else { return }
                let secure = self.sources.secure()
                let flags = secure ? 0 : self.sources.flags()
                if secure != self.wasSecure || (flags ^ self.modifierFlags) & Self.gestureFlags != 0 {
                    self.handle(.refresh)
                } else {
                    for id in Array(self.heldKeys.keys) { self.checkHeldKey(id) }
                }
            }
            modifierCheck = timer
            RunLoop.main.add(timer, forMode: .common)
        } else {
            modifierCheck?.invalidate()
            modifierCheck = nil
        }
    }

    private func updatePointer() {
        guard running, !userDisabled, !pointers.isEmpty else {
            if let removePointer {
                pointerRun &+= 1
                removePointer()
                self.removePointer = nil
                pendingMotion = nil
            }
            return
        }
        guard removePointer == nil else { return }
        let generation = pointerRun
        removePointer = sources.pointer { [weak self] point in
            guard let self, self.pointerRun == generation, self.running, !self.userDisabled else { return }
            let schedule = self.pendingMotion == nil
            // Another subscriber can keep the monitor alive across drags.
            // A new lease must not inherit movement queued before its start.
            self.pendingMotion = (point, self.pointers)
            guard schedule else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pointerRun == generation, let motion = self.pendingMotion else { return }
                self.pendingMotion = nil
                for (id, _) in motion.recipients { self.pointers.first { $0.0 == id }?.1(motion.point) }
            }
        }
    }
}

private extension InputMonitorService.Event {
    var timestamp: TimeInterval {
        switch self {
        case .leftDown(_, let t), .leftUp(_, let t), .otherDown(_, _, let t),
             .keyDown(_, _, let t), .flagsChanged(_, _, let t), .resync(_, let t): return t
        }
    }
}

private extension InputMonitorService {
    final class TapContext {
        let receive: (Signal) -> Void
        init(_ receive: @escaping (Signal) -> Void) { self.receive = receive }
    }

    static func installTap(_ receive: @escaping (Signal) -> Void) -> Tap? {
        let context = TapContext(receive)
        let types: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown,
                                   .otherMouseDown, .keyDown, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: .listenOnly, eventsOfInterest: mask, callback: { _, type, event, info in
                if let info, let signal = InputMonitorService.tapSignal(type: type, event: event) {
                    let context = Unmanaged<TapContext>.fromOpaque(info).takeUnretainedValue()
                    DispatchQueue.main.async { context.receive(signal) }
                }
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(context).toOpaque()) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return Tap(enable: { CGEvent.tapEnable(tap: port, enable: true) }, remove: {
            withExtendedLifetime(context) {
                CGEvent.tapEnable(tap: port, enable: false)
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                CFMachPortInvalidate(port)
            }
        })
    }

    static func tapSignal(type: CGEventType, event: CGEvent) -> Signal? {
        if SessionEventTapPolicy.shouldReenableTap(type: type) { return .timeout }
        if type == .tapDisabledByUserInput { return .userDisabled }
        let t = TimeInterval(event.timestamp) / 1_000_000_000
        let flags = UInt(event.flags.rawValue)
        switch type {
        case .leftMouseDown: return .input(.leftDown(event.location, t), flags)
        case .leftMouseUp: return .input(.leftUp(event.location, t), flags)
        case .rightMouseDown, .otherMouseDown: return .input(.otherDown(event.location, right: type == .rightMouseDown, t), flags)
        case .keyDown, .flagsChanged:
            if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { return nil }
            let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            return .input(type == .keyDown ? .keyDown(code, flags, t) : .flagsChanged(code, flags, t), flags)
        default: return nil
        }
    }

    static func installFallback(_ receive: @escaping (Signal) -> Void) -> () -> Void {
        monitors([.leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .keyDown, .flagsChanged]) { event in
            let t = event.timestamp, flags = event.modifierFlags.rawValue
            switch event.type {
            case .leftMouseDown, .leftMouseUp:
                guard let point = event.cgEvent?.location else { return }
                receive(.input(event.type == .leftMouseDown ? .leftDown(point, t) : .leftUp(point, t), flags))
            case .rightMouseDown, .otherMouseDown:
                guard let point = event.cgEvent?.location else { return }
                receive(.input(.otherDown(point, right: event.type == .rightMouseDown, t), flags))
            case .keyDown where !event.isARepeat: receive(.input(.keyDown(event.keyCode, flags, t), flags))
            case .flagsChanged: receive(.input(.flagsChanged(event.keyCode, flags, t), flags))
            default: break
            }
        }
    }

    static func installPointer(_ receive: @escaping (CGPoint) -> Void) -> () -> Void {
        final class PointerTapContext {
            let receive: (CGPoint) -> Void
            var port: CFMachPort?
            init(_ receive: @escaping (CGPoint) -> Void) { self.receive = receive }
        }
        let context = PointerTapContext(receive)
        let mask = (CGEventMask(1) << CGEventType.mouseMoved.rawValue)
            | (CGEventMask(1) << CGEventType.leftMouseDragged.rawValue)
        if let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, info in
                if let info {
                    let context = Unmanaged<PointerTapContext>.fromOpaque(info).takeUnretainedValue()
                    if type == .tapDisabledByTimeout, let port = context.port {
                        CGEvent.tapEnable(tap: port, enable: true)
                    } else if type == .mouseMoved || type == .leftMouseDragged {
                        context.receive(event.location)
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) {
            context.port = port
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)
            return {
                withExtendedLifetime(context) {
                    context.port = nil
                    CGEvent.tapEnable(tap: port, enable: false)
                    CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
                    CFMachPortInvalidate(port)
                }
            }
        }
        return monitors([.mouseMoved, .leftMouseDragged]) { event in
            if let point = event.cgEvent?.location {
                receive(point)
            } else {
                let mouse = NSEvent.mouseLocation
                let primaryHeight = DisplayCatalog.primaryHeight(screens: NSScreen.screens)
                receive(CGPoint(
                    x: mouse.x,
                    y: StashGeometryPolicy.quartzOriginY(appKitY: mouse.y, height: 0, primaryHeight: primaryHeight)
                ))
            }
        }
    }

    static func monitors(_ mask: NSEvent.EventTypeMask, _ handle: @escaping (NSEvent) -> Void) -> () -> Void {
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle)
        let local = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            handle(event)
            return event
        }
        return {
            if let global { NSEvent.removeMonitor(global) }
            if let local { NSEvent.removeMonitor(local) }
        }
    }
}
