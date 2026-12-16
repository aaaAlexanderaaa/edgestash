import AppKit
import ApplicationServices
import Combine
import SwiftUI
import EdgeStashLogic

@main struct NativeAdapters {
    @MainActor static func main() throws {
        if CommandLine.arguments.dropFirst().first == LiveWindowServer.helperArgument {
            LiveWindowServer.runHelper()
            return
        }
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
        L10n.shared.configureForTesting(preference: .en, preferredLanguages: ["en-US"])
        checkSettingsPages(at: store("settings-pages")) { expect($0, $1) }
        checkGlobalShortcut(at: store("settings-shortcuts")) { expect($0, $1) }
        let appID = "test.synthetic"
        let retiredFlag = "mutedMultiWindowAdvice"
        let slot = StoredScreenSetSlot(windowNumber: 42, bundleID: appID, displayID: "display-a", edge: 0)
        let configuration = StoredScreenSet(fingerprint: .init(displayIDs: ["display-a"], relations: []),
                                            slots: [slot])
        let legacy: [String: Any] = [
            "version": 3, "approachWidth": 0, "approachHeight": 0, "transientMods": 1 << 20, "transientKey": 0,
            "languageID": 1, "advisedStripOverload": true, "ghosts": ["stale"],
            "apps": [appID: ["stashOn": true, "tint": "azure"]], retiredFlag: true,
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
        checkLocalization(preferences: preferences, liveURL: liveURL) { expect($0, $1) }
        L10n.shared.configureForTesting(preference: .en, preferredLanguages: ["en-US"])
        checkFeatureLifecycle { expect($0, $1) }
        checkFullCatalog(at: store("catalog-lifecycle")) { expect($0, $1) }
        checkCaptureLabs(at: store("capture-labs")) { expect($0, $1) }
        checkPocketGeometry(at: store("pocket-geometry")) { expect($0, $1) }
        checkRosterLabs { expect($0, $1) }
        checkMenuBarCenter { expect($0, $1) }
        checkQuickRecall(at: store("quick-recall")) { expect($0, $1) }
        checkInteractionLabs(at: store("interaction-labs")) { expect($0, $1) }
        checkSpringPortal(at: store("spring-portal")) { expect($0, $1) }
        checkSpatialDecks(at: store("spatial-decks")) { expect($0, $1) }
        checkShakePocket(at: store("shake-pocket")) { expect($0, $1) }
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
        expect(RescueJournalStore(settingsURL: liveURL).records == [record]
            && savedPreferences.globalDefaults.gateSpanX == 71 && L10n.tabApps == "Apps",
               "ordinary Preferences saves preserve rescues and active English copy")
        let migrated = try JSONSerialization.jsonObject(with: Data(contentsOf: liveURL)) as! [String: Any]
        expect(migrated["version"] as? Int == 4 && migrated["rescues"] == nil && migrated["screenSets"] == nil
            && migrated["languageID"] == nil && migrated["advisedStripOverload"] == nil && migrated["ghosts"] == nil,
               "v4 ordinary settings drop retired dead fields and contain neither runtime store")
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
        expect(missedSettings.update { $0.globalDefaults.revealDelayMS = 250 }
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
        expect(recovered.partiallyDecoded && L10n.text("general.system") == "System",
               "partial corruption is marked without discarding localized copy lookup")
        expect(recovered.apps.count == 1 && recovered.apps[appID]?.chordScope == nil,
               "an unknown scope defaults independently; one malformed profile cannot erase valid apps")
        expect(recovered.labConfigs == ["labs.healthy": .object(["values": .array([.bool(true), .string("s"), .null])])],
               "a non-object lab namespace cannot erase another lab's nested JSON")
        expect(RescueJournalStore(settingsURL: url).records == [record],
               "partial settings decoding cannot discard rescue")
        expect(damaged.update { $0.globalDefaults.revealDelayMS = 250 }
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
        _ = unrelated.update { $0.globalDefaults.revealDelayMS = 250 }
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
        expect(!failedMain.update { $0.globalDefaults.revealDelayMS = 250 }, "an invalid main-document path fails explicitly")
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

        // Only windows owned by this test and its isolated helper.
        _ = NSApplication.shared
        checkLiveWindowSurface { expect($0, $1) }
        try LiveWindowServer.check { expect($0, $1) }
        checkClampedFallbackPersistence(at: store("clamped-fallback")) { expect($0, $1) }
        let delegate = AppDelegate()
        let parent = "labs.diagnostics", child = "labs.diagnostics.perfRecorder"
        let recorderSpecs = FeatureCatalog.allSpecs.filter { $0.id == parent || $0.id == child }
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
        expect(!marker.hidesOnDeactivate, "the marker stays visible when another app is active")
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
        expect(!pin.hidesOnDeactivate, "the pin stays visible when another app is active")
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
        expect(!strip.hidesOnDeactivate, "the strip stays visible when another app is active")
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

    private let wrapped: (any EdgeStashFeature)?
    init(_ spec: FeatureSpec, wrapping wrapped: (any EdgeStashFeature)? = nil) {
        self.spec = spec
        self.wrapped = wrapped
    }

    @MainActor func activate(in context: EngineFeatureContext) {
        self.context = context
        wrapped?.activate(in: context)
        _ = context.subscribeInput { _ in context.send(.expandAll) }
        _ = context.registerHotkey(AppChord(mods: NSEvent.ModifierFlags.option.rawValue, key: 7)) {
            context.send(.expandAll)
        }
        _ = context.schedule(after: 3_600) { context.send(.expandAll) }
        _ = context.present(PresentationIntent(surfaceID: .hoverRoster, frame: .zero, content: NSView()))
    }

    @MainActor func deactivate() {
        wrapped?.deactivate()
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


@MainActor private func checkFullCatalog(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let specs = FeatureCatalog.allSpecs
    guard case .success = FeatureTreePolicy.validate(specs: specs) else {
        expect(false, "the full feature catalog has unique IDs, resolved dependencies and no cycles"); return
    }
    let branches = ["labs.capture", "labs.recall", "labs.interactions", "labs.workspaces", "labs.diagnostics"]
    let labs = specs.filter { $0.maturity == .lab }
    let leaves = Set(labs.filter { $0.parentID != nil }.map(\.id))
    expect(Set(labs.filter { $0.parentID == nil }.map(\.id)) == Set(branches) && leaves.count == 15,
           "all five Labs branches and fifteen implementations are present")

    let settings = SettingsRepository(at: url), gate = EnvironmentGate(), displays = DisplayEnvironment()
    let input = InputMonitorService(sources: .init(tap: { _ in .init(enable: {}, remove: {}) },
        fallback: { _ in {} }, pointer: { _ in {} }, flags: { 0 }, secure: { false }))
    let inventory = WindowInventoryService(services: .live, environmentGate: gate, settings: settings)
    let seam = SeamApproachController(inventory: inventory, input: input, displays: displays, environmentGate: gate)
    let catalog = FeatureCatalog.factories(inventory: inventory, seam: seam, clock: RosterTestClock(), claimShake: {})
    expect(Set(catalog.keys) == leaves.union([FeatureCatalog.coreMerge.id]),
           "each Labs implementation has a production factory and branches have none")

    var outstanding: [() -> Bool] = []
    weak var witness: LifecycleFeature?
    var observed = catalog
    for (id, make) in catalog where leaves.contains(id) {
        observed[id] = {
            let feature = make()
            outstanding.append { [weak feature] in feature != nil }
            guard id == FeatureCatalog.directionalThrow.id else { return feature }
            // Give a real activation four outstanding leases without showing a panel or delivering system input.
            let probe = LifecycleFeature(feature.spec, wrapping: feature)
            witness = probe
            return probe
        }
    }
    var shown = 0, closed = 0, commands = 0
    let surfaces = PresentationHost(presentSurface: { _ in shown += 1; return { closed += 1 } })
    let host = FeatureHost(specs: specs, factories: observed, input: input, presentation: surfaces,
        snapshots: { _ in [] }, perform: { _ in commands += 1 }, settings: settings, displays: displays)
    let model = LabsSettingsModel(host: host)
    let kinds: [FeatureHost.ResourceKind] = [.input, .hotkey, .timer, .presentation]
    func setAll(_ enabled: Bool) {
        settings.update { document in for lab in labs { document.enabledLabs[lab.id] = enabled } }
        host.reconcile(desired: settings.document.enabledLabs)
    }
    defer { host.shutdown() }
    setAll(false)
    expect(outstanding.isEmpty && host.isActive(FeatureCatalog.coreMerge.id), "all Labs OFF instantiates only core")
    for _ in 0..<2 {
        setAll(true)
        expect(leaves.allSatisfy(host.isActive), "every registered Lab activates together")
        guard let old = witness?.context else { expect(false, "full catalog activated the observed Lab"); return }
        expect(kinds.allSatisfy { old.resourceCount(for: $0) > 0 } && surfaces.activeTokenCount == 1,
               "the real activation begins with all four kinds of recoverable work outstanding")
        for branch in branches {
            model.setDesired(false, for: branch)
            host.reconcile(desired: settings.document.enabledLabs)
            let stored = SettingsRepository(at: url).document.enabledLabs
            expect(stored[branch] == false && leaves.allSatisfy { stored[$0] == true },
                   "\(branch) OFF preserves every child's stored desired state")
            expect(leaves.allSatisfy { host.isActive($0) == !$0.hasPrefix(branch + ".") },
                   "\(branch) OFF retires precisely its descendants, including nested children")
            model.setDesired(true, for: branch)
            host.reconcile(desired: settings.document.enabledLabs)
            expect(leaves.allSatisfy(host.isActive), "\(branch) ON restores the whole branch from persisted choices")
        }
        setAll(false)
        let count = commands
        old.send(.expandAll)
        expect(outstanding.allSatisfy { !$0() } && witness == nil && host.activeFeatureCount == 1 &&
               host.isActive(FeatureCatalog.coreMerge.id), "all real Lab instances were released while core stayed active")
        expect(!old.isCurrent && commands == count && kinds.allSatisfy {
            old.resourceCount(for: $0) == 0 && host.resourceCount(for: $0) == 0
        } && shown == closed && surfaces.activeTokenCount == 0,
               "all-Labs OFF revokes the retired context, dismisses surfaces and leaves no input, hotkeys or timers")
    }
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

@MainActor private func checkCaptureLabs(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let pocket = FeatureCatalog.insetPocket, throwing = FeatureCatalog.directionalThrow
    let settings = SettingsRepository(at: url)
    let shift = NSEvent.ModifierFlags.shift.rawValue, mods = NSEvent.ModifierFlags.command.rawValue
    func chord(_ key: Int64) -> RawJSONObject {
        .object(["key": .integer(key), "mods": .integer(Int64(mods))])
    }
    settings.update { $0.labConfigs[throwing.id] = .object(["throwLeft": chord(7), "throwRight": chord(8)]) }

    var flags: UInt = 0, signal: ((InputMonitorService.Signal) -> Void)?
    var move: ((CGPoint) -> Void)?, installs = 0, removals = 0
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink
        return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in { } }, pointer: { sink in
        installs += 1
        move = sink
        return { removals += 1; move = nil }
    }, flags: { flags }, secure: { false }))
    func emit(_ event: InputMonitorService.Event, _ modifiers: UInt) {
        flags = modifiers
        signal?(.input(event, modifiers))
    }
    func key(_ code: UInt16) { emit(.keyDown(code, mods, 1), mods) }
    // Motion coalesces onto the main queue. Drain the queued delivery, not a guessed delay.
    func drainMotion() {
        var drained = false
        DispatchQueue.main.async { drained = true }
        while !drained { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
    }

    let display = DisplayGeometry(id: "test.display", frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    let initial = CGRect(x: 130, y: 120, width: 350, height: 250)
    let down = CGPoint(x: 170, y: 140), near = CGPoint(x: 32, y: 140)
    var window = initial, opened = 0, closed = 0, edges: [DisplayEdge] = []
    let surfaces = PresentationHost(presentSurface: { intent in
        if case let .panel(frame, ignores, acceptsKey) = intent.placement {
            expect(intent.surfaceID == .insetPocket && frame.width == InsetPocketPolicy.pocketWidth && ignores && !acceptsKey,
                   "the capture pocket uses the click-through, nonactivating 44-point surface")
        } else { expect(false, "the capture pocket is not a popover") }
        opened += 1
        return { closed += 1 }
    })
    var observedContext: EngineFeatureContext?
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        throwing.id: { DirectionalThrowFeature(spec: throwing) },
        pocket.id: { InsetPocketFeature(spec: pocket, modifierFlags: { context in
            observedContext = context
            return context.modifierFlags
        }, lockDrag: { _ in
            .init(display: display, enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                  initialFrame: window, currentFrame: { window }, panelFrame: { $0 },
                  commit: { edge, context in context.send(.stashFocusedWindow(edge: edge, oneOff: true)) })
        }) }
    ], input: input, presentation: surfaces, snapshots: { _ in [] }, perform: { command in
        if case let .stashFocusedWindow(edge?, true, nil) = command { edges.append(edge) }
        else { expect(false, "capture Labs emit only the selected one-off stash command") }
    }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: [:])
    expect(host.activeFeatureCount == 2 && host.resourceCount(for: .hotkey) == 2 && installs == 0,
           "the two capture Labs restore configured chords without an idle movement monitor")
    key(7); key(8)
    expect(edges == [.left, .right], "throw shortcuts route the focused window to their respective edges")
    settings.update { $0.labConfigs[throwing.id] = .object(["throwRight": chord(9)]) }
    host.handle(.preferencesChanged([.labs(throwing.id)]))
    key(7); key(8); key(9)
    expect(edges == [.left, .right, .right] && host.resourceCount(for: .hotkey) == 1,
           "changing throw shortcuts revokes both prior bindings without cycling the feature")

    emit(.leftDown(down, 2), 0)
    emit(.leftUp(near, 3), 0)
    expect(installs == 0 && opened == 0, "ordinary drag takes no pocket movement or presentation lease")
    func showPocket() {
        window = initial
        emit(.flagsChanged(56, shift, 4), shift)
        emit(.leftDown(down, 5), shift)
        window.origin.x = -8
        move?(near)
        drainMotion()
        expect(move != nil && surfaces.activeTokenCount == 1, "Shift-drag presents one pocket via the host")
    }
    showPocket()
    emit(.leftUp(near, 6), shift)
    expect(edges == [.left, .right, .right, .left] && move == nil && surfaces.activeTokenCount == 0,
           "releasing inside commits once, dismisses the surface, and drops movement immediately")
    showPocket()
    emit(.flagsChanged(56, 0, 7), 0)
    emit(.leftUp(near, 8), 0)
    expect(edges.count == 4 && move == nil && surfaces.activeTokenCount == 0,
           "Shift-up cancels a visible pocket before the later mouse-up")
    showPocket()
    let oldMotion = move, retired = observedContext
    host.reconcile(desired: ["labs.capture": false])
    expect(input.modifierFlags == shift && retired?.modifierFlags == 0,
           "a revoked pocket context cannot read the still-held broker modifier")
    expect(host.activeFeatureCount == 0 && host.resourceCount(for: .input) == 0
        && host.resourceCount(for: .hotkey) == 0 && host.resourceCount(for: .timer) == 0
        && host.resourceCount(for: .presentation) == 0 && surfaces.activeTokenCount == 0
        && move == nil && installs == removals && opened == closed,
           "disabling Capture retires both real children and all motion, hotkey and panel resources")
    oldMotion?(near); emit(.leftUp(near, 9), shift); key(9); drainMotion()
    expect(edges.count == 4 && opened == closed && settings.document.apps.isEmpty,
           "retired callbacks cannot capture, reopen a pocket, or add an app to the whitelist")

    emit(.flagsChanged(56, shift, 10), shift) // Held before the new feature generation subscribes.
    host.reconcile(desired: [:])
    window = initial
    emit(.leftDown(down, 11), shift)
    window.origin.x = -8
    move?(near)
    drainMotion()
    expect(move != nil && surfaces.activeTokenCount == 1 && observedContext?.modifierFlags == shift,
           "first mouse-down reads Shift already held before activation, without another flags event")
    emit(.keyDown(53, shift, 12), shift)
    emit(.leftUp(near, 13), shift)
    expect(move == nil && opened == closed && edges.count == 4,
           "Escape cancels that pocket before release without a stash")
    window = initial
    emit(.leftDown(down, 14), shift)
    window.origin.x = -8
    move?(near)
    emit(.leftUp(near, 15), shift)
    drainMotion()
    expect(edges.count == 5 && edges.last == .left && move == nil && opened == closed,
           "a fast Shift-drag released in the pocket does not depend on an earlier coalesced motion callback")

    // Leaving the 8-52pt pocket band and re-entering must keep the Shift-drag alive and commit on release.
    window = initial
    emit(.leftDown(down, 16), shift)
    window.origin.x = 60
    move?(CGPoint(x: 120, y: 140)) // Outside pocket band -> preview stays visible, does not cancel
    drainMotion()
    expect(move != nil && surfaces.activeTokenCount == 1,
           "Shift-drag immediately shows a visible pocket preview even before cursor enters 8-52pt")
    window.origin.x = -8
    move?(near)
    drainMotion()
    move?(CGPoint(x: 120, y: 140)) // Wobble out of the band
    drainMotion()
    move?(near) // Re-enter the band
    drainMotion()
    emit(.leftUp(near, 17), shift)
    expect(edges.count == 6 && edges.last == .left && move == nil && opened == closed,
           "wobbling out of the 8-52pt pocket and re-entering commits cleanly without cancelling the gesture")

    // Mid-drag Shift press (start dragging normally, press Shift mid-drag) reveals the pocket immediately.
    host.shutdown()
    var livePointer = CGPoint(x: 170, y: 140)
    var committedDisplays: [(DisplayEdge, String)] = []
    let displayB = DisplayGeometry(id: "test.display.b", frame: CGRect(x: 800, y: 0, width: 800, height: 600))
    let multiHost = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        pocket.id: { InsetPocketFeature(spec: pocket, modifierFlags: { $0.modifierFlags },
            currentPointer: { livePointer },
            lockDrag: { _ in
                .init(display: display, enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                      initialFrame: window, currentFrame: { window },
                      resolveScreen: { pt in
                          let target = pt.x >= 800 ? displayB : display
                          return InsetPocketPolicy.ScreenContext(
                              display: target,
                              enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                              dockEdge: nil
                          )
                      },
                      panelFrame: { $0 },
                      commitOnDisplay: { edge, displayID, _ in committedDisplays.append((edge, displayID)) })
            }) }
    ], input: input, presentation: surfaces, snapshots: { _ in [] }, perform: { _ in }, settings: settings)
    defer { multiHost.shutdown() }
    multiHost.reconcile(desired: [:])
    window = initial
    emit(.flagsChanged(56, 0, 18), 0)
    emit(.leftDown(down, 19), 0)
    window.origin.x = 1280
    livePointer = CGPoint(x: 1570, y: 140) // Inside display B's right 8-52pt band (1548..1592)
    emit(.flagsChanged(56, shift, 20), shift)
    expect(surfaces.activeTokenCount == 1,
           "pressing Shift mid-drag evaluates the current pointer and presents the pocket immediately")
    emit(.leftUp(livePointer, 21), shift)
    expect(committedDisplays.count == 1 && committedDisplays[0].0 == .right && committedDisplays[0].1 == "test.display.b",
           "multi-display Shift-drag resolves and commits on the destination display")

    // Transient nil bounds read during drag preserves the gesture; process termination cancels it.
    multiHost.shutdown()
    var transientAlive = true
    var transientFrame: CGRect? = initial
    var transientCommits: [(DisplayEdge, String)] = []
    let resilientHost = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        pocket.id: { InsetPocketFeature(spec: pocket, modifierFlags: { $0.modifierFlags },
            currentPointer: { livePointer },
            lockDrag: { _ in
                .init(display: display, enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                      initialFrame: initial, isAlive: { transientAlive }, currentFrame: { transientFrame },
                      resolveScreen: { pt in
                          let target = pt.x >= 800 ? displayB : display
                          return InsetPocketPolicy.ScreenContext(
                              display: target,
                              enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                              dockEdge: nil
                          )
                      },
                      panelFrame: { $0 },
                      commitOnDisplay: { edge, displayID, _ in transientCommits.append((edge, displayID)) })
            }) }
    ], input: input, presentation: surfaces, snapshots: { _ in [] }, perform: { _ in }, settings: settings)
    defer { resilientHost.shutdown() }
    resilientHost.reconcile(desired: [:])
    transientFrame = initial
    emit(.leftDown(down, 22), shift)
    transientFrame = CGRect(x: -8, y: 90, width: 440, height: 500)
    move?(near)
    drainMotion()
    transientFrame = nil // Single-frame CGWindowList miss
    move?(near)
    drainMotion()
    expect(surfaces.activeTokenCount == 1, "a single transient nil bounds read does not cancel the active Shift-drag")
    emit(.leftUp(near, 23), shift)
    expect(transientCommits.count == 1 && transientCommits[0].0 == .left,
           "Shift-drag still commits after a transient nil bounds read")
    transientFrame = initial
    emit(.leftDown(down, 24), shift)
    transientAlive = false
    move?(near)
    drainMotion()
    expect(surfaces.activeTokenCount == 0, "process termination immediately cancels the active Shift-drag")

}

