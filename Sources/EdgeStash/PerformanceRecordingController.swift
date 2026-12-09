import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Used only by an explicit recording. Inspection does not create the directory.
struct PerformanceRecordingFiles {
    let root: URL
    private let files = FileManager.default
    struct Job {
        let process: Process
        let input: FileHandle
        let directory: URL
    }

    private func acquire(create: Bool, wait: Bool = false) throws -> FileHandle? {
        if create {
            try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        guard lstat(root.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR),
              info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw CocoaError(.fileReadNoPermission) }
        let fd = open(root.appendingPathComponent(".lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, wait ? LOCK_EX : LOCK_EX | LOCK_NB) == 0 else {
            let busy = errno == EWOULDBLOCK
            try? handle.close()
            if busy { return nil }
            throw CocoaError(.fileWriteUnknown)
        }
        return handle
    }

    func waitForOtherRecorder() {
        // A different copy holds the lease. Sleep on its release, never poll CPU.
        if let lock = try? acquire(create: false, wait: true) { try? lock.close() }
    }

    private func runs() throws -> [URL] {
        try files.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey],
                                      options: [.skipsHiddenFiles]).compactMap { url -> (URL, Date)? in
            guard UUID(uuidString: url.lastPathComponent) != nil,
                  let values = try? url.resourceValues(forKeys: [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false else { return nil }
            return (url, values.creationDate ?? .distantPast)
        }.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    func report(in run: URL) -> URL? {
        let url = run.appendingPathComponent("report.md")
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(), info.st_size > 0, info.st_size <= 128 * 1024 else { return nil }
        // An initial report without even one sample must not replace the last usable report.
        guard lstat(run.appendingPathComponent("samples.jsonl").path, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), info.st_size > 0 else { return nil }
        return url
    }

    func contents(of url: URL) -> Data? {
        guard report(in: url.deletingLastPathComponent()) == url else { return nil }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_uid == getuid(), info.st_size > 0, info.st_size <= 128 * 1024 else { return nil }
        return try? handle.read(upToCount: 128 * 1024)
    }

    func inspect() throws -> (busy: Bool, latest: URL?) {
        guard files.fileExists(atPath: root.path) else { return (false, nil) }
        guard let lock = try acquire(create: false) else { return (true, nil) }
        defer { try? lock.close() }
        return (false, try runs().lazy.compactMap { report(in: $0) }.first)
    }

    // One in-flight capture across app copies and relaunches. Use explicit
    // stdout, not inherited random descriptors or a PID stored on disk.
    func launch(helper: URL, ended: @escaping @Sendable (Process) -> Void) throws -> Job? {
        guard files.isExecutableFile(atPath: helper.path) else { throw CocoaError(.fileNoSuchFile) }
        guard let lock = try acquire(create: true) else { return nil }
        defer { try? lock.close() }
        let existing = try runs()
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let child = Process(), pipe = Pipe()
        child.executableURL = helper
        child.arguments = ["watch", "--output", directory.path, "--seconds", "3600"]
        child.standardInput = pipe
        child.standardOutput = lock  // silent helper; its fd 1 holds the lease through exit
        child.standardError = FileHandle.nullDevice
        child.terminationHandler = ended
        do { try child.run() }
        catch {
            try? files.removeItem(at: directory) // just-created empty directory
            throw error
        }
        // Keep the preceding two usable reports even if this run fails to start.
        var kept = 0
        for old in existing {
            if report(in: old) != nil, kept < 2 { kept += 1; continue }
            for name in ["report.md", "samples.jsonl"] { _ = unlink(old.appendingPathComponent(name).path) }
            _ = rmdir(old.path)  // Never recursively remove files someone added.

        }
        return Job(process: child, input: pipe.fileHandleForWriting, directory: directory)
    }
}

#if canImport(AppKit)
import AppKit
import Combine
import UniformTypeIdentifiers

final class PerformanceRecordingController: ObservableObject {
    static let shared = PerformanceRecordingController()
    enum Phase { case idle, starting, recording, stopping, anotherCopy }
    @Published private(set) var phase: Phase = .idle { didSet { changed?() } }
    @Published private(set) var latest: URL? { didSet { changed?() } }
    var changed: (() -> Void)?
    var primaryTitle: String {
        switch phase {
        case .idle: return L10n.text("performance.start")
        case .starting: return L10n.text("performance.starting")
        case .recording: return L10n.text("performance.stop")
        case .stopping: return L10n.text("performance.stopping")
        case .anotherCopy: return L10n.text("performance.inUse")
        }
    }
    var primaryEnabled: Bool { phase == .idle || phase == .recording }

    private let work = DispatchQueue(label: "top.whatif.edgestash.performance-files", qos: .utility)
    private let files = PerformanceRecordingFiles(root: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EdgeStash/PerformanceRecordings", isDirectory: true))
    private var job: PerformanceRecordingFiles.Job?  // work queue only
    private var inspecting = false, awaitingLease = false, saveOnStop = false, choosingFile = false  // main queue only

    private func waitForOtherCopy() {
        phase = .anotherCopy
        guard !awaitingLease else { return }
        awaitingLease = true
        DispatchQueue.global(qos: .utility).async { [self] in
            files.waitForOtherRecorder()
            DispatchQueue.main.async { [self] in awaitingLease = false; refresh() }
        }
    }

    func refresh() {
        guard !inspecting, phase == .idle || phase == .anotherCopy else { return }
        inspecting = true
        work.async { [self] in
            let state = try? files.inspect()
            DispatchQueue.main.async { [self] in
                inspecting = false
                guard let state, phase == .idle || phase == .anotherCopy else { return }
                if state.busy { waitForOtherCopy() }
                else { latest = state.latest; phase = .idle }
            }
        }
    }

    func start() {
        guard phase == .idle else { return }
        phase = .starting
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/EdgeStashPerformanceRecorder")
        work.async { [self] in
            do {
                let new = try files.launch(helper: helper) { [weak self] child in
                    guard let self else { return }
                    self.work.async { self.ended(child) }
                }
                job = new
                DispatchQueue.main.async { [self] in
                    if new == nil { waitForOtherCopy() } else { phase = .recording }
                }
            } catch {
                DispatchQueue.main.async { [self] in phase = .idle; showError("performance.startFailed") }
            }
        }
    }

    func stopAndSave() {
        // The automatic finish can win while a tracked menu item is selected.
        if phase == .idle { saveLast(); return }
        guard phase == .recording else { return }
        saveOnStop = true; phase = .stopping
        work.async { [self] in try? job?.input.close() }
    }

    private func ended(_ child: Process) {
        guard let current = job, current.process === child else { return }
        try? current.input.close()
        job = nil
        let report = files.report(in: current.directory)
        DispatchQueue.main.async { [self] in
            if let report { latest = report }
            let askedToSave = saveOnStop
            saveOnStop = false; phase = .idle
            if askedToSave {
                if let report { export(report) } else { showError("performance.noReport") }
            } else if report == nil, child.terminationStatus != 0 {
                showError("performance.noReport")
            }
        }
    }

    func saveLast() { if let latest { export(latest) } }

    private func export(_ source: URL) {
        guard !choosingFile else { return }
        choosingFile = true
        work.async { [self] in
            // Snapshot only the short report before a save panel can outlive it.
            let bytes = files.contents(of: source)
            DispatchQueue.main.async { [self] in
                guard let bytes else { choosingFile = false; showError("performance.noReport"); return }
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "EdgeStash Performance Report.md"
                panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
                panel.canCreateDirectories = true
                NSApp.activate(ignoringOtherApps: true)
                panel.begin { [self] response in
                    choosingFile = false
                    guard response == .OK, let destination = panel.url else { return }
                    work.async {
                        do { try bytes.write(to: destination, options: .atomic) }
                        catch { DispatchQueue.main.async { self.showError("performance.saveFailed") } }
                    }
                }
            }
        }
    }

    private func showError(_ key: String) {
        EdgeAlert.run(style: .warning, title: L10n.text("performance.title"), detail: L10n.text(key), buttons: [L10n.text("performance.ok")])
    }
}
#endif
