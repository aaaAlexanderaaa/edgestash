import AppKit
import Carbon
import EdgeStashLogic

final class StashHotkeys {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var handlerRef: EventHandlerRef?
    private struct Registration {
        let chord: AppChord
        let id: UInt32
        let ref: EventHotKeyRef
    }
    private var registrations: [String: Registration] = [:]
    private var bundleIDsByID: [UInt32: String] = [:]
    private var lastRegistrationID: UInt32 = 0
    private var monitorRun: UInt = 0

    var onAppShortcut: ((String) -> Void)?
    var onTemporaryShortcut: (() -> Void)?

    private static let signature: OSType = 0x45445354

    deinit {
        stop()
    }

    func start() {
        installCarbonHandler()
        reload()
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

    func reload() {
        // Without a handler, the event monitors must remain free to receive the chord.
        guard handlerRef != nil else { return }
        let wanted = Preferences.shared.appProfiles.compactMapValues { settings -> AppChord? in
            guard settings.stashOn, var chord = settings.chord else { return nil }
            chord.mods = AppShortcutPolicy.normalizedModifiers(chord.mods)
            return chord.mods == 0 ? nil : chord
        }
        // Release changed chords together so two apps can swap shortcuts.
        for (bundleID, registration) in registrations where wanted[bundleID] != registration.chord {
            unregister(bundleID)
        }
        guard registrations.count < wanted.count else { return }
        for (bundleID, chord) in wanted.sorted(by: { $0.key < $1.key }) where registrations[bundleID] == nil {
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
            guard status == noErr, let hotkeyRef else { continue }
            registrations[bundleID] = Registration(chord: chord, id: identifier, ref: hotkeyRef)
            bundleIDsByID[identifier] = bundleID
        }
    }

    func stop() {
        monitorRun &+= 1
        for bundleID in registrations.keys { unregister(bundleID) }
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
              let bundleID = bundleIDsByID[id], let registration = registrations[bundleID],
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
            enqueue(run: monitorRun) { hotkeys in
                guard hotkeys.bundleIDsByID[id] == bundleID else { return }
                hotkeys.onAppShortcut?(bundleID)
            }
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
        guard modifiers != 0, recorder.activeTarget == nil else { return false }
        let preferences = Preferences.shared
        func matches(_ mods: UInt?, _ code: UInt16?) -> Bool {
            mods.map(AppShortcutPolicy.normalizedModifiers) == modifiers && code == key
        }
        if matches(preferences.transientChordModifiers, preferences.transientChordKeyCode) {
            guard !event.isARepeat else { return true }
            enqueue(run: run) { hotkeys in
                guard matches(preferences.transientChordModifiers, preferences.transientChordKeyCode) else { return }
                hotkeys.onTemporaryShortcut?()
            }
            return true
        }
        for (bundleID, settings) in preferences.appProfiles where settings.stashOn {
            guard registrations[bundleID] == nil, matches(settings.chord?.mods, settings.chord?.key) else { continue }
            guard !event.isARepeat else { return true }
            enqueue(run: run) { hotkeys in
                guard let current = preferences.appProfiles[bundleID], current.stashOn,
                      hotkeys.registrations[bundleID] == nil,
                      matches(current.chord?.mods, current.chord?.key) else { return }
                hotkeys.onAppShortcut?(bundleID)
            }
            return true
        }
        return false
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

    private func unregister(_ bundleID: String) {
        guard let registration = registrations.removeValue(forKey: bundleID) else { return }
        bundleIDsByID.removeValue(forKey: registration.id)
        UnregisterEventHotKey(registration.ref)
    }
}