private final class RosterTestClock: ClockPort {
    var uptime: TimeInterval = 0
    var now: Date { Date(timeIntervalSince1970: uptime) }
    private var pending: [(TimeInterval, DispatchWorkItem)] = []
    private(set) var lastDelivery: (() -> Void)?
    func asyncMain(_ work: @escaping () -> Void) { work() }
    func scheduleMain(after delay: TimeInterval, _ work: @escaping () -> Void) -> AnyObject {
        lastDelivery = work
        let item = DispatchWorkItem(block: work)
        pending.append((uptime + delay, item))
        return item
    }
    func advance(milliseconds: Int) {
        uptime += Double(milliseconds) / 1_000
        let ready = pending.filter { $0.0 <= uptime + 1e-8 }
        pending.removeAll { $0.0 <= uptime + 1e-8 }
        for (_, item) in ready where !item.isCancelled { item.perform() }
    }
}

@MainActor private func checkRosterLabs(expect: @escaping (Bool, String) -> Void) {
    let roster = FeatureCatalog.hoverRoster, alias = FeatureCatalog.sessionAlias
    let rail = CGRect(x: 0, y: 90, width: 5, height: 220)
    let screen = CGRect(x: 0, y: 0, width: 800, height: 600)
    let railPoint = CGPoint(x: rail.midX, y: rail.midY)
    var point = railPoint, frame = CGRect.zero, mode = HoverMode.rosterFirst
    var signal: ((InputMonitorService.Signal) -> Void)?, motion: ((CGPoint) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink
        return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { sink in
        motion = sink
        return { motion = nil }
    }, flags: { 0 }, secure: { false }))
    func move(_ p: CGPoint) {
        point = p
        motion?(p)
        var delivered = false
        DispatchQueue.main.async { delivered = true }
        while !delivered { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
    }
    func snapshot(_ id: String) -> SessionSnapshot {
        SessionSnapshot(id: id, pid: .max, bundleID: "test.roster", appName: "Fixture", windowID: 17,
            windowTitle: "Synthetic", documentName: nil, sessionAlias: nil, visualState: id == "second" ? .pinned : .stashed,
            displayID: "fixture-display", edge: .left, presentation: .slideOffscreen, railKind: .outerStrip, restoreFrame: nil,
            markerFrame: rail, isTemporaryOneOff: false, isControllable: true, tint: .blue, material: .glass)
    }
    var opens = 0, closes = 0, aliasWrites = 0, editingPanel = false
    var peeked: [String] = [], pinned: [String] = [], unpinned: [String] = [], released: [String] = []
    var card: NSHostingView<HoverRosterView>?
    let surfaces = PresentationHost(presentSurface: { intent in
        if case let .panel(rect, ignores, keyboard) = intent.placement {
            editingPanel = keyboard
            frame = rect
            card = intent.content as? NSHostingView<HoverRosterView>
            expect(intent.surfaceID == .hoverRoster && !ignores && screen.contains(rect),
                   "the roster opens on the owning display and accepts row clicks")
        } else { expect(false, "the roster is a dedicated hover panel") }
        opens += 1
        return { closes += 1 }
    })
    let clock = RosterTestClock(), ids = ["first", "second"]
    let target = HoverRosterTarget(ids: ids, rail: rail, edge: .left, visibleFrame: screen)
    var targets: [HoverRosterTarget] = [], metadataReads: [[String]] = [], suppressesDirectHover = false
    var configuredIDs: Set<String> = []
    var availability: [Bool] = [], broadReads = 0
    weak var current: HoverRosterFeature?
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        roster.id: {
            let feature = HoverRosterFeature(spec: roster, targets: { targets }, rosterFirst: { mode == .rosterFirst },
                configureHover: { enabled in
                    suppressesDirectHover = enabled
                    configuredIDs = enabled ? Set(targets.flatMap(\.ids)) : []
                }, toAppKit: { $0 }, pointer: { point },
                metadata: { requested in metadataReads.append(requested); return requested.map(snapshot) },
                clock: clock)
            current = feature
            return feature
        },
        alias.id: {
            SessionAliasFeature(spec: alias, onAvailability: { enabled in
                availability.append(enabled); current?.setAliasEnabled(enabled)
            })
        }
    ], input: input, presentation: surfaces, snapshots: { enriched in
        if enriched { broadReads += 1 }
        return ids.map(snapshot)
    }, perform: { command in
        switch command {
        case .setSessionAlias: aliasWrites += 1
        case .peek(let id, _): peeked.append(id)
        case .pin(let id, _): pinned.append(id)
        case .unpin(let id): unpinned.append(id)
        case .release(let id): released.append(id)
        default: break
        }
    })
    point = CGPoint(x: 600, y: 500)
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: [:])
    expect(host.isActive(alias.id) && availability.last == true && metadataReads.isEmpty && motion == nil,
           "activating a roster without rails opens no motion lease and reads no metadata")
    targets = [.init(ids: ids, rail: CGRect(x: -2, y: 90, width: 11, height: 220), edge: .left, visibleFrame: screen)]
    host.handle(.sessionChanged("first"))
    move(CGPoint(x: -1, y: rail.midY))
    clock.advance(milliseconds: 101)
    expect(opens == 0 && metadataReads.isEmpty, "marker panel bleed on an adjacent display cannot open or enrich a roster")
    if opens != 0 { signal?(.input(.keyDown(53, 0, 0), 0)) }
    targets = [target]
    host.handle(.sessionChanged("first"))
    expect(suppressesDirectHover && configuredIDs == Set(ids) && motion != nil,
           "a rail discovered after activation inherits roster-first hover without a second toggle")
    move(railPoint)
    clock.advance(milliseconds: 99)
    expect(opens == 0 && metadataReads.isEmpty, "roster dwell must finish before reading metadata or presenting")
    move(railPoint)
    clock.advance(milliseconds: 2)
    expect(opens == 1 && surfaces.activeTokenCount == 1 && metadataReads == [ids] && broadReads == 0 && !editingPanel,
           "repeated rail motion does not restart dwell or enrich windows outside this group")
    move(CGPoint(x: (rail.maxX + frame.minX) / 2, y: frame.midY))
    clock.advance(milliseconds: 220)
    expect(surfaces.activeTokenCount == 1, "the bridge from rail to roster does not start a dismissal")
    move(CGPoint(x: 700, y: 550))
    clock.advance(milliseconds: 179)
    expect(surfaces.activeTokenCount == 1, "outside the roster the 180ms dismissal is not early")
    move(CGPoint(x: frame.midX, y: frame.midY))
    clock.advance(milliseconds: 2)
    expect(surfaces.activeTokenCount == 1, "returning before the deadline cancels dismissal")
    move(CGPoint(x: 700, y: 550))
    clock.advance(milliseconds: 181)
    expect(surfaces.activeTokenCount == 0 && opens == closes, "leaving the rail and card for the full grace dismisses")
    move(railPoint)
    let expired = clock.lastDelivery
    let readsBeforePause = metadataReads.count
    host.reconcile(desired: [roster.id: false, alias.id: true])
    expect(availability.last == false && !suppressesDirectHover && current == nil && motion == nil,
           "turning off roster also pauses its alias child and releases motion ownership")
    host.reconcile(desired: [roster.id: true, alias.id: true])
    expired?()
    expect(surfaces.activeTokenCount == 0 && metadataReads.count == readsBeforePause && availability.last == true,
           "a delayed delivery from a paused roster cannot open or read for its replacement")

    mode = .directExpand
    host.handle(.preferencesChanged([.general]))
    move(railPoint)
    clock.advance(milliseconds: 201)
    expect(!suppressesDirectHover && surfaces.activeTokenCount == 0 && metadataReads.count == readsBeforePause,
           "direct-expand leaves ordinary hover alone without reading roster metadata")
    signal?(.input(.otherDown(railPoint, right: false, 1), 0))
    expect(surfaces.activeTokenCount == 0, "a middle click on a rail does not open the roster")
    move(CGPoint(x: 700, y: 550))
    signal?(.input(.otherDown(railPoint, right: true, 1), 0))
    expect(surfaces.activeTokenCount == 1, "an explicit rail click can request the roster in direct-expand mode")
    move(CGPoint(x: frame.midX, y: frame.midY))
    card?.rootView.onHover("second")
    signal?(.input(.keyDown(49, 0, 2), 0))
    card?.rootView.onPin("first")
    card?.rootView.onPin("second")
    card?.rootView.onRelease("second")
    expect(peeked == ["second"] && pinned == ["first"] && unpinned == ["second"] && released == ["second"],
           "Space, pin, unpin and release act only on the selected roster row")
    expect(FourStateSessionPolicy.transition(from: .pinned, action: .unpin) == .peeking,
           "removing a pin keeps the expanded window on loan rather than collapsing it")
    expect(card?.rootView.aliasEnabled == true && !editingPanel, "inline rename is offered without taking keyboard focus")
    card?.rootView.onEdit("first")
    let editor = card?.rootView
    expect(editor?.editingID == "first" && editingPanel, "only an explicit edit requests a key-capable surface")
    host.reconcile(desired: [alias.id: false])
    editor?.onRename("first", "ignored")
    expect(!host.isActive(alias.id) && availability.last == false && surfaces.activeTokenCount == 1 &&
           card?.rootView.aliasEnabled == false && card?.rootView.editingID == nil && aliasWrites == 0,
           "opting out while editing revokes the old submit callback without closing the roster")
    host.handle(.spaceWillChange)
    expect(surfaces.activeTokenCount == 0 && opens == closes, "Space change releases the roster without a grace delay")
    host.handle(.screenSetSettled)
    move(railPoint)
    signal?(.input(.otherDown(railPoint, right: true, 3), 0))
    expect(motion == nil && surfaces.activeTokenCount == 0, "a topology notification cannot end an outstanding Space transition")
    host.handle(.spaceDidSettle)
    move(railPoint)
    signal?(.input(.otherDown(railPoint, right: true, 3), 0))
    expect(surfaces.activeTokenCount == 1, "a fresh explicit request opens the roster after the Space settles")
    move(CGPoint(x: 700, y: 550))
    let oldGrace = clock.lastDelivery
    host.reconcile(desired: [roster.id: false])
    oldGrace?()
    expect(surfaces.activeTokenCount == 0 && opens == closes && motion == nil,
           "disabling a visible roster cancels the grace lease and dismisses its panel synchronously")
    targets = []
    host.shutdown()
    expect(motion == nil && host.resourceCount(for: .input) == 0 && broadReads == 0,
           "recall features release their input and never request metadata from unrelated windows")
}

