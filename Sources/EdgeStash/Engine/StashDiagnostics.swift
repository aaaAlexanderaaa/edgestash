import EdgeStashLogic
import Foundation

/// A package-level diagnostic flag is independent of compiler optimization.
/// Ordinary Release never creates the log directory unless timed local file
/// logging is enabled. An always-on bounded in-memory ring buffer records
/// structured failure transitions with zero routine disk I/O.
enum StashDiagnostics {
    static let isBuildEnabled: Bool = {
        #if DEBUG
        return true
        #else
        return Bundle.main.object(forInfoDictionaryKey: "EdgeStashRuntimeDiagnostics") as? Bool == true
        #endif
    }()

    static let logDirectoryURL: URL = FileManager.default
        .urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/EdgeStash", isDirectory: true)

    private static let stateLock = NSLock()
    private static var cachedWriter: StashDiagnosticWriter?
    private static var timedLoggingUntilValue: Date?
    private static var failureRing = FailureDiagnosticRingBuffer()
    private static var failureThrottle: [String: TimeInterval] = [:]
    private static var failureObserver: (() -> Void)?
    private static var notifyScheduled = false
    private static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static var isEnabled: Bool {
        isBuildEnabled || isTimedFileLoggingActive
    }

    static var isTimedFileLoggingActive: Bool {
        let now = Date()
        var expiredWriter: StashDiagnosticWriter?
        var shouldNotify = false
        let active: Bool = withLock {
            guard let until = timedLoggingUntilValue else { return false }
            if TimedDiagnosticLogPolicy.isActive(until: until, now: now) {
                return true
            }
            timedLoggingUntilValue = nil
            shouldNotify = true
            if !isBuildEnabled {
                expiredWriter = cachedWriter
            }
            return false
        }
        expiredWriter?.close()
        if shouldNotify { notifyObserver() }
        return active
    }

    static var timedFileLoggingUntil: Date? {
        _ = isTimedFileLoggingActive
        return withLock { timedLoggingUntilValue }
    }

    static var timedFileLoggingRemainingSeconds: Int {
        let now = Date()
        let until = timedFileLoggingUntil
        return TimedDiagnosticLogPolicy.remainingSeconds(until: until, now: now)
    }

    static func enableTimedFileLogging(duration: TimeInterval = TimedDiagnosticLogPolicy.defaultDuration) {
        let until = TimedDiagnosticLogPolicy.expirationDate(startingAt: Date(), duration: duration)
        withLock {
            timedLoggingUntilValue = until
        }
        record("diagnostics.timed-logging-started", ["durationSeconds": Int(duration)])
        notifyObserver()
    }

    static func disableTimedFileLogging() {
        let wasActive = isTimedFileLoggingActive
        if wasActive {
            record("diagnostics.timed-logging-stopped")
        }
        let writerToClose: StashDiagnosticWriter? = withLock {
            timedLoggingUntilValue = nil
            return isBuildEnabled ? nil : cachedWriter
        }
        writerToClose?.close()
        notifyObserver()
    }

    static func start() {
        record("app.start", [
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "configuration": Bundle.main.object(forInfoDictionaryKey: "EdgeStashBuildConfiguration") as? String ?? "unknown"
        ])
    }

    static func record(_ event: String, _ fields: @autoclosure () -> [String: Any] = [:],
                       throttleKey: String? = nil) {
        guard isEnabled else { return }
        activeWriter()?.append(event, fields: fields(), throttleKey: throttleKey)
    }

