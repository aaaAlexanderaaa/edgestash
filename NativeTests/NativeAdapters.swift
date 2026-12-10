import AppKit
import ApplicationServices
import Combine
import EdgeStashLogic

@main struct NativeAdapters {
    @MainActor static func main() throws {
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

        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(
                URL(fileURLWithPath: home).resolvingSymlinksInPath().path + "/") else {
            fputs("Native preference checks require an isolated CFFIXED_USER_HOME.\n", stderr)
            exit(2)
        }
        checkSettingsPages(at: store("settings-pages")) { expect($0, $1) }
        checkGlobalShortcut(at: store("settings-shortcuts")) { expect($0, $1) }
        let appID = "test.synthetic"
        let retiredFlag = "mutedMultiWindowAdvice"
        let slot = StoredScreenSetSlot(windowNumber: 42, bundleID: appID, displayID: "display-a", edge: 0)
        let configuration = StoredScreenSet(fingerprint: .init(displayIDs: ["display-a"], relations: []),
                                            slots: [slot])
        let legacy: [String: Any] = [
            "version": 3, "approachWidth": 0, "approachHeight": 0, "transientMods": 1 << 20, "transientKey": 0,
            "languageID": 1, "apps": [appID: ["stashOn": true, "tint": "azure"]], retiredFlag: true,
            "rescues": try JSONSerialization.jsonObject(with: JSONEncoder().encode([record])),
            "screenSets": try JSONSerialization.jsonObject(with: JSONEncoder().encode([configuration]))
        ]
        func write(_ object: [String: Any], to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: url, options: .atomic)
        }
        func sibling(_ url: URL, _ name: String) -> URL { url.deletingLastPathComponent().appendingPathComponent(name) }
        let liveURL = PreferenceStore.fileURL
        try write(legacy, to: liveURL)
        let preferences = Preferences.shared
        checkFeatureLifecycle { expect($0, $1) }
        expect(preferences.gateSpanX == 0 && preferences.gateSpanY == 0,
               "zero hover buffers survive v3 hydration")
        let decodedLegacy = SettingsRepository.shared.document
        expect(!decodedLegacy.partiallyDecoded && decodedLegacy.diagnosticsRecorderEnabled != true,
               "a retired tip preference is not damage or a recorder opt-in")
        expect(decodedLegacy.captureScope == .selectedApps && decodedLegacy.excludedBundleIDs.isEmpty,
               "upgrading leaves passive drag opt-in, including for unconfigured apps")
        expect(preferences.rescueDossiers == [record],
               "a v3 rescue is recovered before ordinary settings are upgraded")
        expect(ScreenSetStore.shared.storedScreenSets == ScreenSetMemoryCoordinator.startingFresh([configuration]),
               "v3 configured screen sets survive hydration without reviving old window IDs")
        var facadeChanges = 0
        let facadeToken = preferences.objectWillChange.sink { facadeChanges += 1 }
        preferences.gateSpanX = 71
        expect(facadeChanges == 1, "changing a setting repaints the observing Settings view once")
        preferences.gateSpanX = 71
        expect(facadeChanges == 1, "writing the same setting does not repaint Settings again")
        facadeToken.cancel()
        let savedPreferences = SettingsRepository(at: liveURL).document
        expect(preferences.tintKey(for: appID) == "azure" && savedPreferences.apps[appID]?.tint == "azure"
            && savedPreferences.apps[appID]?.stashOn == true, "hydrating and saving preserves an enabled app and custom tint")
        expect(savedPreferences.languageID == 1 && RescueJournalStore(settingsURL: liveURL).records == [record]
            && savedPreferences.globalDefaults.gateSpanX == 71 && L10n.tabApps == "Apps",
               "ordinary Preferences saves preserve legacy language metadata and rescues with English copy")
        let migrated = try JSONSerialization.jsonObject(with: Data(contentsOf: liveURL)) as! [String: Any]
        expect(migrated["version"] as? Int == 4 && migrated["rescues"] == nil && migrated["screenSets"] == nil,
               "v4 ordinary settings contain neither runtime store")
        var chordChanges: [StoredDocumentV4] = []
        var changeDomains: [Set<PreferenceChangeDomain>] = []
        let token = NotificationCenter.default.publisher(for: PreferenceSignal.didChange)
            .sink { note in
                chordChanges.append(SettingsRepository(at: liveURL).document)
                changeDomains.append(note.userInfo?["domains"] as? Set<PreferenceChangeDomain> ?? [])
            }
        preferences.setTransientChord(modifiers: 1 << 19, keyCode: 11)
        let backup = sibling(liveURL, "store.previous.json")
        let beforeEdit = try JSONDecoder().decode(StoredDocumentV4.self, from: Data(contentsOf: backup))
        preferences.clearTransientChord()
        token.cancel()
        expect(beforeEdit.transientMods == 1 << 20 && beforeEdit.transientKey == 0
            && changeDomains == [[.shortcuts], [.shortcuts]] && chordChanges.count == 2
            && chordChanges[0].transientMods == 1 << 19 && chordChanges[0].transientKey == 11
            && chordChanges[1].transientMods == nil && chordChanges[1].transientKey == nil,
               "changing a chord publishes one shortcuts edit with the complete pair; its backup keeps the prior chord")