@MainActor private func checkMenuBarCenter(expect: (Bool, String) -> Void) {
    guard let spec = FeatureCatalog.allSpecs.first(where: { $0.id == "labs.recall.menuBarCenter" }) else {
        expect(false, "menu center is registered"); return
    }
    func display(_ name: String, _ x: CGFloat) -> ConnectedDisplay {
        .init(id: name, name: name, frame: CGRect(x: x, y: 0, width: 100, height: 100), isMain: x == 0)
    }
    func snapshot(_ id: String, _ display: String, _ state: WindowVisualState, title: String? = nil, alias: String? = nil) -> SessionSnapshot {
        .init(id: id, pid: .max, bundleID: "fixture.menu", appName: "Fixture App", windowID: nil,
              windowTitle: title, documentName: nil, sessionAlias: alias, visualState: state,
              displayID: display, edge: .left, presentation: nil, railKind: .outerStrip, restoreFrame: nil, markerFrame: nil,
              isTemporaryOneOff: false, isControllable: true, tint: .blue, material: .glass)
    }
    func invoke(_ target: NSObject?, _ action: Selector?, _ item: NSMenuItem?) {
        guard let target, let action else { return }
        if NSStringFromSelector(action).hasSuffix(":") { _ = target.perform(action, with: item) }
        else { _ = target.perform(action) }
    }
    func select(_ item: NSMenuItem?) { invoke(item?.target as? NSObject, item?.action, item) }
    func all(_ items: [NSMenuItem]) -> [NSMenuItem] {
        items.flatMap { [$0] + all($0.submenu?.items ?? []) }
    }

    let west = display("West", -100), middle = display("Middle", 0), east = display("East", 100)
    var displays = [middle], windows: [SessionSnapshot] = []
    var reads = 0, displayReads = 0, stashSource = "first", stashed: [String] = [], actions: [String] = []
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [spec.id: {
        MenuBarCenterFeature(spec: spec, snapshots: { _ in reads += 1; return windows },
            displays: { _ in displayReads += 1; return displays }, prepareStash: { _ in
                let origin = stashSource
                return { stashed.append(origin) }
            }, icon: { _ in NSImage(size: NSSize(width: 16, height: 16)) })
    }], input: InputMonitorService(), presentation: PresentationHost(), snapshots: { _ in [] }, perform: { command in
        switch command {
        case .pin(let id, _): actions.append("pin:" + id)
        case .peek(let id, _): actions.append("peek:" + id)
        case .release(let id): actions.append("release:" + id)
        case .unpin(let id): actions.append("unpin:" + id)
        case .collapseAll(let ids): actions.append("collapse:" + ids.sorted().joined(separator: ","))
        default: break
        }
    })
    let delegate = AppDelegate(), menu = delegate.makeStatusMenu()
    host.reconcile(desired: [:])
    host.handle(.sessionChanged("a"))
    expect(reads == 0 && displayReads == 0 && !menu.items.contains { $0.title == "No Stashed Windows" },
           "closed status menu reads no names or topology on activation or inventory notifications")
    delegate.beginStatusMenu(menu, host: host)
    expect(menu.items.contains { $0.title == "No Stashed Windows" } &&
           menu.items.filter { $0.title == L10n.text("menu.expandAll") }.count == 1,
           "empty menu keeps exactly one Expand All safety action and has an empty-state header")
    windows = [snapshot("a", "Middle", .stashed, title: "Hidden title", alias: "Favorite"),
               snapshot("i", "Middle", .idle, title: "Idle fixture")]
    delegate.endStatusMenu(menu)
    delegate.beginStatusMenu(menu, host: host)
    expect(menu.items.contains { $0.title == "1 Stashed Window" } &&
           !all(menu.items).contains { $0.title.contains("Idle fixture") || $0.title.contains("Hidden title") || $0.title == "Middle" },
           "one display needs no section header; idle sessions are absent and alias takes precedence")
    displays = [east, middle, west]
    windows += [snapshot("b", "West", .peeking, title: "Same"),
                snapshot("c", "West", .pinned, title: "Same"), snapshot("d", "East", .stashed)]
    delegate.endStatusMenu(menu)
    delegate.beginStatusMenu(menu, host: host)
    let items = menu.items, titles = items.map(\.title)
    expect(titles.filter { ["East", "West", "Middle"].contains($0) } == ["West", "Middle", "East"] &&
           titles.contains("4 Stashed Windows"), "status menu groups active homes by logical screen order")
    let primary = items.first { !$0.isAlternate && $0.title.contains("Same") && $0.title.contains("#1") }
    let pinned = items.first { !$0.isAlternate && $0.title.contains("Same") && $0.title.contains("#2") }
    let alternate = items.first { $0.isAlternate && $0.title.contains("Same") && $0.title.contains("#2") }
    expect(primary?.image?.size == NSSize(width: 16, height: 16) && primary?.title.contains("Left") == true &&
           pinned?.title.contains("Pinned") == true && alternate?.keyEquivalentModifierMask.contains(.option) == true,
           "rows include icon, edge, duplicate ordinal, pin state and an Option-release alternate")
    select(primary); select(alternate)
    let group = items.first { $0.title == "Window Actions" }?.submenu?.items
        .first { $0.title.contains("Same") && $0.title.contains("#2") }?.submenu?.items
    select(group?.first { $0.title == "Peek" }); select(group?.first { $0.title == "Unpin" })
    select(items.first { $0.title == "Collapse All Expanded" })
    expect(actions == ["pin:b", "release:c", "peek:c", "unpin:c", "collapse:b,c"],
           "row, alternate, explicit submenu and bulk commands carry the intended window IDs")
    stashSource = "second"
    let readsWhenOpened = reads
    delegate.beginStatusMenu(menu, host: host)
    expect(reads == readsWhenOpened, "re-entering the same opening does not resample or retarget it")
    select(items.first { $0.title == "Stash Focused Window Once" })
    expect(stashed == ["first"], "one-off uses the focus captured before the status menu action")
    let retired = alternate?.target as? NSObject, selector = alternate?.action
    windows = (0..<20).map { snapshot(String(format: "%02d", $0), "West", .stashed, title: "Overflow \($0)") }
    delegate.endStatusMenu(menu)
    delegate.beginStatusMenu(menu, host: host)
    let overflow = menu.items.first { $0.title == "More…" }?.submenu?.items ?? []
    expect(menu.items.filter { !$0.isAlternate && $0.title.contains("Overflow ") }.count == 15 &&
           overflow.filter { !$0.isAlternate && $0.title.contains("Overflow ") }.count == 5,
           "a large inventory exposes fifteen inline windows and keeps the remainder in More")
    delegate.endStatusMenu(menu)
    let readsAtClose = reads
    expect(reads == readsAtClose && menu.items.map(\.title).filter { !$0.isEmpty } ==
           [L10n.menuSettings, L10n.text("menu.expandAll"), L10n.menuQuit],
           "the closed status menu discards private inventory and retains only its core safety actions")
    let lastClosedCount = actions.count
    select(overflow.first { !$0.isAlternate && $0.action != nil })
    expect(actions.count == lastClosedCount, "a retained overflow item cannot act after its own status menu closes")
    host.reconcile(desired: [spec.id: false])
    expect(host.menuBarItems().isEmpty && reads == readsAtClose, "disabled menu center contributes nothing and does not read metadata")
    host.reconcile(desired: [:])
    invoke(retired, selector, alternate)
    expect(actions.count == 5 && host.resourceCount(for: .timer) == 0 &&
           host.resourceCount(for: .input) == 0 && host.resourceCount(for: .presentation) == 0,
           "retained actions cannot cross deactivation; no panel, timer or input monitor is owned by inventory menus")
    host.shutdown()
}

