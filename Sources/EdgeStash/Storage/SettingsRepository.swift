import Combine
import Foundation

/// The one source of truth for ordinary preferences. Runtime journals have separate lifetimes.
final class SettingsRepository: ObservableObject {
    static let shared = SettingsRepository(at: PreferenceStore.fileURL, syncsLocalization: true)
    let objectWillChange = ObservableObjectPublisher()
    private let url: URL
    private let syncsLocalization: Bool
    private var missedInitialRead = false
    private var needsRuntimeMigration = false
    private(set) var document = StoredDocumentV4()
    private(set) var lastSaveFailed = false

    init(at url: URL, syncsLocalization: Bool = false) {
        self.url = url
        self.syncsLocalization = syncsLocalization
        load()
    }

    private func load() {
        needsRuntimeMigration = false
        missedInitialRead = false
        var damaged = false
        for candidate in [url, sibling("store.previous.json")] {
            do {
                guard let data = try PreferenceStore.readData(at: candidate) else { continue }
                document = try JSONDecoder().decode(StoredDocumentV4.self, from: data)
            } catch {
                damaged = true
                continue
            }
            document.partiallyDecoded = document.partiallyDecoded || damaged || candidate != url
            lastSaveFailed = document.partiallyDecoded || document.sourceVersion > StoredDocumentV4.currentVersion
            if document.sourceVersion < StoredDocumentV4.currentVersion {
                needsRuntimeMigration = !migrateRuntimeRecords()
                if needsRuntimeMigration { lastSaveFailed = true }
                else if !document.partiallyDecoded {
                    do { try write(document); document.markPersisted() }
                    catch { PreferenceStore.reportFailure(error); lastSaveFailed = true }
                }
            }
            if syncsLocalization { L10n.shared.setPreference(document.appLanguage ?? .system) }
            return
        }
        document.partiallyDecoded = damaged
        needsRuntimeMigration = damaged
        missedInitialRead = damaged
        lastSaveFailed = damaged
        if syncsLocalization { L10n.shared.setPreference(document.appLanguage ?? .system) }
    }

    @discardableResult
    func update(_ edit: (inout StoredDocumentV4) -> Void) -> Bool {
        let prior = document
        if missedInitialRead { load() }
        var next = document
        edit(&next)
        guard next != prior || lastSaveFailed else { return true }
        guard document.sourceVersion <= StoredDocumentV4.currentVersion,
              next.labConfigs.values.allSatisfy({ if case .object = $0 { return true }; return false })
        else { return failed() }
        // Never replace the only legacy runtime data on a failed migration or unreadable load.
        if needsRuntimeMigration {
            guard migrateRuntimeRecords() else { return failed() }
            needsRuntimeMigration = false
        }
        do { try write(next) } catch { PreferenceStore.reportFailure(error); return failed() }
        let domains = Self.changes(from: prior, to: next)
        objectWillChange.send()
        next.markPersisted()
        document = next
        lastSaveFailed = false
        if syncsLocalization { L10n.shared.setPreference(next.appLanguage ?? .system) }
        if !domains.isEmpty {
            NotificationCenter.default.post(name: PreferenceSignal.didChange, object: self, userInfo: ["domains": domains])
            if domains.contains(.menuBar) {
                NotificationCenter.default.post(name: PreferenceSignal.menuBarVisibilityDidChange, object: self)
            }
        }
        return true
    }

    private func failed() -> Bool {
        if !lastSaveFailed {
            objectWillChange.send()
            lastSaveFailed = true
        }
        return false
    }

    private func migrateRuntimeRecords() -> Bool {
        RescueJournalStore.migrateLegacyIfNeeded(at: url) && ScreenSetStore.migrateLegacyIfNeeded(at: url)
    }

    private func sibling(_ name: String) -> URL { url.deletingLastPathComponent().appendingPathComponent(name) }

    private func write(_ value: StoredDocumentV4) throws {
        let payload = try JSONEncoder().encode(value)
        if let bytes = try PreferenceStore.readData(at: url) {
            let previous = try? JSONDecoder().decode(StoredDocumentV4.self, from: bytes)
            guard (previous?.sourceVersion ?? 0) <= StoredDocumentV4.currentVersion else {
                throw CocoaError(.fileWriteUnknown)
            }
            let suffix = previous?.partiallyDecoded == false ? "previous" : "damaged"
            try PreferenceStore.write(bytes, to: sibling("store.\(suffix).json"))
        }
        try PreferenceStore.write(payload, to: url)
    }

    private static func changes(from old: StoredDocumentV4, to new: StoredDocumentV4) -> Set<PreferenceChangeDomain> {
        var result: Set<PreferenceChangeDomain> = []
        if old.globalDefaults != new.globalDefaults || old.launchAtLogin != new.launchAtLogin ||
            old.appLanguage != new.appLanguage ||
            old.advisedSeamRevealLimitation != new.advisedSeamRevealLimitation { result.insert(.general) }
        if old.captureScope != new.captureScope || old.excludedBundleIDs != new.excludedBundleIDs { result.insert(.apps) }
        for id in Set(old.apps.keys).union(new.apps.keys) where old.apps[id] != new.apps[id] {
            var before = old.apps[id], after = new.apps[id]
            if before?.chord != after?.chord || before?.chordScope != after?.chordScope {
                result.insert(.shortcuts)
            }
            before?.chord = nil; after?.chord = nil
            before?.chordScope = nil; after?.chordScope = nil
            if before != after { result.insert(.apps) }
        }
        if old.transientKey != new.transientKey || old.transientMods != new.transientMods || old.expandAllChord != new.expandAllChord {
            result.insert(.shortcuts)
        }
        if old.edgeMap != new.edgeMap || old.dockClearance != new.dockClearance { result.insert(.displays) }
        if old.showsMenuBarToggle != new.showsMenuBarToggle { result.insert(.menuBar) }
        let ids = Set(old.enabledLabs.keys).union(new.enabledLabs.keys).union(old.labConfigs.keys).union(new.labConfigs.keys)
        for id in ids where old.enabledLabs[id] != new.enabledLabs[id] || old.labConfigs[id] != new.labConfigs[id] {
            result.insert(.labs(id))
        }
        return result
    }
}
