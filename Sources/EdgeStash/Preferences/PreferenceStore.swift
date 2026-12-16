import Foundation
import Darwin

enum PreferenceSignal {
    static let didChange = Notification.Name("EdgeStash.preferencesChanged")
    static let menuBarVisibilityDidChange = Notification.Name("EdgeStash.menuBarVisibilityChanged")
}

enum PreferenceStore {
    static let fileURL: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("EdgeStash", isDirectory: true).appendingPathComponent("store.json")
    }()

    static func reportFailure(_ error: Error) {
        let cause = error as NSError
        NSLog("[EdgeStash] Local persistence failed: %@ %ld", cause.domain, cause.code)
        StashDiagnostics.recordFailure(
            category: .persistenceFailed,
            event: "persistence.failed",
            reason: "\(cause.domain)_\(cause.code)",
            details: ["domain": cause.domain, "code": "\(cause.code)"],
            throttleKey: "persistence:\(cause.domain):\(cause.code)"
        )
    }

    static func readData(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain
            && [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return nil }
    }

    static func write(_ data: Data, to url: URL) throws {
        try makeDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func makeDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    // A stable directory descriptor survives the atomic renames of its journal files.
    static func withRuntimeWriteLock(at settingsURL: URL, _ body: () throws -> Void) throws {
        let directory = settingsURL.deletingLastPathComponent()
        try makeDirectory(directory)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        try body()
    }

    // An absent field in a valid primary document is authoritative; do not resurrect an older copy.
    static func legacyField(_ name: String, at settingsURL: URL) throws -> Data? {
        var readFailure: Error?
        for url in [settingsURL, settingsURL.deletingLastPathComponent().appendingPathComponent("store.previous.json")] {
            let object: [String: Any]
            do {
                guard let data = try readData(at: url) else { continue }
                guard let dictionary = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                object = dictionary
            } catch { readFailure = error; continue }
            guard let field = object[name], !(field is NSNull) else { return nil }
            return try JSONSerialization.data(withJSONObject: field, options: .fragmentsAllowed)
        }
        if let readFailure { throw readFailure }
        return nil
    }

    static let staleKeyPrefixes = ["EdgeStash", "EdgeBar", "es."]
    static func sweepStaleDefaultKeys(in defaults: UserDefaults) {
        for key in defaults.dictionaryRepresentation().keys where staleKeyPrefixes.contains(where: key.hasPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