@MainActor private func checkQuickRecall(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let hud = FeatureCatalog.quickHud, slots = FeatureCatalog.targetedPeek, alias = FeatureCatalog.sessionAlias
    let settings = SettingsRepository(at: url), mods = NSEvent.ModifierFlags.command.rawValue
    func chord(_ key: Int64) -> RawJSONObject { .object(["mods": .integer(Int64(mods)), "key": .integer(key)]) }
    let slotConfig = RawJSONObject.object(["slot1": chord(12)])
    settings.update {
        $0.labConfigs[hud.id] = .object(["chord": chord(13)])
        $0.labConfigs[slots.id] = slotConfig
    }
    var signal: ((InputMonitorService.Signal) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink
        return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { _ in {} }, flags: { 0 }, secure: { false }))
    func key(_ code: UInt16) { signal?(.input(.keyDown(code, mods, 1), mods)) }
    let screen = CGRect(x: -1200, y: 400, width: 1200, height: 800)
    let display = ConnectedDisplay(id: "fixture-west", name: "West", frame: screen, isMain: false)
    func snapshot(_ id: String, _ state: WindowVisualState = .stashed) -> SessionSnapshot {
        .init(id: id, pid: .max, bundleID: "fixture.recall", appName: "Fixture", windowID: nil,
              windowTitle: id, documentName: nil, sessionAlias: nil, visualState: state, displayID: display.id,
              edge: .left, presentation: nil, railKind: .outerStrip, restoreFrame: nil, markerFrame: nil, isTemporaryOneOff: false,
              isControllable: true, tint: .blue, material: .glass)
    }
    var windows = [snapshot("alpha"), snapshot("bravo")]
    var metadataReads = 0, prior = "A", stashSources: [String] = [], restores = 0, ownsKey = true
    var opens = 0, closes = 0, actions: [String] = []
    let surfaces = PresentationHost(presentSurface: { intent in
        if case let .panel(frame, ignores, acceptsKey) = intent.placement {
            expect(intent.surfaceID == .quickRecallHud && acceptsKey && !ignores && screen.contains(frame)
                && frame.width == 520 && frame.height <= 420, "Quick Recall requests one keyboard panel on the pointer display")
        } else { expect(false, "Quick Recall requests a panel, not a popover") }
        opens += 1
        return { closes += 1 }
    })
    weak var feature: QuickRecallHUDFeature?
    weak var targeted: TargetedPeekFeature?
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        hud.id: {
            let item = QuickRecallHUDFeature(spec: hud, snapshots: { metadataReads += 1; return windows },
                displays: { [display] }, pointerScreen: { screen }, toAppKit: { $0 }, captureOrigin: { _ in
                    let atOpen = prior
                    return .init(stashFocused: { stashSources.append(atOpen) }, restore: { restores += 1 })
                }, targeted: { targeted }, ownsKey: { _ in ownsKey })
            feature = item
            return item
        }, slots.id: {
            let item = TargetedPeekFeature(spec: slots)
            targeted = item
            return item
        }, alias.id: { SessionAliasFeature(spec: alias) }
    ], input: input, presentation: surfaces, snapshots: { enriched in
        if enriched { metadataReads += 1 }
        return windows
    }, perform: { command in
        switch command {
        case .peek(let id, _): actions.append("peek:" + id)
        case .collapse(let id, _): actions.append("collapse:" + id)
        case .pin(let id, _): actions.append("pin:" + id)
        case .setSessionAlias(let id, let value): actions.append("alias:" + id + ":" + (value ?? ""))
        case .release(let id): actions.append("release:" + id)
        default: break
        }
    }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: [slots.id: true])
    host.handle(.sessionChanged("alpha"))
    expect(host.isActive(slots.id) && host.resourceCount(for: .hotkey) == 2 && metadataReads == 0,
           "configured HUD and slot chords require no inventory metadata before opening")
    key(13)
    guard let model = feature?.model else { expect(false, "HUD shortcut opens its model"); return }
    expect(opens == 1 && metadataReads > 0 && surfaces.activeTokenCount == 1, "HUD metadata belongs to its visible surface")
    model.action(.select("bravo")); model.action(.peek)
    model.action(.select("alpha"))
    model.action(.bind(1, to: "bravo"))
    model.action(.select("bravo"))
    expect(actions == ["peek:bravo"] && surfaces.activeTokenCount == 1 &&
           settings.document.labConfigs[slots.id] == slotConfig, "peeking keeps HUD open and slot ownership is not persisted")
    model.action(.editAlias); model.action(.saveAlias("Fixture alias"))
    expect(actions.last == "alias:bravo:Fixture alias", "an active alias child allows edits to the selected session only")
    model.action(.dismiss)
    expect(restores == 1 && surfaces.activeTokenCount == 0, "Escape restores the opening focus only for the current HUD")
    let readsAfterClose = metadataReads
    key(12)
    windows = [snapshot("alpha"), snapshot("bravo", .peeking)]
    host.handle(.sessionChanged("bravo"))
    key(12)
    expect(Array(actions.suffix(2)) == ["peek:bravo", "collapse:bravo"] && readsAfterClose == metadataReads,
           "slot shortcuts toggle the exact session while closed without window metadata")
    windows = [snapshot("alpha"), snapshot("bravo", .pinned)]
    let beforePin = actions.count
    key(12)
    expect(actions.count == beforePin, "a targeted slot does not collapse a pinned window")
    windows = [snapshot("alpha"), snapshot("replacement")]
    host.handle(.sessionEnded("bravo"))
    key(12)
    expect(actions.count == beforePin, "a replacement never inherits a retired slot binding")
    key(13)
    ownsKey = false
    feature?.model?.action(.dismiss)
    expect(restores == 1 && surfaces.activeTokenCount == 0, "dismissal cannot steal focus after another app takes it")
    ownsKey = true
    windows = []
    prior = "B"; key(13); prior = "C"
    feature?.model?.action(.stashFocused)
    expect(stashSources == ["B"], "empty-state stash uses the origin captured before opening")
    if feature?.model != nil { feature?.model?.action(.dismiss) }
    windows = [snapshot("alpha"), snapshot("bravo")]
    key(13)
    guard let live = feature?.model else { expect(false, "HUD reopens for navigation"); return }
    live.query = "brav"
    expect(live.rows.map(\.id) == ["bravo"] && live.selected == 0, "editing the query selects the first filtered window")
    live.action(.editAlias)
    host.reconcile(desired: [slots.id: true, alias.id: false])
    live.action(.saveAlias("Late alias"))
    expect(actions.last != "alias:bravo:Late alias", "a pending alias edit cannot commit after its own feature turns off")
    windows = [snapshot("alpha")]
    host.handle(.sessionEnded("bravo"))
    live.action(.release)
    expect(live.rows.isEmpty && live.selected == nil, "removing the only matching window clears HUD selection")
    live.query = ""
    let beforeOpen = restores
    live.action(.digit(1))
    expect(actions.last == "pin:alpha" && surfaces.activeTokenCount == 0 && restores == beforeOpen,
           "direct selection pins the matching live window without restoring the old app over it")
    key(13)
    host.handle(.spaceWillChange)
    host.handle(.screenSetSettled)
    key(13)
    expect(surfaces.activeTokenCount == 0 && restores == beforeOpen, "a Space transition dismisses the HUD and blocks reopening")
    host.handle(.spaceDidSettle)
    key(13)
    signal?(.input(.leftDown(.zero, 2), 0))
    expect(surfaces.activeTokenCount == 0 && restores == beforeOpen, "clicking outside dismisses without stealing focus")
    key(13)
    signal?(.input(.leftDown(CGPoint(x: -600, y: 900), 3), 0))
    expect(surfaces.activeTokenCount == 1, "a click delivered late uses its event location, not a newer outside pointer")
    signal?(.input(.otherDown(CGPoint(x: -600, y: 900), right: true, 4), 0))
    expect(surfaces.activeTokenCount == 1, "a secondary click inside the HUD uses its recorded location too")
    signal?(.input(.otherDown(.zero, right: false, 5), 0))
    expect(surfaces.activeTokenCount == 0, "a middle click outside the HUD dismisses the same opening")
    key(13)
    guard let old = feature?.model else { expect(false, "HUD opens before parent revocation"); return }
    host.reconcile(desired: [hud.id: false, slots.id: true])
    let count = actions.count, readsAtPause = metadataReads
    old.action(.open); key(12); key(13)
    expect(!host.isActive(slots.id) && host.resourceCount(for: .hotkey) == 0 &&
           host.resourceCount(for: .input) == 0 && host.resourceCount(for: .timer) == 0 &&
           surfaces.activeTokenCount == 0 && opens == closes && metadataReads == readsAtPause && actions.count == count,
           "turning off the HUD closes its panel, releases parent and child resources, and rejects stale input")
    host.reconcile(desired: [slots.id: true])
    old.action(.open); key(12)
    expect(actions.count == count && metadataReads == readsAtPause && host.resourceCount(for: .hotkey) == 2,
           "reactivation restores configured chords but neither a stale HUD nor an ephemeral slot target")
}

