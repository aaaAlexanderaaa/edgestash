import Combine
import EdgeStashLogic
import Foundation

final class ScreenSetStore: ObservableObject {
    static let shared = ScreenSetStore(settingsURL: PreferenceStore.fileURL)
    let objectWillChange = ObservableObjectPublisher()
    private let settingsURL: URL
    private var missedInitialRead = false
    private var configurations: [StoredScreenSet] = []
    private(set) var saveFailed = false

    var storedScreenSets: [StoredScreenSet] {
        get { configurations }
        set {
            guard configurations != newValue || saveFailed else { return }
            do {
                var next = newValue
                try PreferenceStore.withRuntimeWriteLock(at: settingsURL) {
                    if missedInitialRead {
                        let recovered = ScreenSetMemoryCoordinator.startingFresh(try Self.read(at: settingsURL))
                        let edited = Set(newValue.map(\.fingerprint))
                        next += recovered.filter { !edited.contains($0.fingerprint) }
                    }
                    try PreferenceStore.write(JSONEncoder().encode(next), to: Self.file(at: settingsURL))
                }
                missedInitialRead = false
                configurations = next
                saveFailed = false
            } catch { PreferenceStore.reportFailure(error); saveFailed = true }
            objectWillChange.send()
        }
    }

    init(settingsURL: URL) {
        self.settingsURL = settingsURL
        do {
            let loaded = try Self.read(at: settingsURL)
            configurations = ScreenSetMemoryCoordinator.startingFresh(loaded)
            if !loaded.isEmpty && !FileManager.default.fileExists(atPath: Self.file(at: settingsURL).path) {
                saveFailed = !Self.migrateLegacyIfNeeded(at: settingsURL)
            }
        } catch {
            PreferenceStore.reportFailure(error)
            missedInitialRead = true
            saveFailed = true
        }
    }

    private static func file(at settingsURL: URL) -> URL {
        settingsURL.deletingLastPathComponent().appendingPathComponent("screen-sets.json")
    }

    private static func read(at url: URL) throws -> [StoredScreenSet] {
        if let data = try PreferenceStore.readData(at: file(at: url)) {
            return try JSONDecoder().decode([StoredScreenSet].self, from: data)
        }
        guard let data = try PreferenceStore.legacyField("screenSets", at: url) else { return [] }
        return try JSONDecoder().decode([StoredScreenSet].self, from: data)
    }

    static func migrateLegacyIfNeeded(at url: URL) -> Bool {
        do {
            try PreferenceStore.withRuntimeWriteLock(at: url) {
                if let data = try PreferenceStore.readData(at: file(at: url)) {
                    _ = try JSONDecoder().decode([StoredScreenSet].self, from: data)
                    return
                }
                guard let data = try PreferenceStore.legacyField("screenSets", at: url) else { return }
                let sets = try JSONDecoder().decode([StoredScreenSet].self, from: data)
                try PreferenceStore.write(JSONEncoder().encode(sets), to: file(at: url))
            }
            return true
        } catch { PreferenceStore.reportFailure(error); return false }
    }
}