        let externalJournal = RescueJournalStore(settingsURL: liveURL)
        expect(externalJournal.saveRescues([], replacing: [record]), "simulate an independently changed rescue journal")
        expect(!preferences.upsertRescueDossier(record) && preferences.persistenceFailed
            && preferences.rescueDossiers == [record], "a rejected rescue save keeps the record and shows the warning")
        preferences.gateSpanX = 72
        expect(preferences.persistenceFailed, "ordinary settings success cannot hide a failed rescue save")
        expect(externalJournal.saveRescues([record], replacing: []) && preferences.upsertRescueDossier(record)
            && !preferences.persistenceFailed, "a successful rescue retry clears the warning")

        let damagedScope = store("damaged-capture-scope")
        try write(["version": 4, "captureScope": "allAppsExceptExcluded", "excludedBundleIDs": [appID, 7] as [Any],
                   "globalDefaults": ["material": "unknown", "gateSpanX": 321, "mergesStrips": false],
                   "apps": [appID: ["stashOn": true, "tint": "azure", "alpha": "invalid"]]], to: damagedScope)
        let partial = SettingsRepository(at: damagedScope).document
        expect(partial.partiallyDecoded && partial.excludedBundleIDs.contains(appID),
               "one malformed exclusion cannot enable capture for a known excluded app")
        expect(partial.globalDefaults.gateSpanX == 321 && !partial.globalDefaults.mergesStrips,
               "an unreadable default does not reset other appearance and interaction settings")
        expect(partial.apps[appID]?.stashOn == true && partial.apps[appID]?.tint == "azure",
               "one malformed optional profile setting cannot discard membership or tint")

        let repairedSets = store("repaired-screen-sets")
        try write([:], to: repairedSets)
        let setsFile = sibling(repairedSets, "screen-sets.json")
        try Data("invalid".utf8).write(to: setsFile)
        let missedSets = ScreenSetStore(settingsURL: repairedSets)
        try JSONEncoder().encode([configuration]).write(to: setsFile)
        let nextSet = StoredScreenSet(fingerprint: .init(displayIDs: ["display-b"], relations: []), slots: [])
        missedSets.storedScreenSets = [nextSet]
        let retainedSets = try JSONDecoder().decode([StoredScreenSet].self, from: Data(contentsOf: setsFile))
        expect(Set(retainedSets.map(\.fingerprint)) == [configuration.fingerprint, nextSet.fingerprint]
            && !missedSets.saveFailed && retainedSets.allSatisfy { $0.slots.isEmpty },
               "the first placement edit after a failed read preserves recovered configurations, not stale window IDs")