@MainActor private func checkInteractionLabs(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let peek = FeatureCatalog.momentaryPeek, guardSpec = FeatureCatalog.focusGuard, smart = FeatureCatalog.smartRestash
    let settings = SettingsRepository(at: url), mods = NSEvent.ModifierFlags.command.rawValue, code: UInt16 = 12
    settings.update {
        $0.labConfigs[peek.id] = .object(["shortcut": .object(["key": .integer(Int64(code)), "mods": .integer(Int64(mods))])])
    }
    var sink: ((InputMonitorService.Signal) -> Void)?, flags: UInt = 0, secure = false, keyPressed = true
    var releaseSink: ((UInt16, TimeInterval) -> Void)?, onPeek: ((String) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { receive in
        sink = receive
        return .init(enable: {}, remove: { sink = nil })
    }, fallback: { _ in {} }, pointer: { _ in {} }, flags: { flags }, secure: { secure },
        releases: { receive in releaseSink = receive; return { releaseSink = nil } }), keyIsDown: { _ in keyPressed })
    func key(_ key: UInt16, _ modifiers: UInt) {
        flags = modifiers
        sink?(.input(.keyDown(key, modifiers, 1), modifiers))
    }
    let clock = RosterTestClock()
    var states: [String: WindowVisualState] = ["A": .stashed, "B": .stashed]
    var seamIDs = Set<String>(), preferred: String? = "A", highlighted: String? = nil
    func snapshot(_ id: String, _ state: WindowVisualState) -> SessionSnapshot {
        .init(id: id, pid: id == "A" ? 101 : 202, bundleID: "fixture.interactions", appName: "Fixture",
              windowID: id == "A" ? 11 : 22, windowTitle: nil, documentName: nil, sessionAlias: nil,
              visualState: state, displayID: "fixture", edge: .left,
              presentation: seamIDs.contains(id) ? .systemMinimize : .slideOffscreen,
              railKind: seamIDs.contains(id) ? .seamBeacon : .outerStrip,
              restoreFrame: CGRect(x: 20, y: 20, width: 300, height: 200), markerFrame: nil,
              isTemporaryOneOff: false, isControllable: true, tint: .blue, material: .glass)
    }
    var focus: Bool? = true, blocking: Bool? = false, dragging = false, edited: String?
    var focusReturnsDuringPanelRead = false
    var commands: [String] = [], metadataReads = 0, immediateReveal = true
    var protected: String?, focusedWindow: String? = "A"
    weak var current: MomentaryPeekFeature?
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        peek.id: {
            let feature = MomentaryPeekFeature(spec: peek, preferredTarget: { preferred }, markerTarget: { highlighted },
                                             interactionInside: { id, _ in edited == id },
                                             protectBorrow: { protected = $0 }, isFocused: { $0 == focusedWindow })
            current = feature
            return feature
        },
        guardSpec.id: { FocusGuardFeature(spec: guardSpec, momentary: { current }) },
        smart.id: { SmartRestashFeature(spec: smart, focus: { $0.id == "A" ? focus : true }, hasBlockingPanel: { _ in
                                           if focusReturnsDuringPanelRead { focus = true }
                                           return blocking
                                       },
                                       mouseButtonPressed: { dragging }, heldSessionID: { current?.heldSessionID }, clock: clock) }
    ], input: input, presentation: PresentationHost(presentSurface: { _ in {} }), snapshots: { enriched in
        if enriched { metadataReads += 1 }
        return states.map { snapshot($0.key, $0.value) }
    }, perform: { command in
        switch command {
        case let .peek(id, _): commands.append("peek:" + id); onPeek?(id); if immediateReveal { states[id] = .peeking }
        case let .collapse(id, _): commands.append("collapse:" + id); states[id] = .stashed
        default: expect(false, "interaction Labs use only the named session")
        }
    }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: [:])
    expect(host.isActive(peek.id) && host.isActive(guardSpec.id) && !host.isActive(smart.id),
           "momentary peek and its guard are active by default, smart restash is not")
    onPeek = { [weak host] id in host?.handle(.presentationRequested(id, .init(expanded: true, source: .shortcut))) }
    let idleInputs = host.resourceCount(for: .input)
    let leave = ExpandedLeaveWatcher()
    var pinRefreshes = 0
    leave.suspendsLeaveForBorrow = true
    leave.outsideSince = Date()
    let countLeave = leave.updatePinForLeave(at: .zero, needsRefresh: false) { pinRefreshes += 1 }
    expect(!countLeave && pinRefreshes == 1 && leave.outsideSince == nil,
           "holding a borrow suppresses leave collapse but does not make the hover Pin control unreachable")
    expect(releaseSink == nil, "idle interactions install no native key-up monitor")
    key(code, mods); preferred = "B"
    let retiredRelease = releaseSink
    releaseSink?(55, 2)
    expect(commands == ["peek:A"] && protected == "A", "an unrelated key release does not return the borrowed window")
    releaseSink?(code, 3)
    expect(commands == ["peek:A", "collapse:A"] && host.resourceCount(for: .input) == idleInputs && protected == nil && releaseSink == nil,
           "release targets the original loan and drops its input leases even when preferred target changes")
    commands.removeAll(); preferred = "A"; immediateReveal = false
    key(code, mods); sink?(.keyReleased(code, 3.5)); immediateReveal = true
    expect(commands == ["peek:A", "collapse:A"], "key release before outer reveal confirmation still returns the exact loan")
    commands.removeAll(); immediateReveal = false
    key(code, mods); retiredRelease?(code, 3.6)
    expect(protected == "A", "a stale native key-up callback cannot end a later hold of the same key")
    host.handle(.presentationRequested("A", .init(expanded: true, source: .explicit)))
    releaseSink?(code, 3.7); immediateReveal = true
    expect(commands == ["peek:A"] && protected == nil, "a newer explicit Pin supersedes an in-flight borrow before its visual state settles")
    commands.removeAll(); preferred = "A"; edited = "A"
    key(code, mods)
    sink?(.input(.leftDown(CGPoint(x: 25, y: 25), 4), mods))
    sink?(.keyReleased(code, 5))
    expect(commands == ["peek:A"] && states["A"] == .peeking && protected == "A",
           "guarded click inside the exact loan promotes it instead of collapsing mid-interaction")
    host.handle(.focusChanged)
    expect(protected == "A", "a promoted loan keeps its leave protection while its exact window owns focus")
    focusedWindow = "B"; host.handle(.focusChanged)
    expect(protected == nil && commands == ["peek:A"], "changing focused window ends promotion without forcing a collapse")
    focusedWindow = "A"
    states["A"] = .stashed; host.handle(.sessionCollapsed("A")); commands.removeAll()
    key(code, mods); key(4, mods); sink?(.keyReleased(code, 6))
    expect(commands == ["peek:A"], "typing in the borrowed window also promotes it")
    states["A"] = .stashed; host.handle(.sessionCollapsed("A")); commands.removeAll(); edited = "B"
    key(code, mods); key(4, mods); sink?(.keyReleased(code, 7))
    expect(commands == ["peek:A", "collapse:A"], "typing in another window cannot promote this loan")
    commands.removeAll(); edited = "A"
    host.reconcile(desired: [guardSpec.id: false])
    key(code, mods); key(4, mods); sink?(.keyReleased(code, 8))
    expect(commands == ["peek:A", "collapse:A"], "disabling only Focus Guard restores normal release")
    commands.removeAll(); host.reconcile(desired: [:])
    seamIDs = ["A"]; key(code, mods); sink?(.keyReleased(code, 9))
    expect(commands.isEmpty, "an unconfirmed seam stash is not borrowed as a fast outer-edge peek")
    seamIDs.removeAll(); highlighted = nil
    key(49, 0); sink?(.keyReleased(49, 10))
    expect(commands.isEmpty, "Space away from a highlighted target never falls back to an unrelated recent window")
    highlighted = "B"; key(49, 0); sink?(.keyReleased(49, 11))
    expect(commands == ["peek:B", "collapse:B"], "unmodified Space borrows and returns the highlighted marker")
    commands.removeAll(); key(code, mods)
    secure = true; sink?(.refresh); secure = false; flags = 0; sink?(.refresh)
    expect(commands == ["peek:A", "collapse:A"], "Secure Input loss of key-up terminates a hold")
    commands.removeAll(); key(code, mods)
    keyPressed = false; sink?(.refresh); keyPressed = true
    expect(commands == ["peek:A", "collapse:A"] && protected == nil,
           "resync recovers a lost physical key-up even when its modifier is still held")
    commands.removeAll(); key(code, mods)
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.025))
    keyPressed = false
    let watchdogLimit = Date(timeIntervalSinceNow: 1)
    while releaseSink != nil && Date() < watchdogLimit {
        _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
    }
    keyPressed = true
    expect(commands == ["peek:A", "collapse:A"] && releaseSink == nil,
           "a lost physical key-up with no subsequent event is returned by the held-only watchdog")
    commands.removeAll(); key(code, mods); states["A"] = .pinned; host.handle(.sessionChanged("A"))
    sink?(.keyReleased(code, 12))
    expect(commands == ["peek:A"] && states["A"] == .pinned, "release cannot collapse a newly pinned loan")

    // Arm the real feature using a focus edge. A single virtual clock controls the entire debounce.
    states = ["A": .peeking]; commands.removeAll(); focus = true
    host.reconcile(desired: [peek.id: false, smart.id: true])
    func focusEdge(_ value: Bool?) { focus = value; host.handle(.focusChanged) }
    focusEdge(false); clock.advance(milliseconds: 150); focusEdge(true)
    clock.advance(milliseconds: 350)
    expect(commands.isEmpty, "a focus return after 150ms cancels the previous deadline")
    focusEdge(false); clock.advance(milliseconds: 349)
    expect(commands.isEmpty, "a continuously unfocused peek stays visible until the full 350ms")
    clock.advance(milliseconds: 2)
    expect(commands == ["collapse:A"], "a calm loss only restashes the named peeking window")
    states["A"] = .peeking; commands.removeAll(); focusEdge(true); focusEdge(false)
    focusReturnsDuringPanelRead = true; clock.advance(milliseconds: 351); focusReturnsDuringPanelRead = false
    expect(commands.isEmpty, "a native focus return during the modal check at expiry cannot collapse the refocused window")
    let child = AXUIElementCreateApplication(123456)
    for role: String? in [kAXSheetRole as String, nil] {
        states["A"] = .peeking; commands.removeAll(); focusEdge(true)
        blocking = LiveWindowControlPort.attachedSheet(in: [child], role: { _ in role })
        focusEdge(false); clock.advance(milliseconds: 351)
        expect(commands.isEmpty, "focus in standard sibling B cannot restash A over its attached sheet or unreadable child")
    }
    expect(LiveWindowControlPort.attachedSheet(in: [child], role: { _ in kAXButtonRole as String }) == false &&
        LiveWindowControlPort.attachedSheet(in: Array(repeating: child, count: 25), role: { _ in kAXButtonRole as String }) == nil,
        "an ordinary child is not a sheet and an incomplete bounded child list fails closed")
    for guardIndex in 0..<4 {
        states["A"] = .peeking; commands.removeAll(); blocking = false; dragging = false
        focusEdge(true); focusEdge(false)
        switch guardIndex {
        case 0: blocking = true
        case 1: blocking = nil
        case 2: dragging = true
        default: states["A"] = .pinned
        }
        clock.advance(milliseconds: 351)
        expect(commands.isEmpty, "a modal, unknown AX state, drag, or Pin at expiry blocks automatic restash")
    }
    states["A"] = .peeking; states["B"] = .stashed; blocking = false; dragging = false; preferred = "B"
    host.reconcile(desired: [smart.id: true])
    key(code, mods); focusEdge(true); focusEdge(false)
    let oldDeadline = clock.lastDelivery
    expect(host.activeFeatureCount == 3 && commands == ["peek:B"] && protected == "B" && oldDeadline != nil,
           "the parent has three live children with a held peek and a separate pending focus deadline")
    host.reconcile(desired: ["labs.interactions": false])
    let afterDisable = commands
    oldDeadline?(); clock.advance(milliseconds: 351); key(code, mods); sink?(.keyReleased(code, 13))
    expect(commands == afterDisable && protected == nil && host.activeFeatureCount == 0 && host.resourceCount(for: .hotkey) == 0
        && host.resourceCount(for: .input) == 0 && host.resourceCount(for: .timer) == 0 && metadataReads == 0,
           "interactions OFF cancels the real pending restash and all held-input resources without metadata reads")
}