    /// Always records into the bounded in-memory failure ring buffer (zero
    /// routine disk I/O), and forwards to the JSONL writer when file logging is active.
    static func recordFailure(
        category: FailureDiagnosticCategory,
        event: String,
        reason: String,
        appBundleID: String? = nil,
        details: [String: String] = [:],
        throttleKey: String? = nil
    ) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let entry: FailureDiagnosticEntry? = withLock {
            if let key = throttleKey {
                if let previous = failureThrottle[key], uptime - previous < 5 {
                    return nil
                }
                if failureThrottle.count >= 512 {
                    failureThrottle.removeAll()
                }
                failureThrottle[key] = uptime
            }
            let timestamp = isoFormatter.string(from: now)
            return failureRing.append(
                timestampISO8601: timestamp,
                uptime: uptime,
                category: category,
                event: event,
                reason: reason,
                appBundleID: appBundleID,
                details: details
            )
        }
        guard let entry else { return }
        notifyObserver()
        if isEnabled {
            var payload: [String: Any] = [
                "category": entry.category.rawValue,
                "reason": entry.reason
            ]
            if let app = entry.appBundleID {
                payload["app"] = app
            }
            if !entry.details.isEmpty {
                payload["details"] = entry.details
            }
            activeWriter()?.append(entry.event, fields: payload, throttleKey: throttleKey)
        }
    }

    static func failureSnapshot() -> (entries: [FailureDiagnosticEntry], summary: FailureDiagnosticSummary) {
        withLock {
            (failureRing.entries, failureRing.summary)
        }
    }

    static func clearFailures() {
        withLock {
            failureRing.clear()
            failureThrottle.removeAll()
        }
        notifyObserver()
    }

    static func setFailureObserver(_ observer: (() -> Void)?) {
        withLock {
            failureObserver = observer
        }
    }

    static func flush() {
        let writer = withLock { cachedWriter }
        writer?.flush()
    }

    private static func activeWriter() -> StashDiagnosticWriter? {
        guard isEnabled else { return nil }
        return withLock {
            if let cachedWriter { return cachedWriter }
            let writer = StashDiagnosticWriter(directory: logDirectoryURL)
            cachedWriter = writer
            return writer
        }
    }

    private static func notifyObserver() {
        let shouldDispatch: Bool = withLock {
            guard failureObserver != nil, !notifyScheduled else { return false }
            notifyScheduled = true
            return true
        }
        guard shouldDispatch else { return }
        DispatchQueue.main.async {
            let callback: (() -> Void)? = withLock {
                notifyScheduled = false
                return failureObserver
            }
            callback?()
        }
    }

    private static func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}

/// One serial writer, two files of at most 2 MiB each. No titles, keystrokes,
/// window contents, or network transport. Repeated AX failures are rate-limited.
final class StashDiagnosticWriter {
    private let directory: URL
    private let maximumBytes: UInt64
    private let queue = DispatchQueue(label: "top.whatif.edgestash.diagnostics", qos: .utility)
    private let runID = UUID().uuidString
    private let formatter = ISO8601DateFormatter()
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private var lastFailures: [String: TimeInterval] = [:]
    private var reportedFailure = false

    init(directory: URL, maximumBytes: UInt64 = 2 * 1_024 * 1_024) {
        self.directory = directory
        self.maximumBytes = maximumBytes
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }

    func append(_ event: String, fields: [String: Any], throttleKey: String? = nil) {
        let date = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        queue.async { [self] in
            if let key = throttleKey {
                if let previous = lastFailures[key], uptime - previous < 5 { return }
                if lastFailures.count >= 512 { lastFailures.removeAll() }
                lastFailures[key] = uptime
            }
            var row = fields
            row["event"] = event
            row["time"] = formatter.string(from: date)
            row["uptime"] = uptime
            row["run"] = runID
            row["process"] = ProcessInfo.processInfo.processIdentifier
            do {
                var data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                data.append(0x0a)
                guard data.count <= maximumBytes else { return }
                try openIfNeeded()
                if size + UInt64(data.count) > maximumBytes { try rotate() }
                try handle?.write(contentsOf: data)
                size += UInt64(data.count)
            } catch {
                if !reportedFailure {
                    let failure = error as NSError
                    NSLog("[EdgeStash] Diagnostic log unavailable: %@ %ld", failure.domain, failure.code)
                    reportedFailure = true
                }
            }
        }
    }

    func flush() { queue.sync {} }

    func close() {
        queue.async { [self] in
            try? handle?.close()
            handle = nil
            size = 0
        }
    }

    private var current: URL { directory.appendingPathComponent("runtime.jsonl") }

    private func openIfNeeded() throws {
        guard handle == nil else { return }
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        if !files.fileExists(atPath: current.path) {
            guard files.createFile(atPath: current.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        handle = try FileHandle(forWritingTo: current)
        size = try handle!.seekToEnd()
    }

    private func rotate() throws {
        try handle?.close()
        handle = nil
        let previous = directory.appendingPathComponent("runtime.previous.jsonl")
        let files = FileManager.default
        if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
        try files.moveItem(at: current, to: previous)
        try openIfNeeded()
    }
}
