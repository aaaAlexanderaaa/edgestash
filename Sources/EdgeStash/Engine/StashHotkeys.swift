import AppKit
import Carbon
import EdgeStashLogic

extension StoredDocumentV4 {
    func admitsAppShortcut(_ bundleID: String) -> Bool {
        CaptureScopePolicy.admitsPassiveDrag(bundleID: bundleID, scope: captureScope,
            whitelisted: apps[bundleID]?.stashOn == true, excluded: excludedBundleIDs.contains(bundleID))
    }
}

final class StashHotkeys {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var handlerRef: EventHandlerRef?
    private struct Registration {
        let chord: AppChord
        let id: UInt32
        let ref: EventHotKeyRef
    }
    private enum Target: Hashable { case oneOff, expandAll, app(String) }
    private var registrations: [Target: Registration] = [:]
    private var targetsByID: [UInt32: Target] = [:]
    private var wanted: [(Target, AppChord)] = []
    private var lastRegistrationID: UInt32 = 0
    private var monitorRun: UInt = 0
    private(set) var failedRegistrationCount = 0
    var registeredCount: Int { registrations.count }

    var onAppShortcut: ((String) -> Void)?
    var prepareTemporaryShortcut: (() -> (() -> Void)?)?
    var onExpandAllShortcut: (() -> Void)?
    var onEscape: (() -> Void)?

    private static let signature: OSType = 0x45445354

    deinit {
        stop()
    }