@MainActor private final class SyntheticSpringRail: SpringPortalRail {
    private(set) var receive: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?
    private(set) var cue: CGPoint?
    func setSpringDragHandler(_ handler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?) { receive = handler }
    func showSpringCue(at point: CGPoint?) { cue = point }
}

@MainActor private func checkSpringPortal(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let spec = FeatureCatalog.springPortal, settings = SettingsRepository(at: url)
    var signal: ((InputMonitorService.Signal) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink
        return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { _ in {} }, flags: { 0 }, secure: { false }))
    let rail = SyntheticSpringRail(), clock = RosterTestClock()
    let markerFrame = CGRect(x: 120, y: 200, width: 11, height: 240)
    let glass = StashGeometryPolicy.visibleRailRect(kind: .outerStrip, edge: .left, in: markerFrame)
    expect(StashMarkerWindow.springHit(CGPoint(x: glass.midX, y: glass.midY), kind: .outerStrip, edge: .left, frame: markerFrame) &&
        !StashMarkerWindow.springHit(CGPoint(x: glass.maxX + 1, y: glass.midY), kind: .outerStrip, edge: .left, frame: markerFrame) &&
        !StashMarkerWindow.springHit(CGPoint(x: glass.midX, y: glass.minY - 1), kind: .outerStrip, edge: .left, frame: markerFrame),
        "only the five-point glass rail, not original padding or an expanded cue, admits a payload")
    let a = CGPoint(x: 2, y: 10), b = CGPoint(x: 2, y: 90)
    var states: [String: WindowVisualState] = ["A": .stashed, "B": .stashed]
    var inside = false, interacted: String?, protection: String?
    var actions: [String] = [], haptics = 0, metadataReads = 0
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        spec.id: { SpringPortalFeature(spec: spec, rails: { [rail] },
            target: { candidate, point in candidate === rail ? (point.y < 50 ? "A" : "B") : nil },
            pointerInside: { _ in inside }, interactionInside: { id, _ in interacted == id },
            protect: { protection = $0 }, haptic: { haptics += 1 }, clock: clock) }
    ], input: input, presentation: PresentationHost(presentSurface: { _ in {} }), snapshots: { enriched in
        if enriched { metadataReads += 1 }
        return states.map { id, state in
            SessionSnapshot(id: id, pid: 123, bundleID: "fixture.portal", appName: "Fixture",
                windowID: id == "A" ? 1 : 2, windowTitle: nil, documentName: nil, sessionAlias: nil,
                visualState: state, displayID: "fixture", edge: .left, presentation: .slideOffscreen, railKind: .outerStrip,
                restoreFrame: nil, markerFrame: nil, isTemporaryOneOff: false,
                isControllable: true, tint: .blue, material: .glass)
        }
    }, perform: { command in
        switch command {
        case .peek(let id, _): actions.append("peek:" + id); states[id] = .peeking
        case .collapse(let id, _): actions.append("collapse:" + id); states[id] = .stashed
        default: expect(false, "spring portal uses exact-target peek and collapse only")
        }
    }, settings: settings)
    let enabled = [spec.id: true], paused = [spec.id: true, "labs.interactions": false]
    func emit(_ event: InputMonitorService.Event) { signal?(.input(event, 0)) }
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: [:])
    expect(!host.isActive(spec.id) && rail.receive == nil, "spring portal has no rail hook by default")
    host.reconcile(desired: enabled)
    guard let oldDrag = rail.receive else { expect(false, "enabling spring portal installs the existing rail hook"); return }
    for denied: SpringPortalPolicy.Payload in [.window, .unsupported] {
        oldDrag(a, denied); clock.advance(milliseconds: 451)
        expect(rail.cue == nil && actions.isEmpty, "window/title-bar and unsupported drags never spring")
    }
    oldDrag(a, .text); clock.advance(milliseconds: 200); oldDrag(nil, .text)
    clock.advance(milliseconds: 451)
    expect(actions.isEmpty && rail.cue == nil, "leaving before dwell clears the existing-rail cue")
    oldDrag(a, .image); clock.advance(milliseconds: 300); oldDrag(b, .image)
    clock.advance(milliseconds: 449)
    expect(actions.isEmpty && rail.cue != nil, "crossing a merge segment starts its own complete dwell")
    oldDrag(b, .image); clock.advance(milliseconds: 2)
    expect(actions == ["peek:B"] && haptics == 1, "a continuous hover springs only the current segment, once")
    oldDrag(nil, .image); clock.advance(milliseconds: 2000)
    expect(actions == ["peek:B"], "leaving the rail during a held drag cannot cut off the payload transfer")
    emit(.leftUp(b, clock.uptime)); clock.advance(milliseconds: 1599)
    expect(actions == ["peek:B"], "the target remains open during post-drop grace")
    clock.advance(milliseconds: 2)
    expect(actions == ["peek:B", "collapse:B"] && protection == nil, "only the sprung window returns after the grace period")

    func springA() {
        states["A"] = .stashed; actions.removeAll(); inside = false; interacted = nil
        rail.receive?(a, .file); clock.advance(milliseconds: 451)
        expect(actions == ["peek:A"], "a new file drag springs A")
        rail.receive?(nil, .file); emit(.leftUp(a, clock.uptime))
    }
    for event in [InputMonitorService.Event.leftDown(a, 12), .keyDown(8, 0, 13)] {
        springA()
        interacted = "A"; emit(event); clock.advance(milliseconds: 1601)
        expect(actions == ["peek:A"] && states["A"] == .peeking,
               "clicking or typing into the sprung target cancels automatic return")
    }
    springA(); host.handle(.presentationRequested("A", .init(expanded: true, source: .explicit)))
    clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A"] && protection == nil, "a newer explicit open revokes an earlier post-drop return")
    springA(); interacted = "B"; emit(.leftDown(b, clock.uptime)); clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A", "collapse:A"], "an interaction with a different window does not promote A")
    springA(); inside = true; clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A"], "the target is not collapsed under the pointer when drop processing is still possible")
    springA(); emit(.keyDown(53, 0, clock.uptime)); clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A"], "Escape during the return grace abandons the pending action")
    springA(); states["A"] = .pinned; host.handle(.sessionChanged("A")); clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A"] && states["A"] == .pinned, "pinning prevents automatic return")
    springA(); host.handle(.spaceWillChange); clock.advance(milliseconds: 1601)
    expect(actions == ["peek:A"], "a Space change abandons the loan without forcing a collapse")
    host.handle(.spaceDidSettle)
    states["A"] = .stashed; actions.removeAll()
    rail.receive?(a, .file); let oldTimer = clock.lastDelivery
    host.reconcile(desired: paused)
    expect(rail.receive == nil && rail.cue == nil && protection == nil && !host.isActive(spec.id)
        && host.resourceCount(for: .input) == 0 && host.resourceCount(for: .timer) == 0,
        "parent OFF immediately removes the destination, cue, input and timers")
    host.reconcile(desired: enabled)
    oldDrag(a, .file); oldTimer?(); clock.advance(milliseconds: 2000)
    expect(actions.isEmpty && rail.cue == nil && metadataReads == 0,
           "retired rail events and timers stay inert after reactivation on the same rail, without reading metadata")
}

