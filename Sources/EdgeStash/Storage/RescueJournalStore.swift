import Combine
import Foundation

final class RescueJournalStore: ObservableObject {
    static let shared = RescueJournalStore(settingsURL: PreferenceStore.fileURL)
    let objectWillChange = ObservableObjectPublisher()
    private let settingsURL: URL
    private let lock = NSLock()
    private var snapshot: [RescueDossier] = []
    private var failed = false

    var records: [RescueDossier] { lock.lock(); defer { lock.unlock() }; return snapshot }
    var rescueSaveFailed: Bool { lock.lock(); defer { lock.unlock() }; return failed }

    init(settingsURL: URL) {
        self.settingsURL = settingsURL
        do { snapshot = try Self.read(at: settingsURL) }
        catch { PreferenceStore.reportFailure(error); failed = true }
    }

    private static func readJournal(at settingsURL: URL) throws -> [RescueDossier]? {
        let directory = settingsURL.deletingLastPathComponent()
        var readFailure: Error?
        for name in ["rescues.json", "rescues.previous.json"] {
            do {
                guard let data = try PreferenceStore.readData(at: directory.appendingPathComponent(name)) else { continue }
                return try JSONDecoder().decode([RescueDossier].self, from: data)
            } catch { readFailure = error }
        }
        if let readFailure { throw readFailure }
        return nil
    }

    private static func read(at url: URL) throws -> [RescueDossier] {
        if let journal = try readJournal(at: url) { return journal }
        guard let data = try PreferenceStore.legacyField("rescues", at: url) else { return [] }
        return try JSONDecoder().decode([RescueDossier].self, from: data)
    }

    private static func write(_ records: [RescueDossier], at url: URL) throws {
        let data = try JSONEncoder().encode(records)
        let directory = url.deletingLastPathComponent()
        // Either valid copy must contain every newly acknowledged hidden window.
        try PreferenceStore.write(data, to: directory.appendingPathComponent("rescues.previous.json"))
        try PreferenceStore.write(data, to: directory.appendingPathComponent("rescues.json"))
    }

    static func migrateLegacyIfNeeded(at url: URL) -> Bool {
        do {
            try PreferenceStore.withRuntimeWriteLock(at: url) {
                if try readJournal(at: url) != nil { return }
                guard let data = try PreferenceStore.legacyField("rescues", at: url) else { return }
                try write(JSONDecoder().decode([RescueDossier].self, from: data), at: url)
            }
            return true
        } catch { PreferenceStore.reportFailure(error); return false }
    }

    @discardableResult
    func saveRescues(_ records: [RescueDossier], replacing expected: [RescueDossier]) -> Bool {
        lock.lock()
        let saved: Bool
        do {
            try PreferenceStore.withRuntimeWriteLock(at: settingsURL) {
                guard try Self.read(at: settingsURL) == expected else {
                    throw NSError(domain: "EdgeStash.RescueStoreChanged", code: 1)
                }
                try Self.write(records, at: settingsURL)
            }
            snapshot = records
            saved = true
        } catch { PreferenceStore.reportFailure(error); saved = false }
        failed = !saved
        lock.unlock()
        if Thread.isMainThread { objectWillChange.send() }
        else { DispatchQueue.main.async { [weak self] in self?.objectWillChange.send() } }
        return saved
    }

    @discardableResult
    func upsert(_ dossier: RescueDossier, replacing expected: RescueDossier? = nil) -> Bool {
        let previous = records
        var next = previous
        if let expected {
            guard expected.subject == dossier.subject, let i = next.firstIndex(of: expected) else { return false }
            next[i] = dossier
        } else if !next.contains(dossier) {
            next.append(dossier)
        }
        return saveRescues(next, replacing: previous)
    }

    /// A delayed completion may retire only its own acknowledged record.
    /// The same PID/window numbers can belong to a later process.
    @discardableResult
    func remove(_ expected: RescueDossier) -> Bool {
        let previous = records
        guard let index = previous.firstIndex(of: expected) else { return false }
        var next = previous
        next.remove(at: index)
        return saveRescues(next, replacing: previous)
    }
}
