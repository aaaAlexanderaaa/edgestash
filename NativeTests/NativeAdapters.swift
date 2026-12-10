import AppKit
import ApplicationServices
import Combine
import EdgeStashLogic

@main struct NativeAdapters {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var failures = 0
        func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
            if !condition() { failures += 1; fputs("FAIL: \(message)\n", stderr) }
        }
        let ownAX = AXUIElementCreateApplication(getpid())
        expect(StashAX.isOwnProcess(ownAX), "identify our AX process without reading attributes")
        expect(!StashAX.raise(ownAX) && !StashAX.setBool(ownAX, kAXMinimizedAttribute as String, true),
               "reject self-directed AX actions and attribute writes")
        let frame = CGRect(x: 20, y: 20, width: 200, height: 160)
        expect(StashAX.setPositionStatus(ownAX, frame.origin) == .cannotComplete
            && !StashAX.setFrame(ownAX, frame) && !StashAX.requestMinimized(ownAX, true),
               "reject self-directed position, frame and minimize requests")

        let slide = StashAnimator.Slide(target: ownAX, span: 5, refundsClock: false,
            plan: .init(motion: .slide, origin: .zero, destination: frame.origin, size: frame.size,
                        collapsing: true, edge: .left, reduceMotion: false, canSetOpacity: false),
            windowID: nil)
        var lateSettles = 0
        for cycle in 0..<16 {
            var animator: StashAnimator? = StashAnimator()
            weak var released = animator
            var cancelled = false
            animator?.begin(slide) { _ in if cancelled { lateSettles += 1 } }
            // Let a display tick queue up without servicing the main queue.
            if cycle % 4 == 0 { Thread.sleep(forTimeInterval: 0.025) }
            cancelled = true
            if cycle.isMultiple(of: 2) { animator?.cancel() }
            animator = nil
            expect(released == nil, "a queued tick must not retain a cancelled or abandoned animator")
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        expect(lateSettles == 0, "no stale display tick settles a cancelled slide")

        func store(_ name: String) -> URL { root.appendingPathComponent(name).appendingPathComponent("store.json") }
        let record = RescueDossier(subject: .init(bundleID: "test.synthetic", processID: 42424, windowNumber: 42),
            placement: .init(edge: 0, frame: StoredGeometry(CGRect(x: 10, y: 10, width: 600, height: 400)),
                             display: StoredGeometry(CGRect(x: 0, y: 0, width: 1920, height: 1080))),
            landing: StoredGeometry(CGPoint(x: 100, y: 100)), recordedAt: Date(timeIntervalSince1970: 1000))
        var document = StoredDocument()
        document.approachWidth = 0
        document.approachHeight = 0
        document.transientMods = 1 << 20
        document.transientKey = 0
        document.languageID = 1 // Legacy selection remains readable and is ignored by copy.
        document.apps["test.synthetic"] = AppStashProfile(stashOn: true, tint: "azure")
        document.rescues = [record]
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(
                URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/") else {
            fputs("Native preference checks require an isolated CFFIXED_USER_HOME.\n", stderr)
            exit(2)
        }
        expect(PreferenceStore.save(document) && PreferenceStore.saveRescues([record]),
               "legacy preference fixture and rescue journal are isolated from user settings")
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: PreferenceStore.fileURL)) as! [String: Any]
        legacy["mutedMultiWindowAdvice"] = true
        try JSONSerialization.data(withJSONObject: legacy).write(to: PreferenceStore.fileURL, options: .atomic)
        let decodedLegacy = PreferenceStore.load()
        expect(!decodedLegacy.partiallyDecoded && decodedLegacy.diagnosticsRecorderEnabled == nil,
               "a retired tip preference is not damage or a recorder opt-in")

        let preferences = Preferences.shared
        expect(preferences.gateSpanX == 0 && preferences.gateSpanY == 0,
               "zero hover buffers survive a preferences save and fresh load")
        preferences.gateSpanX = 71
        let savedPreferences = PreferenceStore.load()
        expect(preferences.tintKey(for: "test.synthetic") == "azure" && savedPreferences.apps["test.synthetic"]?.tint == "azure",
               "hydrating and saving ordinary settings preserves the chosen preset")
        expect(savedPreferences.languageID == 1 && savedPreferences.rescues == [record]
            && savedPreferences.approachWidth == 71 && L10n.tabApps == "Apps",
               "ordinary Preferences saves preserve legacy language metadata and rescues with English copy")
        var chordChanges: [StoredDocument] = []
        let token = NotificationCenter.default.publisher(for: PreferenceSignal.didChange)
            .sink { _ in chordChanges.append(PreferenceStore.load()) }
        preferences.setTransientChord(modifiers: 1 << 19, keyCode: 11)
        let backup = PreferenceStore.fileURL.deletingLastPathComponent().appendingPathComponent("store.previous.json")
        let beforeEdit = try JSONDecoder().decode(StoredDocument.self, from: Data(contentsOf: backup))
        preferences.clearTransientChord()
        token.cancel()
        expect(beforeEdit.transientMods == 1 << 20 && beforeEdit.transientKey == 0
            && chordChanges.count == 2
            && chordChanges[0].transientMods == 1 << 19 && chordChanges[0].transientKey == 11
            && chordChanges[1].transientMods == nil && chordChanges[1].transientKey == nil,
               "replacing and clearing a shortcut each publish one complete pair; backup keeps the prior chord")

        expect(PreferenceStore.saveRescues([], replacing: [record]), "simulate a changed rescue journal")
        expect(!preferences.upsertRescueDossier(record) && preferences.persistenceFailed
            && preferences.rescueDossiers == [record], "a rejected rescue save keeps the record and shows the warning")
        expect(PreferenceStore.saveRescues([record], replacing: []) && preferences.upsertRescueDossier(record)
            && !preferences.persistenceFailed, "a successful retry clears the warning without a settings edit")

        let url = store("independent")
        expect(PreferenceStore.save(document, at: url), "initial settings save is acknowledged")
        expect(PreferenceStore.saveRescues([record], at: url), "rescue has an independent acknowledged journal")
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var apps = json["apps"] as! [String: [String: Any]]
        apps["test.synthetic"]!["chordScope"] = "future-value"
        apps["invalid"] = ["stashOn": "not-a-bool"]
        json["apps"] = apps
        try JSONSerialization.data(withJSONObject: json).write(to: url, options: .atomic)
        let recovered = PreferenceStore.load(at: url)
        expect(recovered.languageID == 1 && L10n.tabApps == "Apps" && L10n.tabSystem == "System",
               "legacy language metadata survives while application copy remains English")
        expect(recovered.apps.count == 1 && recovered.apps["test.synthetic"]?.chordScope == nil,
               "unknown scope defaults independently and malformed profile cannot erase good profiles")
        expect(recovered.rescues == [record], "ordinary profile decoding cannot discard rescue")
        expect(PreferenceStore.save(recovered, at: url)
            && FileManager.default.fileExists(atPath: url.deletingLastPathComponent().appendingPathComponent("store.damaged.json").path),
               "partial input is preserved before a repaired document replaces it")
        try Data("broken JSON".utf8).write(to: url, options: .atomic)
        expect(PreferenceStore.load(at: url).rescues == [record], "damaged main document still loads independent rescue")

        let journal = url.deletingLastPathComponent().appendingPathComponent("rescues.json")
        expect(PreferenceStore.saveRescues([record], at: url), "valid journal remains writable after damaged settings")
        try Data("broken journal".utf8).write(to: journal, options: .atomic)
        expect(PreferenceStore.load(at: url).rescues == [record], "validated previous journal recovers damage")
        expect(PreferenceStore.saveRescues([record], at: url), "valid recovery copy permits repair without losing records")
        expect(PreferenceStore.saveRescues([], at: url), "completed recovery can durably clear the journal")
        expect(PreferenceStore.load(at: url).rescues == [], "an acknowledged empty journal overrides stale settings records")

        let redundant = store("latest-complete-copy")
        var secondRecord = record
        secondRecord.subject.windowNumber = 43
        expect(PreferenceStore.saveRescues([record], at: redundant)
            && PreferenceStore.saveRescues([record, secondRecord], at: redundant),
               "both first and second hidden windows have acknowledged rescue records")
        try Data("corrupt current".utf8).write(to: redundant.deletingLastPathComponent().appendingPathComponent("rescues.json"))
        expect(PreferenceStore.load(at: redundant).rescues == [record, secondRecord],
               "recovery copy includes the newest hidden window, not only the preceding set")
        expect(!PreferenceStore.saveRescues([secondRecord], replacing: [], at: redundant)
            && PreferenceStore.load(at: redundant).rescues == [record, secondRecord],
               "a process that failed its initial read cannot overwrite newly readable, unobserved rescue records")
        let concurrent = store("concurrent-compare-and-save")
        expect(PreferenceStore.saveRescues([], at: concurrent), "concurrent fixture starts empty")
        let resultLock = NSLock()
        var acknowledged = 0
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            let saved = PreferenceStore.saveRescues([index == 0 ? record : secondRecord], replacing: [], at: concurrent)
            resultLock.lock()
            if saved { acknowledged += 1 }
            resultLock.unlock()
        }
        expect(acknowledged == 1 && PreferenceStore.load(at: concurrent).rescues?.count == 1,
               "concurrent compare-and-save cannot acknowledge two hides while dropping one record")

        let bad = store("unreadable-journal")
        expect(PreferenceStore.save(document, at: bad), "bad-journal fixture settings saved")
        try Data("bad".utf8).write(to: bad.deletingLastPathComponent().appendingPathComponent("rescues.json"))
        expect(!PreferenceStore.saveRescues([record], at: bad), "unreadable journal without backup blocks a new hide")
        expect(PreferenceStore.save(document, at: bad) && PreferenceStore.rescueSaveFailed,
               "an ordinary settings save cannot clear an unresolved rescue failure")
        let preserved = try Data(contentsOf: bad.deletingLastPathComponent().appendingPathComponent("rescues.json"))
        expect(preserved == Data("bad".utf8),
               "failed rescue read is not overwritten with assumed empty state")

        let legacyOnly = store("legacy-previous-only")
        let legacyDir = legacyOnly.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        let previousSettings = legacyDir.appendingPathComponent("store.previous.json")
        try Data("damaged former settings".utf8).write(to: previousSettings)
        expect(!PreferenceStore.saveRescues([record], replacing: [], at: legacyOnly)
            && !FileManager.default.fileExists(atPath: legacyDir.appendingPathComponent("rescues.json").path),
               "an unreadable sole legacy copy cannot be treated as an empty rescue set")
        try JSONEncoder().encode(document).write(to: previousSettings)
        expect(!PreferenceStore.saveRescues([], replacing: [], at: legacyOnly)
            && PreferenceStore.saveRescues([record, secondRecord], replacing: [record], at: legacyOnly),
               "a readable legacy backup still migrates using its actual rescue set")

        let locked = store("read-only")
        expect(PreferenceStore.save(document, at: locked), "read-only fixture starts with a valid rescue")
        let directory = locked.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        expect(!PreferenceStore.saveRescues([record], at: locked), "filesystem rejection is a failed hide acknowledgement")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        expect(PreferenceStore.load(at: locked).rescues == [record], "failed migration preserves the original rescue")
        let blockedMain = store("failed-settings")
        try FileManager.default.createDirectory(at: blockedMain, withIntermediateDirectories: true)
        expect(!PreferenceStore.save(document, at: blockedMain), "an invalid main-document path fails explicitly")
        // A valid independent rescue copy can still be saved; settings failure
        // must remain visible rather than being cleared by that success.
        try JSONEncoder().encode([record]).write(to: blockedMain.deletingLastPathComponent().appendingPathComponent("rescues.json"))
        expect(PreferenceStore.saveRescues([record], at: blockedMain) && PreferenceStore.lastSaveFailed,
               "rescue success cannot clear the independent main-settings failure")
        expect(KeyGlyphs.label(for: 4) == "H" && KeyGlyphs.label(for: 5) == "G" && KeyGlyphs.label(for: 11) == "B",
               "physical G/H/B shortcuts display the correct ANSI labels")

        // Exercise the same assignment path as both Settings buttons.
        let chordOwner = "test.shortcut.owner"
        preferences.applyAppStash(bundleID: chordOwner, stashOn: true, tint: "azure")
        preferences.setChord(bundleID: chordOwner, modifiers: 1 << 19, keyCode: 5)
        preferences.setTransientChord(modifiers: 1 << 19, keyCode: 4)
        var savedChords: [AppChord] = []
        func assign(_ target: String, _ mods: UInt, _ key: UInt16) -> ChordComplaint? {
            assignShortcut(modifiers: mods, keyCode: key, targetID: target, preferences: preferences,
                           appEntries: [], save: { savedChords.append(AppChord(mods: $0, key: $1)) })
        }
        expect(assign(transientChordTarget, 1 << 19, 5) == .taken(chordOwner)
            && assign(chordOwner, 1 << 19, 4) == .taken(L10n.shortcutStashFront) && savedChords.isEmpty,
               "both fields name the other shortcut without replacing the previous binding")
        expect(assign(chordOwner, (1 << 20) | (1 << 16), 8) == .systemReserved(L10n.chordCopy)
            && assign(chordOwner, 1 << 19, 5) == nil
            && savedChords == [AppChord(mods: 1 << 20, key: 8), AppChord(mods: 1 << 19, key: 5)],
               "a common shortcut saves with an advisory; keeping one's own shortcut does not conflict")
        preferences.applyAppStash(bundleID: chordOwner, stashOn: false, tint: "azure")
        let reserved = AppChord(mods: 1 << 19, key: 5)
        let held = assign(transientChordTarget, reserved.mods, reserved.key)
        expect(held == .dormant(id: chordOwner, name: chordOwner, chord: reserved),
               "disabled apps reserve their saved chord even when absent from the running catalog")
        preferences.clearChord(bundleID: chordOwner, matching: reserved, expectedEnabled: true)
        expect(preferences.appProfiles[chordOwner]?.chord == reserved, "a stale clear cannot cross enablement")
        preferences.clearChord(bundleID: chordOwner, matching: reserved, expectedEnabled: false)
        expect(held?.current(in: preferences.appProfiles) == nil
               && preferences.appProfiles[chordOwner]?.tint == "azure"
               && preferences.appProfiles[chordOwner]?.stashOn == false
               && assign(transientChordTarget, reserved.mods, reserved.key) == nil,
               "clearing the reserved chord releases it without changing the disabled profile")

        // Own AppKit panels only.
        _ = NSApplication.shared
        let delegate = AppDelegate()
        let menu = delegate.makeStatusMenu()
        func visibleRecordingItems() -> [String] {
            menu.items.filter { !$0.isHidden && ($0.title == L10n.text("performance.start")
                || $0.title == L10n.text("performance.saveLast")) }.map(\.title)
        }
        expect(!preferences.diagnosticsRecorderEnabled && visibleRecordingItems().isEmpty
            && menu.items.filter { $0.isSeparatorItem && !$0.isHidden }.count == 1,
               "a default menu has no recorder controls or recorder separator")
        preferences.diagnosticsRecorderEnabled = true
        delegate.menuNeedsUpdate(menu)
        expect(PreferenceStore.load().diagnosticsRecorderEnabled == true
            && visibleRecordingItems() == [L10n.text("performance.start")],
               "opt-in survives a settings save and exposes Start")
        preferences.diagnosticsRecorderEnabled = false
        delegate.menuNeedsUpdate(menu)
        let recorder = PerformanceRecordingController.shared
        recorder.start()
        expect(recorder.phase == .idle && visibleRecordingItems().isEmpty,
               "a stale Start action cannot launch a recorder after opt-out")
        expect(PerformanceRecordingController.Phase.recording.showsControls(optedIn: false)
            && !PerformanceRecordingController.Phase.idle.showsControls(optedIn: false),
               "turning off the opt-in hides idle controls but leaves Stop and Save reachable")
        let marker = StashMarkerWindow()
        var markerPresses = 0
        marker.onClicked = { markerPresses += 1 }
        let rail = CGRect(x: 0, y: 20, width: 21, height: 90)
        func presentMarker(enabled: Bool = true) {
            marker.present(kind: .seamBeacon, edge: .left, color: .white, frame: rail,
                           title: "Synthetic", enabled: enabled, disabledExplanation: "Leave full screen.",
                           reduceMotion: true)
        }
        expect(marker.contentView?.accessibilityPerformPress() == false, "a never-shown rail has no action")
        presentMarker()
        expect(marker.contentView?.accessibilityPerformPress() == true && markerPresses == 1,
               "a visible rail's accessibility press reaches its named stash")
        marker.dismiss(reduceMotion: false)
        expect(marker.ignoresMouseEvents && marker.contentView?.accessibilityPerformPress() == false,
               "a departing rail immediately passes through clicks and rejects old presses")
        presentMarker(enabled: false)
        expect(!marker.ignoresMouseEvents && marker.contentView?.accessibilityPerformPress() == false
            && marker.contentView?.accessibilityHelp() == "Leave full screen.",
               "an unavailable rail keeps pointer explanation and accessible help, but cannot open a stash")
        presentMarker()
        expect(marker.contentView?.accessibilityHelp() == nil
            && marker.contentView?.accessibilityPerformPress() == true && markerPresses == 2,
               "a returning ready rail accepts input without a stale warning")

        let pin = StashPinWindow()
        var pins = 0
        pin.onToggle = { pins += 1 }
        let frames = PinControlPolicy.frames(edge: .left,
            windowAppKit: CGRect(x: 20, y: 20, width: 300, height: 200),
            screenAppKit: CGRect(x: 0, y: 0, width: 900, height: 700))
        func showPin(_ visible: Bool) {
            pin.update(frames: frames, visible: visible, pinned: false, accent: .white, reduceMotion: false)
        }
        expect(pin.contentView?.accessibilityPerformPress() == false, "a hidden pin cannot toggle")
        showPin(true)
        expect(!pin.ignoresMouseEvents && pin.contentView?.accessibilityPerformPress() == true,
               "a newly revealed pin is immediately operable")
        if let host = pin.contentView, let glyph = host.subviews.last as? NSImageView {
            host.layoutSubtreeIfNeeded()
            expect(host.subviews.first is StashAppearanceSurface && glyph.image != nil
                && glyph.frame.size == CGSize(width: 14, height: 14)
                && host.hitTest(CGPoint(x: host.bounds.midX, y: host.bounds.midY)) === host,
                   "the pin symbol sits above the material without intercepting the toggle")
            expect(glyph.contentTintColor == .black && host.accessibilityLabel() == L10n.pinPlace,
                   "a white tint gets a distinct dark foreground and a stable toggle name")
        } else {
            expect(false, "the presented pin has a foreground symbol")
        }
        showPin(false)
        expect(pin.ignoresMouseEvents && pin.contentView?.accessibilityPerformPress() == false,
               "a retiring pin is click-through before its animation ends")
        showPin(true)
        expect(pin.contentView?.accessibilityPerformPress() == true && pins == 2,
               "a re-presented pin accepts the next real action")
        pin.conceal()
        expect(pin.ignoresMouseEvents && pin.contentView?.accessibilityPerformPress() == false,
               "hard teardown also retires the action")

        let first = NSObject(), second = NSObject()
        var opened: [ObjectIdentifier] = []
        let strip = StashMergeStrip()
        strip.onClickSegment = { opened.append($0) }
        func presentSegment(_ member: NSObject) -> NSAccessibilityElement? {
            let segment = StashMergeSegmentModel(id: ObjectIdentifier(member), color: .white, material: .glass,
                title: "Synthetic", icon: nil, slotRect: CGRect(x: 2, y: 0, width: 5, height: 90), kind: .outerStrip)
            strip.present(StashMergeStripModel(windowFrame: rail, edge: .left, trackRect: segment.slotRect,
                hitRect: CGRect(origin: .zero, size: rail.size), segments: [segment], labelWindowFrame: rail,
                labelSegments: [segment], activeID: nil, hoveredID: nil, showsLabels: false))
            return strip.contentView?.accessibilityChildren()?.first as? NSAccessibilityElement
        }
        let old = presentSegment(first)
        expect(old?.accessibilityPerformPress() == true, "a current merged segment is operable")
        let replacement = presentSegment(second)
        expect(old?.accessibilityPerformPress() == false && replacement?.accessibilityPerformPress() == true,
               "a cached merged control never impersonates the new occupant of its slot")
        strip.orderOut(nil)
        expect(replacement?.accessibilityPerformPress() == false, "a dismissed group no longer owns input")
        let returned = presentSegment(first)
        expect(old !== returned && old?.accessibilityPerformPress() == false && returned?.accessibilityPerformPress() == true
            && opened == [ObjectIdentifier(first), ObjectIdentifier(second), ObjectIdentifier(first)],
               "a reappearing member gets a live control without reactivating its retired one")
        strip.orderOut(nil)
        marker.orderOut(nil)
        if failures > 0 { exit(1) }
        print("Native adapter checks passed (isolated storage and own AppKit controls).")
    }
}