@MainActor private func checkSpatialDecks(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let spec = FeatureCatalog.spatialDecks, settings = SettingsRepository(at: url), clock = RosterTestClock()
    let mods = NSEvent.ModifierFlags([.command, .option]).rawValue
    let deck: RawJSONObject = .object(["id": .string("desk"), "name": .string("Desk"),
        "bundleIDs": .array([]), "sessionIDs": .array([.string("A"), .string("B"), .string("gone")]),
        "preferredScreenSetKey": .string("docked")])
    settings.update { $0.labConfigs[spec.id] = .object(["decks": .array([deck]),
        "chords": .object(["desk": .object(["key": .integer(29), "mods": .integer(Int64(mods))])])]) }
    var key = "mobile", enrichedReads = 0, opens = 0, closes = 0
    var actions: [String] = [], states: [String: WindowVisualState] = ["A": .stashed, "B": .pinned, "sibling": .stashed]
    var banner: DeckSuggestionBannerView?, signal: ((InputMonitorService.Signal) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink; return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { _ in {} }, flags: { 0 }, secure: { false }))
    let screen = CGRect(x: 0, y: 0, width: 900, height: 600)
    let surfaces = PresentationHost(presentSurface: { intent in
        if case let .panel(rect, _, acceptsKey) = intent.placement {
            expect(intent.surfaceID == .deckSuggestion && !acceptsKey && screen.contains(rect),
                   "a deck suggestion is a non-key panel on the matched screen")
        } else { expect(false, "a deck suggestion is not a popover") }
        banner = intent.content as? DeckSuggestionBannerView
        opens += 1
        return { closes += 1 }
    })
    weak var liveDecks: SpatialDecksFeature?
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        spec.id: {
            let instance = SpatialDecksFeature(spec: spec, topology: { _ in key }, bannerScreen: { screen }, clock: clock)
            liveDecks = instance
            return instance
        }
    ], input: input, presentation: surfaces, snapshots: { enriched in
        if enriched { enrichedReads += 1 }
        return states.map { id, state in
            .init(id: id, pid: 123, bundleID: "fixture.deck", appName: "Fixture", windowID: nil,
                  windowTitle: nil, documentName: nil, sessionAlias: nil, visualState: state,
                  displayID: "display", edge: .left, presentation: .slideOffscreen, railKind: .outerStrip, restoreFrame: nil,
                  markerFrame: nil, isTemporaryOneOff: false, isControllable: true, tint: .blue, material: .glass)
        }
    }, perform: { command in
        switch command {
        case .pin(let id, _): actions.append("pin:" + id); states[id] = .pinned
        case .collapseAll(let ids):
            for id in ids.sorted() { actions.append("collapse:" + id); states[id] = .stashed }
        default: expect(false, "a deck may only pin or collapse its live members")
        }
    }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    let on = ["labs.workspaces": true, spec.id: true]
    host.reconcile(desired: on)
    func settle(_ next: String) { key = next; host.handle(.screenSetSettled) }
    settle("mobile"); settle("docked"); settle("docked")
    expect(opens == 1 && surfaces.activeTokenCount == 1 && actions.isEmpty,
           "matching topology only offers one banner and cannot move any window")
    let dismissed = banner
    dismissed?.dismiss(); dismissed?.apply(); settle("docked")
    expect(actions.isEmpty && surfaces.activeTokenCount == 0 && opens == 1,
           "a dismissed topology epoch and its retained Apply remain inert")
    settle("mobile"); settle("docked")
    let expired = banner
    clock.advance(milliseconds: 7999)
    expect(surfaces.activeTokenCount == 1, "the suggestion remains available during its eight-second interval")
    clock.advance(milliseconds: 2); expired?.apply()
    expect(surfaces.activeTokenCount == 0 && actions.isEmpty,
           "the suggestion expires without a command, including a subsequently delivered stale Apply")
    settle("mobile"); settle("docked"); states.removeValue(forKey: "B")
    banner?.apply()
    expect(actions == ["pin:A"] && surfaces.activeTokenCount == 0,
           "only explicit Apply pins currently actionable saved members, not missing IDs or same-app siblings")
    signal?(.input(.keyDown(29, mods, clock.uptime), mods))
    expect(actions == ["pin:A", "collapse:A"], "the configured deck shortcut toggles only the remaining member")
    settle("mobile"); settle("docked")
    let reconfigured = banner
    NotificationCenter.default.post(name: DisplayEnvironment.willChangeTopology, object: nil)
    reconfigured?.apply()
    expect(actions == ["pin:A", "collapse:A"] && surfaces.activeTokenCount == 0,
           "a banner cannot apply after topology starts changing, even if enumeration still returns the old fingerprint")
    settle("mobile"); settle("docked")
    let outdated = banner
    host.reconcile(desired: ["labs.workspaces": false, spec.id: true])
    host.reconcile(desired: on)
    outdated?.apply()
    expect(actions == ["pin:A", "collapse:A"] && opens == closes && surfaces.activeTokenCount == 0 &&
        enrichedReads == 0, "parent teardown revokes old suggestions and never enriches deck membership with window metadata")

    let menu = NSMenu()
    host.menuBarItems().forEach(menu.addItem)
    let item = menu.items.first?.submenu?.items.first { $0.title == "Desk" }
    func choose(_ row: NSMenuItem?) {
        guard let row, let action = row.action, let target = row.target as? NSObject else { return }
        _ = target.perform(action, with: row)
    }
    choose(item)
    menu.removeAllItems(); choose(item)
    expect(actions == ["pin:A", "collapse:A", "pin:A"],
           "the explicit menu row toggles a deck, but its retained action does not survive menu removal")
    liveDecks?.create(name: "  Selected  ", preferCurrentTopology: true, sessionIDs: ["sibling"])
    guard let created = liveDecks?.storedDecks.first(where: { $0.name == "Selected" }) else {
        expect(false, "explicitly selected stash is saved as a deck"); return
    }
    expect(created.sessionIDs == ["sibling"] && created.bundleIDs.isEmpty && created.preferredScreenSetKey == key,
           "capturing one stash never silently adds its same-app sibling")
    liveDecks?.rename(id: created.id, to: "Renamed")
    expect(liveDecks?.storedDecks.first(where: { $0.id == created.id })?.name == "Renamed" &&
        SettingsRepository(at: url).document.labConfigs[spec.id] == settings.document.labConfigs[spec.id],
        "rename and selected IDs persist in the deck's local configuration")
    liveDecks?.delete(id: created.id)
    expect(liveDecks?.storedDecks.map(\.id) == ["desk"] && actions.count == 3,
           "deck edits and removal never rearrange a window")
}