    func start(document: StoredDocumentV4) {
        installCarbonHandler()
        reload(document: document)
        guard globalMonitor == nil, localMonitor == nil else { return }
        let run = monitorRun
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleEvent(event, run: run)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.handleEvent(event, run: run) == true {
                return nil
            }
            return event
        }
    }

    func reload(document: StoredDocumentV4) {
        // Without a handler, the event monitors must remain free to receive the chord.
        wanted = Self.shortcuts(in: document)
        failedRegistrationCount = 0
        guard handlerRef != nil else { return }
        for (target, registration) in registrations where !wanted.contains(where: { $0.0 == target && $0.1 == registration.chord }) {
            unregister(target)
        }
        for (target, chord) in wanted where registrations[target] == nil {
            // A queued Carbon event must never name a later registration.
            guard lastRegistrationID < UInt32.max else { break }
            lastRegistrationID += 1
            let identifier = lastRegistrationID
            var hotkeyRef: EventHotKeyRef?
            let status = RegisterEventHotKey(
                UInt32(chord.key),
                CarbonHotkeyPolicy.carbonModifiers(fromNSEvent: chord.mods),
                EventHotKeyID(signature: Self.signature, id: identifier),
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyNoOptions),
                &hotkeyRef
            )
            guard status == noErr, let hotkeyRef else {
                failedRegistrationCount += 1
                let targetKind: String
                let bundleID: String?
                switch target {
                case .oneOff:
                    targetKind = "oneOff"
                    bundleID = nil
                case .expandAll:
                    targetKind = "expandAll"
                    bundleID = nil
                case let .app(id):
                    targetKind = "app"
                    bundleID = id
                }
                StashDiagnostics.recordFailure(
                    category: .shortcutFailed,
                    event: "shortcut.register-failed",
                    reason: "osStatus_\(status)",
                    appBundleID: bundleID,
                    details: ["target": targetKind, "status": "\(status)"],
                    throttleKey: "hotkey.reg:\(targetKind):\(bundleID ?? "global"):\(status)"
                )
                continue
            }
            registrations[target] = Registration(chord: chord, id: identifier, ref: hotkeyRef)
            targetsByID[identifier] = target
        }
    }

    func stop() {
        monitorRun &+= 1
        wanted.removeAll()
        failedRegistrationCount = 0
        for target in Array(registrations.keys) { unregister(target) }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func installCarbonHandler() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let userData, let event else { return OSStatus(eventNotHandledErr) }
                return Unmanaged<StashHotkeys>.fromOpaque(userData)
                    .takeUnretainedValue()
                    .handleCarbonEvent(event)
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
        if status != noErr {
            handlerRef = nil
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.handler-failed",
                reason: "osStatus_\(status)",
                details: ["status": "\(status)"],
                throttleKey: "hotkey.handler:\(status)"
            )
        }
    }

    private func handleCarbonEvent(_ event: EventRef) -> OSStatus {
        var hotkeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotkeyID
        )
        let id = hotkeyID.id
        guard status == noErr, hotkeyID.signature == Self.signature,
              let target = targetsByID[id], let registration = registrations[target],
              registration.id == id else { return OSStatus(eventNotHandledErr) }

        // Carbon can own the chord before the field receives a local keyDown.
        // If capture just lost its window, drop this press; it is not a stash command.
        let recorder = ChordRecorder.shared
        let chord = registration.chord
        let timestamp = GetEventTime(event)
        if recorder.consumeDuplicate(modifiers: chord.mods, keyCode: chord.key, timestamp: timestamp, fromCarbon: true) {
            return noErr
        }
        if recorder.activeTarget != nil {
            _ = recorder.acceptRegisteredChord(modifiers: chord.mods, keyCode: chord.key, timestamp: timestamp)
        } else {
            dispatch(target, run: monitorRun) { $0.targetsByID[id] == target }
        }
        return noErr
    }

    @discardableResult
    private func handleEvent(_ event: NSEvent, run: UInt) -> Bool {
        guard run == monitorRun else { return false }
        let modifiers = AppShortcutPolicy.normalizedModifiers(event.modifierFlags.rawValue)
        let key = event.keyCode
        let recorder = ChordRecorder.shared
        if recorder.consumeDuplicate(modifiers: modifiers, keyCode: key, timestamp: event.timestamp, fromCarbon: false) {
            return true
        }
        // During recording, an otherwise unclaimed local event must reach the field.
        guard recorder.activeTarget == nil else { return false }
        if key == UInt16(kVK_Escape), modifiers == 0, !event.isARepeat { onEscape?(); return false }
        guard modifiers != 0 else { return false }
        let chord = AppChord(mods: modifiers, key: key)
        guard let (target, _) = wanted.first(where: { $0.1 == chord }),
              registrations[target] == nil else { return false }
        if !event.isARepeat {
            dispatch(target, run: run) { hotkeys in
                hotkeys.registrations[target] == nil && hotkeys.wanted.contains(where: { $0.0 == target && $0.1 == chord })
            }
        }
        return true
    }

    private static func shortcuts(in document: StoredDocumentV4) -> [(Target, AppChord)] {
        var result: [(Target, AppChord)] = []
        func add(_ target: Target, _ value: AppChord?) {
            guard var chord = value else { return }
            chord.mods = AppShortcutPolicy.normalizedModifiers(chord.mods)
            guard chord.mods != 0, !result.contains(where: { $0.1 == chord }) else { return }
            result.append((target, chord))
        }
        if let mods = document.transientMods, let key = document.transientKey { add(.oneOff, AppChord(mods: mods, key: key)) }
        add(.expandAll, document.expandAllChord)
        for id in document.apps.keys.sorted() where document.admitsAppShortcut(id) { add(.app(id), document.apps[id]?.chord) }
        return result
    }

    static func isCoreShortcut(_ chord: AppChord, in document: StoredDocumentV4) -> Bool {
        shortcuts(in: document).contains { $0.1 == chord }
    }

    /// Lab registrations share the engine's ordered input stream, not additional global monitors.
    static func registerFeatureChord(_ chord: AppChord, in input: InputMonitorService,
                                     active: @escaping () -> Bool, action: @escaping () -> Void) -> UUID {
        input.subscribe { event in
            guard case let .keyDown(code, flags, _) = event, code == chord.key,
                  AppShortcutPolicy.normalizedModifiers(flags) == chord.mods, active(),
                  ChordRecorder.shared.activeTarget == nil else { return }
            action()
        }
    }

    private func dispatch(_ target: Target, run: UInt, isCurrent: @escaping (StashHotkeys) -> Bool) {
        // Lock AXFocusedWindow on the incoming press, not after another UI action has run.
        let lockedAction = target == .oneOff ? prepareTemporaryShortcut?() : nil
        enqueue(run: run) { service in
            guard isCurrent(service) else { return }
            switch target {
            case .oneOff: lockedAction?()
            case .expandAll: service.onExpandAllShortcut?()
            case .app(let id): service.onAppShortcut?(id)
            }
        }
    }

    private func enqueue(run: UInt, _ action: @escaping (StashHotkeys) -> Void) {
        let recorder = ChordRecorder.shared
        let revision = recorder.inputRevision
        DispatchQueue.main.async { [weak self] in
            guard let self, self.monitorRun == run, recorder.activeTarget == nil,
                  recorder.inputRevision == revision else { return }
            action(self)
        }
    }

    private func unregister(_ target: Target) {
        guard let registration = registrations.removeValue(forKey: target) else { return }
        targetsByID.removeValue(forKey: registration.id)
        UnregisterEventHotKey(registration.ref)
    }
}

extension StashEngine {
    func dismissFocusedPeek(in app: NSRunningApplication?) {
        guard isRunning, let app, inventory.sessions.contains(where: { $0.visualState == .peeking && $0.application.isEqual(app) }),
              let locked = inventory.lockFocusedWindow(in: app),
              let session = inventory.sessions.first(where: { $0.visualState == .peeking && $0.sameWindow(as: locked.windowElement)
                  && $0.application.isEqual(app) && $0.windowID == locked.windowID && $0.acceptsPresentationRequests }),
              session.services.control.isStandardWindow(locked.windowElement),
              session.services.control.isFullScreen(locked.windowElement) == false, session.services.control.isMinimized(locked.windowElement) == false else { return }
        send(.collapse(id: session.mergeID, source: .explicit))
    }
}