        let repairedSettings = store("repaired-settings")
        try write([:], to: repairedSettings)
        try Data("invalid".utf8).write(to: repairedSettings)
        let missedSettings = SettingsRepository(at: repairedSettings)
        try write(["version": 4, "apps": [appID: ["stashOn": true, "tint": "azure"]]], to: repairedSettings)
        expect(missedSettings.update { $0.languageID = 2 }
            && SettingsRepository(at: repairedSettings).document.apps[appID]?.stashOn == true,
               "a settings edit after an unreadable load preserves profiles that became readable")

        let url = store("independent")
        try write(legacy, to: url)
        let settings = SettingsRepository(at: url)
        let rescue = RescueJournalStore(settingsURL: url)
        let screenStore = ScreenSetStore(settingsURL: url)
        expect(rescue.records == [record] && screenStore.storedScreenSets.map(\.fingerprint) == [configuration.fingerprint],
               "both independent runtime stores hydrate the original v3 snapshot")
        expect(settings.update { $0.globalDefaults.gateSpanY = 44 }, "first ordinary edit upgrades the legacy document")
        let storedBytes = try Data(contentsOf: url)
        screenStore.storedScreenSets = [configuration]
        let storedAfter = try Data(contentsOf: url)
        let placements = try JSONDecoder().decode([StoredScreenSet].self,
            from: Data(contentsOf: sibling(url, "screen-sets.json")))
        expect(storedAfter == storedBytes && !screenStore.saveFailed && placements == [configuration],
               "runtime placement writes land in screen-sets.json without rewriting store.json")
        var labChanges: [Set<PreferenceChangeDomain>] = []
        let labToken = NotificationCenter.default.publisher(for: PreferenceSignal.didChange)
            .sink { note in
                guard (note.object as? SettingsRepository) === settings else { return }
                labChanges.append(note.userInfo?["domains"] as? Set<PreferenceChangeDomain> ?? [])
            }
        expect(settings.update { $0.enabledLabs["labs.example"] = true }
            && settings.update { $0.labConfigs["labs.example"] = .object(["item": .string("value")]) },
               "feature switches and payloads persist independently")
        labToken.cancel()
        expect(labChanges == [[.labs("labs.example")], [.labs("labs.example")]],
               "editing one lab never announces an app or unrelated engine change")
        let journal = sibling(url, "rescues.json")
        expect(rescue.saveRescues([record], replacing: [record]), "independent rescue journal acknowledges a write")
        let journalBytes = try Data(contentsOf: journal)
        var json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var apps = json["apps"] as! [String: [String: Any]]
        apps[appID]!["chordScope"] = "future-value"
        apps["invalid"] = ["stashOn": "not-a-bool"]
        json["apps"] = apps
        json["labConfigs"] = ["labs.healthy": ["values": [true, "s", NSNull()] as [Any]], "labs.broken": 1] as [String: Any]
        try write(json, to: url)
        let damaged = SettingsRepository(at: url)
        let recovered = damaged.document
        expect(recovered.partiallyDecoded && recovered.languageID == 1 && L10n.text("general.system") == "System",
               "partial corruption is marked without discarding legacy language metadata")
        expect(recovered.apps.count == 1 && recovered.apps[appID]?.chordScope == nil,
               "an unknown scope defaults independently; one malformed profile cannot erase valid apps")
        expect(recovered.labConfigs == ["labs.healthy": .object(["values": .array([.bool(true), .string("s"), .null])])],
               "a non-object lab namespace cannot erase another lab's nested JSON")
        expect(RescueJournalStore(settingsURL: url).records == [record],
               "partial settings decoding cannot discard rescue")
        expect(damaged.update { $0.languageID = 2 }
            && FileManager.default.fileExists(atPath: sibling(url, "store.damaged.json").path),
               "the damaged bytes are preserved before repaired settings replace them")
        let reloaded = SettingsRepository(at: url).document
        let journalAfter = try Data(contentsOf: journal)
        expect(reloaded.labConfigs == recovered.labConfigs && reloaded.apps == recovered.apps
            && !reloaded.partiallyDecoded && journalBytes == journalAfter,
               "a repaired settings round trip preserves healthy domains and never rewrites the rescue journal")
        try Data("broken JSON".utf8).write(to: url, options: .atomic)
        expect(RescueJournalStore(settingsURL: url).records == [record], "damaged settings cannot erase independent rescue")
        expect(rescue.saveRescues([record], replacing: [record]), "a valid journal remains writable with damaged settings")
        try Data("broken journal".utf8).write(to: journal, options: .atomic)
        let journalRecovery = RescueJournalStore(settingsURL: url)
        expect(journalRecovery.records == [record], "validated previous journal recovers damage")
        expect(journalRecovery.saveRescues([record], replacing: [record]), "valid recovery copy permits repair")
        expect(journalRecovery.saveRescues([], replacing: [record])
            && RescueJournalStore(settingsURL: url).records.isEmpty, "acknowledged empty journal overrides stale records")