@MainActor private func checkShakePocket(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let inset = FeatureCatalog.insetPocket, shake = FeatureCatalog.shakePocket, settings = SettingsRepository(at: url)
    settings.update { $0.enabledLabs[shake.id] = true }
    let display = DisplayGeometry(id: "synthetic", frame: CGRect(x: 0, y: 0, width: 800, height: 600))
    var signal: ((InputMonitorService.Signal) -> Void)?, motion: ((CGPoint) -> Void)?
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink; return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { sink in motion = sink; return { motion = nil } },
        flags: { 0 }, secure: { false }))
    var now: TimeInterval = 10, frame = CGRect(x: 140, y: 80, width: 340, height: 280)
    var claims = 0, opens = 0, closes = 0, committed: [DisplayEdge] = []
    var lockedDrag = true
    weak var mounted: InsetPocketFeature?
    let surfaces = PresentationHost(presentSurface: { intent in
        expect(intent.surfaceID == .insetPocket, "a shake uses the existing inset presentation surface")
        opens += 1
        return { closes += 1 }
    })
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        inset.id: {
            let feature = InsetPocketFeature(spec: inset, modifierFlags: { $0.modifierFlags }, lockDrag: { _ in
                guard lockedDrag else { return nil }
                return .init(display: display, enabledEdges: .init(leftEnabled: true, rightEnabled: true),
                    initialFrame: frame, currentFrame: { frame }, panelFrame: { $0 }, commit: { edge, context in
                        context.send(.stashSession(id: "clicked", edge: edge, displayID: display.id, oneOff: true))
                    })
            })
            mounted = feature
            return feature
        },
        shake.id: { ShakePocketFeature(spec: shake, inset: { mounted }, now: { now }, claimDrag: { claims += 1 }) }
    ], input: input, presentation: surfaces, snapshots: { _ in [] }, perform: { command in
        if case let .stashSession(id, edge, screen, true, _) = command, id == "clicked", screen == display.id {
            committed.append(edge)
        } else { expect(false, "a shake drop commits only its locked window on its original display") }
    }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    let desired = settings.document.enabledLabs
    host.reconcile(desired: desired)
    expect(host.isActive(shake.id) && motion == nil && surfaces.activeTokenCount == 0,
           "an enabled shake feature does not request pointer motion before an eligible drag")
    func point(_ x: CGFloat) -> CGPoint { CGPoint(x: x, y: 160) }
    func begin() {
        now += 2
        frame.origin = CGPoint(x: 140, y: 80)
        signal?(.input(.leftDown(point(200), now), 0))
    }
    func sample(_ x: CGFloat, moveWindow: Bool = true) {
        now += 0.05
        if moveWindow { frame.origin.x = x - 60 }
        motion?(point(x))
        var done = false
        DispatchQueue.main.async { done = true }
        while !done { _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
    }
    func release(_ x: CGFloat) {
        now += 0.01
        frame.origin.x = x - 60
        signal?(.input(.leftUp(point(x), now), 0))
    }
    func pattern(moveWindow: Bool = true) {
        [CGFloat(260), 220, 260, 220].forEach { sample($0, moveWindow: moveWindow) }
    }
    lockedDrag = false; begin()
    expect(motion == nil, "a non-window drag cannot acquire the shake pointer lease")
    release(20); lockedDrag = true
    begin(); pattern(moveWindow: false); release(20)
    begin(); [CGFloat(240), 280, 320, 360, 400].forEach { sample($0) }; release(20)
    expect(claims == 0 && opens == 0 && committed.isEmpty && motion == nil,
           "pointer movement without a moved window and smooth travel cannot claim a drop")
    begin(); pattern()
    expect(claims == 1 && surfaces.activeTokenCount == 1 && committed.isEmpty,
           "a deliberate keyboard-free shake claims its drag once and only shows the existing pocket")
    sample(20); release(20)
    expect(committed == [.left] && opens == closes && motion == nil,
           "the locked window commits exactly once on a deliberate release inside the left pocket")
    begin(); pattern()
    signal?(.input(.keyDown(53, 0, now), 0)); release(20)
    begin(); pattern(); release(340)
    begin(); pattern(); now += 2; release(20)
    expect(claims == 4 && committed == [.left] && surfaces.activeTokenCount == 0 && motion == nil,
           "Escape, an outside drop, and an expired shake each abandon without a capture")
    begin(); pattern()
    let retiredMotion = motion
    var paused = desired; paused[inset.id] = false
    host.reconcile(desired: paused)
    retiredMotion?(point(20)); release(20)
    expect(!host.isActive(shake.id) && !host.isActive(inset.id) && surfaces.activeTokenCount == 0 && motion == nil &&
        committed == [.left] && settings.document.enabledLabs[shake.id] == true,
        "disabling Inset Pocket revokes an armed shake without erasing its desired choice")
    host.reconcile(desired: desired)
    expect(host.isActive(shake.id) && host.resourceCount(for: .timer) == 0 && motion == nil && opens == closes,
           "restoring the dependency leaves a clean idle shake generation")
}

@MainActor private func checkLocalization(preferences: Preferences, liveURL: URL,
                                          expect: @escaping (Bool, String) -> Void) {
    let zhGeneral = "\u{901A}\u{7528}"
    let zhApps = "\u{5E94}\u{7528}"
    let zhDisplays = "\u{663E}\u{793A}\u{5668}"
    let zhShortcuts = "\u{5FEB}\u{6377}\u{952E}"
    let zhLabs = "\u{5B9E}\u{9A8C}\u{5BA4}"
    let zhSystem = "\u{7CFB}\u{7EDF}"

    L10n.shared.configureForTesting(preference: .system, preferredLanguages: ["zh-Hans-CN"])
    expect(L10n.shared.resolvedCode == "zh-Hans",
           "system preference resolves Simplified Chinese locale tags to zh-Hans")
    expect(SettingsTab.primary.map(\.displayName) == [zhGeneral, zhApps, zhDisplays, zhShortcuts, zhLabs],
           "zh-Hans catalog localizes all five primary Settings tabs")
    expect(L10n.text("general.system") == zhSystem,
           "zh-Hans catalog resolves localized section titles from .lproj resources")
    let zhEdge = String(format: L10n.text("display.namedEdge"), L10n.displayLeftEdge, "Studio Display")
    let zhCount = String(format: L10n.text("labs.recall.menuBarCenter.count"), 3)
    let zhOrdinal = String(format: L10n.text("merge.windowOrdinal"), "Safari", 2, 4)
    expect(zhEdge.contains("Studio Display") && zhCount.contains("3") && zhOrdinal.contains("Safari"),
           "zh-Hans positional and numeric format strings render safely")

    L10n.shared.configureForTesting(preference: .system, preferredLanguages: ["ja-JP"])
    expect(L10n.shared.resolvedCode == "en" && L10n.tabApps == "Apps",
           "unshipped system locales fall back to English")

    var notifications = 0
    let token = L10n.shared.objectWillChange.sink { notifications += 1 }
    let revBefore = L10n.shared.revision
    preferences.appLanguage = .zhHans
    expect(L10n.shared.resolvedCode == "zh-Hans" && L10n.tabApps == zhApps
        && L10n.shared.revision == revBefore &+ 1 && notifications == 1,
           "switching appLanguage in Preferences updates L10n live and notifies SwiftUI observers")
    let savedZh = SettingsRepository(at: liveURL).document
    expect(savedZh.appLanguage == .zhHans, "explicit appLanguage persists in schema v4")
    preferences.appLanguage = .en
    expect(L10n.shared.resolvedCode == "en" && L10n.tabApps == "Apps",
           "switching appLanguage to English takes effect immediately")
    preferences.appLanguage = .system
    expect(SettingsRepository(at: liveURL).document.appLanguage == nil && preferences.appLanguage == .system,
           "returning to Follow system omits the override in schema v4")
    token.cancel()
}

@MainActor private func checkLiveWindowSurface(expect: @escaping (Bool, String) -> Void) {
    let probe = LiveWindowServer.ProbeWindow(
        contentRect: NSRect(x: 80, y: 80, width: 240, height: 150),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    probe.allowOffscreen = true
    probe.isReleasedWhenClosed = false
    probe.hasShadow = false
    probe.ignoresMouseEvents = true
    probe.animationBehavior = .none
    probe.orderBack(nil)
    defer { probe.orderOut(nil); probe.close() }

    guard let wid = UInt32(exactly: probe.windowNumber), wid > 0 else {
        expect(false, "live WindowServer probe window gets a non-zero CGWindowID")
        return
    }
    let pid = getpid()
    let early = StashSurface.recoveryWindows(from: [[
        kCGWindowNumber as String: wid, kCGWindowOwnerPID as String: pid,
        kCGWindowBounds as String: CGRect.zero.dictionaryRepresentation, kCGWindowAlpha as String: 1.5
    ]])?.first
    expect(early?.windowID == wid && early?.pid == pid && early?.frame == nil && early?.alpha == nil,
           "an early zero-sized rectangle and invalid opacity are not placement evidence or lost ownership")
    guard LiveWindowServer.wait(until: {
        StashSurface.belongsToProcess(windowID: wid, pid: pid)
            && StashSurface.windowBounds(windowID: wid, pid: pid) != nil
    }) else {
        expect(false, "the live CGWindowID resolves to our process and a usable frame")
        return
    }
    expect(!StashSurface.belongsToProcess(windowID: wid, pid: pid + 1)
        && !StashSurface.belongsToProcess(windowID: 0, pid: pid),
           "StashSurface.belongsToProcess rejects wrong PIDs and kCGNullWindowID")

    let initial = StashSurface.recoverySurface(windowID: wid, pid: pid)
    expect(initial?.windowID == wid && initial?.pid == pid && (initial?.alpha ?? -1) >= 0.99,
           "StashSurface.recoverySurface reads live alpha for a single CGWindowID")

    let hid = StashSurface.setAlpha(windowID: wid, alpha: 0)
    expect(hid && LiveWindowServer.wait {
        (StashSurface.recoverySurface(windowID: wid, pid: pid)?.alpha ?? 1) <= 0.01
    },
           "StashSurface.recoverySurface observes zero opacity after own-window CGSSetWindowAlpha(0)")

    let restored = StashSurface.setAlpha(windowID: wid, alpha: 1)
    expect(restored && LiveWindowServer.wait {
        (StashSurface.recoverySurface(windowID: wid, pid: pid)?.alpha ?? 0) >= 0.99
    },
           "StashSurface.recoverySurface observes restored opacity after CGSSetWindowAlpha(1)")

    let bounds = StashSurface.windowBounds(windowID: wid, pid: pid)
    expect(bounds != nil && abs((bounds?.width ?? 0) - 240) <= 2 && abs((bounds?.height ?? 0) - 150) <= 2,
           "StashSurface.windowBounds reads live single-window Quartz bounds")
    expect(StashSurface.windowBounds(windowID: wid, pid: pid + 1) == nil
        && StashSurface.windowBounds(windowID: 0, pid: pid) == nil,
           "StashSurface.windowBounds rejects wrong PIDs and kCGNullWindowID")

    let height = DisplayCatalog.primaryHeight()
    let negative = CGRect(x: -70, y: -50, width: 240, height: 150)
    probe.setFrame(StashGeometryPolicy.appKitRect(fromQuartz: negative, primaryHeight: height), display: false)
    expect(LiveWindowServer.wait {
        guard let observed = StashSurface.windowBounds(windowID: wid, pid: pid) else { return false }
        return WindowRecoveryPolicy.framesMatch(observed, negative)
            && WindowRecoveryPolicy.framesMatch(StashGeometryPolicy.cgRect(fromAppKit: probe.frame,
                                                                          primaryHeight: height), observed)
    }, "WindowServer reports negative Quartz X and Y after real AppKit placement")
}

@MainActor private func checkClampedFallbackPersistence(at url: URL,
                                                        expect: @escaping (Bool, String) -> Void) {
    do {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let alphaStore: [String: Any] = [
            "version": 4,
            "globalDefaults": [
                "fallbackToMinimizeWhenClamped": false,
                "motion": "nudge"
            ]
        ]
        try JSONSerialization.data(withJSONObject: alphaStore).write(to: url, options: .atomic)
    } catch {
        expect(false, "failed to seed pre-fix alpha store fixture")
        return
    }
    let repo = SettingsRepository(at: url)
    expect(repo.document.globalDefaults.fallbackToMinimizeWhenClamped == true
        && repo.document.globalDefaults.motion == .nudge,
           "early opt-in alpha fallbackToMinimizeWhenClamped=false does not poison the default-on preference")
    expect(repo.update { $0.globalDefaults.fallbackToMinimizeWhenClamped = false },
           "explicitly disabling clamped minimize fallback persists cleanly")
    expect(SettingsRepository(at: url).document.globalDefaults.fallbackToMinimizeWhenClamped == false,
           "explicitly disabled clamped minimize fallback reloads as false")
    expect(repo.update { $0.globalDefaults.fallbackToMinimizeWhenClamped = true }
        && SettingsRepository(at: url).document.globalDefaults.fallbackToMinimizeWhenClamped == true,
           "re-enabling clamped minimize fallback reloads as true")
}