        let redundant = store("latest-complete-copy")
        var secondRecord = record
        secondRecord.subject.windowNumber = 43
        let duplicate = RescueJournalStore(settingsURL: redundant)
        expect(duplicate.saveRescues([record], replacing: [])
            && duplicate.saveRescues([record, secondRecord], replacing: [record]),
               "both hidden windows have acknowledged rescue records")
        try Data("corrupt current".utf8).write(to: sibling(redundant, "rescues.json"))
        let fromBackup = RescueJournalStore(settingsURL: redundant)
        expect(fromBackup.records == [record, secondRecord], "recovery copy includes the newest hidden window")
        expect(!fromBackup.saveRescues([secondRecord], replacing: [])
            && RescueJournalStore(settingsURL: redundant).records == [record, secondRecord],
               "a process that missed a read cannot overwrite unobserved rescue records")
        let concurrent = store("concurrent-compare-and-save")
        let writers = (0..<2).map { _ in RescueJournalStore(settingsURL: concurrent) }
        let proposals = [record, secondRecord]
        let resultLock = NSLock()
        var acknowledgements: [RescueDossier] = []
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if writers[index].saveRescues([proposals[index]], replacing: []) {
                resultLock.lock(); acknowledgements.append(proposals[index]); resultLock.unlock()
            }
        }
        expect(acknowledgements.count == 1 && RescueJournalStore(settingsURL: concurrent).records == acknowledgements,
               "separate CAS writers acknowledge exactly one proposal; that complete record survives")

        let bad = store("unreadable-journal")
        try write(legacy, to: bad)
        try Data("bad".utf8).write(to: sibling(bad, "rescues.json"))
        let badJournal = RescueJournalStore(settingsURL: bad)
        expect(!badJournal.saveRescues([record], replacing: []), "an unreadable journal without backup blocks a hide")
        let unrelated = SettingsRepository(at: bad)
        _ = unrelated.update { $0.languageID = 2 }
        expect(badJournal.rescueSaveFailed, "an ordinary settings edit cannot erase an unresolved rescue failure")
        let preserved = try Data(contentsOf: sibling(bad, "rescues.json"))
        expect(preserved == Data("bad".utf8), "an unreadable rescue journal is not overwritten with assumed empty state")

        let legacyOnly = store("legacy-previous-only")
        try FileManager.default.createDirectory(at: legacyOnly.deletingLastPathComponent(), withIntermediateDirectories: true)
        let previousSettings = sibling(legacyOnly, "store.previous.json")
        try Data("damaged former settings".utf8).write(to: previousSettings)
        expect(!RescueJournalStore(settingsURL: legacyOnly).saveRescues([record], replacing: [])
            && !FileManager.default.fileExists(atPath: sibling(legacyOnly, "rescues.json").path),
               "an unreadable sole legacy copy is not an empty rescue set")
        try write(legacy, to: previousSettings)
        let previousOnly = RescueJournalStore(settingsURL: legacyOnly)
        expect(!previousOnly.saveRescues([], replacing: [])
            && previousOnly.saveRescues([record, secondRecord], replacing: [record]),
               "a readable legacy backup migrates using its actual rescue set")

        let locked = store("read-only")
        try write(legacy, to: locked)
        let directory = locked.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let readOnly = RescueJournalStore(settingsURL: locked)
        expect(!readOnly.saveRescues([record], replacing: [record]), "filesystem rejection cannot acknowledge a hide")
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        expect(RescueJournalStore(settingsURL: locked).records == [record], "failed migration preserves the original rescue")
        let blockedMain = store("failed-settings")
        try FileManager.default.createDirectory(at: blockedMain, withIntermediateDirectories: true)
        let failedMain = SettingsRepository(at: blockedMain)
        expect(!failedMain.update { $0.languageID = 2 }, "an invalid main-document path fails explicitly")
        try JSONEncoder().encode([record]).write(to: sibling(blockedMain, "rescues.json"))
        expect(RescueJournalStore(settingsURL: blockedMain).saveRescues([record], replacing: [record])
            && failedMain.lastSaveFailed, "rescue success cannot clear independent settings failure")
        expect(KeyGlyphs.label(for: 4) == "H" && KeyGlyphs.label(for: 5) == "G" && KeyGlyphs.label(for: 11) == "B",
               "physical G/H/B shortcuts display the correct ANSI labels")

        // Exercise the same assignment path as both Settings buttons.
        let chordOwner = "test.shortcut.owner"
        preferences.applyAppStash(bundleID: chordOwner, stashOn: true, tint: "azure")
        preferences.setChord(bundleID: chordOwner, modifiers: 1 << 19, keyCode: 5)
        preferences.setTransientChord(modifiers: 1 << 19, keyCode: 4)
        var savedChords: [AppChord] = []
        func assign(_ target: String, _ mods: UInt, _ key: UInt16) -> ChordComplaint? {
            assignShortcut(modifiers: mods, keyCode: key, targetID: target, document: SettingsRepository.shared.document,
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
        let parent = "labs.diagnostics", child = "labs.diagnostics.perfRecorder"
        let recorderSpecs = FeatureCatalog.specs.filter { $0.id == parent || $0.id == child }
        guard let recorderSpec = recorderSpecs.first(where: { $0.id == child }) else {
            fatalError("Missing performance-recorder leaf")
        }
        let menuHost = FeatureHost(specs: recorderSpecs, factories: [child: { PerfRecorderFeature(spec: recorderSpec) }],
            input: InputMonitorService(), presentation: PresentationHost(), snapshots: { _ in [] }, perform: { _ in },
            finishingMenuItems: { PerfRecorderFeature.finishingMenuItems() })
        let menu = delegate.makeStatusMenu()
        func updateMenu() {
            menuHost.reconcile(desired: SettingsRepository.shared.document.enabledLabs)
            delegate.refreshFeatureItems(in: menu, from: menuHost)
        }
        func visibleRecordingItems() -> [String] {
            menu.items.filter { !$0.isHidden && ($0.title == L10n.text("performance.start")
                || $0.title == L10n.text("performance.saveLast")) }.map(\.title)
        }
        updateMenu()
        expect(!preferences.diagnosticsRecorderEnabled && visibleRecordingItems().isEmpty
            && menu.items.filter { $0.isSeparatorItem && !$0.isHidden }.count == 1,
               "a default menu has no recorder controls or recorder separator")
        SettingsRepository.shared.update { $0.enabledLabs[parent] = true; $0.enabledLabs[child] = true }
        updateMenu()
        expect(SettingsRepository(at: liveURL).document.diagnosticsRecorderEnabled == true
            && visibleRecordingItems() == [L10n.text("performance.start")],
               "opt-in survives a settings save and exposes Start")
        let startItem = menu.items.first { $0.title == L10n.text("performance.start") }
        let retainedTarget = startItem?.target as? NSObject, retainedAction = startItem?.action
        SettingsRepository.shared.update { $0.enabledLabs[parent] = false }
        updateMenu()
        if let retainedTarget, let retainedAction { _ = retainedTarget.perform(retainedAction) }
        expect(preferences.diagnosticsRecorderEnabled && visibleRecordingItems().isEmpty
            && PerformanceRecordingController.shared.phase == .idle,
               "turning off the parent invalidates retained Start while preserving the desired child")
        preferences.diagnosticsRecorderEnabled = false
        updateMenu()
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

private final class LifecycleFeature: EdgeStashFeature {
    let spec: FeatureSpec
    var context: EngineFeatureContext?

    init(_ spec: FeatureSpec) { self.spec = spec }

    @MainActor func activate(in context: EngineFeatureContext) {
        self.context = context
        _ = context.subscribeInput { _ in context.send(.expandAll) }
        _ = context.registerHotkey(AppChord(mods: NSEvent.ModifierFlags.option.rawValue, key: 7)) {
            context.send(.expandAll)
        }
        _ = context.schedule(after: 3_600) { context.send(.expandAll) }
        _ = context.present(PresentationIntent(surfaceID: .hoverRoster, frame: .zero, content: NSView()))
    }

    @MainActor func deactivate() {
        // An already queued operation cannot reach the engine, even inside teardown.
        context?.send(.expandAll)
        context = nil
    }
}

@MainActor private func checkFeatureLifecycle(_ expect: (Bool, String) -> Void) {
    let spec = FeatureSpec(id: "test.lifecycle", titleKey: "test.title", summaryKey: "test.summary",
                           maturity: .lab, defaultEnabled: false)
    var commands = 0, creations = 0, shown = 0, dismissed = 0
    weak var active: LifecycleFeature?
    let surfaces = PresentationHost(presentSurface: { _ in
        shown += 1
        return { dismissed += 1 }
    })
    let host = FeatureHost(specs: [spec], factories: [spec.id: {
        let feature = LifecycleFeature(spec)
        creations += 1
        active = feature
        return feature
    }], input: InputMonitorService(), presentation: surfaces, snapshots: { _ in [] }, perform: { _ in
        commands += 1
    })
    host.reconcile(desired: [:])
    expect(creations == 0, "a disabled feature is not instantiated")
    var firstCallback: (() -> Void)?
    var latestGeneration: UInt64 = 0
    for pair in 0..<20 {
        for turn in 0..<2 {
            host.reconcile(desired: [spec.id: true])
            guard let context = active?.context else {
                expect(false, "a checked feature is activated synchronously")
                return
            }
            expect(context.isCurrent && context.activationGeneration > latestGeneration,
                   "every activation receives a new current generation")
            latestGeneration = context.activationGeneration
            expect(host.activeFeatureCount == 1 && host.resourceCount(for: .input) == 1
                && host.resourceCount(for: .hotkey) == 1 && host.resourceCount(for: .timer) == 1
                && host.resourceCount(for: .presentation) == 1 && surfaces.activeTokenCount == 1,
                   "all four resource types belong to the active generation")
            let shortcutRows = host.activeLabShortcuts
            expect(shortcutRows.count == 1 && shortcutRows.first?.id == spec.id
                && shortcutRows.first?.chords == [AppChord(mods: NSEvent.ModifierFlags.option.rawValue, key: 7)],
                   "Shortcuts lists only the chord registered by an active Lab")
            let before = commands
            if pair == 0 && turn == 0 { firstCallback = { context.send(.expandAll) } }
            else {
                firstCallback?()
                expect(commands == before, "a delayed first-generation callback cannot affect a reactivated feature")
            }
            context.send(.expandAll)
            expect(commands == before + 1, "the current generation can send a command")
            host.reconcile(desired: [spec.id: false])
            expect(host.activeLabShortcuts.isEmpty, "a revoked Lab disappears from Shortcuts")
            expect(!context.isCurrent && commands == before + 1,
                   "generation is invalid before the synchronous deactivation hook")
            expect(active == nil && host.activeFeatureCount == 0 && host.resourceCount(for: .input) == 0
                && host.resourceCount(for: .hotkey) == 0 && host.resourceCount(for: .timer) == 0
                && host.resourceCount(for: .presentation) == 0 && surfaces.activeTokenCount == 0,
                   "turning a feature off releases the instance, subscriptions, hotkey, timer and surface")
        }
    }
    let other = PresentationHost(presentSurface: { _ in {} })
    let intent = PresentationIntent(surfaceID: .hoverRoster, frame: .zero, content: NSView())
    let a = other.present(intent: intent)
    let separate = PresentationHost(presentSurface: { _ in {} })
    let b = separate.present(intent: intent)
    separate.dismiss(token: a)
    expect(separate.isActive(b), "a token from another host cannot close the same surface in this host")
    other.dismiss(token: a)
    separate.dismiss(token: b)

    var countAfterNestedShutdown = -1
    var interrupted: FeatureHost!
    let reentrant = PresentationHost(presentSurface: { _ in
        interrupted.shutdown()
        countAfterNestedShutdown = interrupted.presentation.activeTokenCount
        return {}
    })
    interrupted = FeatureHost(specs: [spec], factories: [spec.id: { LifecycleFeature(spec) }],
        input: InputMonitorService(), presentation: reentrant, snapshots: { _ in [] }, perform: { _ in })
    interrupted.reconcile(desired: [spec.id: true])
    expect(countAfterNestedShutdown == 0, "turning off during presentation synchronously invalidates the incoming token")
    expect(reentrant.activeTokenCount == 0 && interrupted.activeFeatureCount == 0,
           "turning off inside an AppKit presentation callback leaves no feature or surface")
    interrupted = nil

    let before = commands
    firstCallback?()
    expect(commands == before && creations == 40 && shown == 40 && dismissed == shown,
           "twenty on-off-on-off cycles leave no active surface or callable stale generation")
}


@MainActor private func checkSettingsPages(at url: URL, expect: (Bool, String) -> Void) {
    let repo = SettingsRepository(at: url)
    let general = GeneralSettingsModel(repository: repo)
    let apps = AppsSettingsModel(repository: repo)
    let id = "test.synthetic.editor"
    expect(SettingsTab.primary.map(\.displayName) == ["General", "Apps", "Displays", "Shortcuts", "Labs"],
           "About stays in the footer, outside the five primary destinations")
    expect(SettingsTab.allCases.filter(\.supportsEdgeHaloPreview) == [.displays],
           "only Displays permits an edge preview")
    for tab in SettingsTab.allCases {
        expect(HaloPreviewPolicy.shouldForgetTarget(settingsTabIsBehavior: tab.supportsEdgeHaloPreview,
                                                    settingsWindowVisible: true) == (tab != .displays)
            && HaloPreviewPolicy.shouldForgetTarget(settingsTabIsBehavior: tab.supportsEdgeHaloPreview,
                                                   settingsWindowVisible: false),
               "leaving Displays or losing visibility clears the halo")
    }
    apps.setListed(true, for: id)
    expect(general.captureScope == .selectedApps && apps.isListed(id) && apps.usesGlobalAppearance(for: id)
        && repo.document.apps[id]?.appearance == nil && repo.document.apps[id]?.tint == nil,
           "one click opts an app in without seeding appearance overrides")
    general.setting(\.material).wrappedValue = .prism
    general.setting(\.tint).wrappedValue = "amber"
    general.setting(\.motion).wrappedValue = .fade
    expect(apps.material(for: id) == .prism && apps.tint(for: id) == "amber" && apps.motion(for: id) == .fade,
           "an enabled app inherits live global material, tint and motion")
    general.captureScope = .allAppsExceptExcluded
    expect(apps.scope == .allAppsExceptExcluded && !apps.isListed(id), "scope mode changes immediately in Apps")
    apps.setListed(true, for: id)
    let other = AppsSettingsModel(repository: SettingsRepository(at: url))
    expect(other.scope == .allAppsExceptExcluded && other.isListed(id), "exclusions and mode survive reload")
    general.captureScope = .selectedApps
    expect(apps.isListed(id) && repo.document.excludedBundleIDs.contains(id),
           "selected membership and exclusion list are independent across scope switches")
    apps.setUsesGlobalAppearance(false, for: id)
    general.setting(\.tint).wrappedValue = "moss"
    expect(apps.tint(for: id) == "amber", "explicit appearance overrides stop following global defaults")
    apps.setEdges("left", for: id)
    apps.setUsesGlobalAppearance(true, for: id)
    apps.setAppearance(for: id, tint: "rose")
    expect(apps.tint(for: id) == "moss" && apps.edgeOverride(for: id) == "left",
           "restoring inheritance drops stale editor changes without erasing other app settings")
}

@MainActor private func checkGlobalShortcut(at url: URL, expect: (Bool, String) -> Void) {
    let settings = SettingsRepository(at: url)
    let model = ShortcutsSettingsModel(settings: settings, host: nil)
    let chord = AppChord(mods: NSEvent.ModifierFlags.option.rawValue, key: 28)
    expect(settings.document.expandAllChord == nil, "Expand All ships with no shortcut")
    model.setExpandAll(chord)
    expect(SettingsRepository(at: url).document.expandAllChord == chord, "the optional global shortcut persists")
    var didSave = false
    let conflict = assignShortcut(modifiers: chord.mods, keyCode: chord.key, targetID: transientChordTarget,
                                  document: settings.document, appEntries: [], save: { _, _ in didSave = true })
    expect(!didSave && conflict == .taken(L10n.text("menu.expandAll")),
           "an app or global shortcut cannot silently shadow Expand All")
    model.setExpandAll(nil)
    let lab = assignShortcut(modifiers: chord.mods, keyCode: chord.key, targetID: expandAllChordTarget,
                             document: settings.document, appEntries: [],
                             activeLabs: [(id: "synthetic", titleKey: "tab.labs", chords: [chord])],
                             save: { _, _ in didSave = true })
    expect(!didSave && lab == .taken(L10n.text("tab.labs")),
           "an active Lab shortcut cannot be assigned to Expand All")
    let listed = "test.selected", excepted = "test.unselected"
    settings.update {
        $0.apps[listed] = AppStashProfile(stashOn: true)
        $0.apps[excepted] = AppStashProfile(stashOn: false)
        $0.apps[listed]?.chord = chord
        $0.apps[excepted]?.chord = chord
        $0.excludedBundleIDs = [listed]
        $0.captureScope = .allAppsExceptExcluded
    }
    expect(!settings.document.admitsAppShortcut(listed) && settings.document.admitsAppShortcut(excepted),
           "keyboard routing admits all except exclusions, not the old selected list")
    let spec = FeatureSpec(id: "test.chord", titleKey: "tab.labs", summaryKey: "tab.labs.summary",
                           maturity: .lab, defaultEnabled: true)
    let key = AppChord(mods: NSEvent.ModifierFlags.option.rawValue, key: 7)
    let host = FeatureHost(specs: [spec], factories: [spec.id: { LifecycleFeature(spec) }],
        input: InputMonitorService(), presentation: PresentationHost(presentSurface: { _ in {} }),
        snapshots: { _ in [] }, perform: { _ in }, settings: settings)
    host.reconcile(desired: [:])
    model.setExpandAll(key)
    expect(host.activeLabShortcuts.isEmpty, "a core-owned chord is not advertised as an active Lab shortcut")
    model.setExpandAll(nil)
    expect(host.activeLabShortcuts.first?.chords == [key], "a Lab chord returns when the core reservation clears")
    host.shutdown()
    settings.update { $0.captureScope = .selectedApps }
    expect(settings.document.admitsAppShortcut(listed) && !settings.document.admitsAppShortcut(excepted)
        && settings.document.apps[excepted]?.chord == chord, "switching scope preserves a dormant shortcut")
}
