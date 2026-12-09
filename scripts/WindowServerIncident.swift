import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Shared by the two on-demand helpers; never linked into the app process.
enum WindowServerIncident {
    struct Problem: LocalizedError, CustomStringConvertible {
        var description: String
        var errorDescription: String? { description }
        init(_ description: String) { self.description = description }
    }

    struct Options {
        let output: URL
        var seconds = 900, interval = 2, after = 10
        var threshold = 80.0

        init(_ arguments: [String]) throws {
            let keys = ["--output", "--seconds", "--interval", "--after", "--threshold"]
            var options: [String: String] = [:]
            var args = arguments.makeIterator()
            while let key = args.next() {
                guard keys.contains(key), options[key] == nil, let value = args.next(),
                      !value.isEmpty, !value.hasPrefix("--") else { throw Problem("Invalid or duplicate watch option: \(key)") }
                options[key] = value
            }
            guard let directory = options["--output"] else { throw Problem("watch requires --output DIR") }
            output = URL(fileURLWithPath: directory, isDirectory: true)
            func integer(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
                guard let raw = options[key] else { return fallback }
                guard let n = Int(raw), range.contains(n) else { throw Problem("\(key) must be \(range)") }
                return n
            }
            seconds = try integer("--seconds", 900, 1...7200)
            interval = try integer("--interval", 2, 1...10)
            after = try integer("--after", 10, 0...60)
            if let raw = options["--threshold"] {
                guard let n = Double(raw), n.isFinite, n > 0, n <= 10000 else { throw Problem("--threshold must be >0 and <=10000") }
                threshold = n
            }
        }
    }

    struct Reading {
        var pid: Int, start: String, cpu: Double
        var verifiedOwner = true
    }
    typealias Snapshot = [String: [Reading]]
    static let names = ["WindowServer", "EdgeStash"]

    // ps ucomm is the accounting name, not argv or an executable path. Ignore
    // other rows before decoding any CPU time; only the two named roles survive.
    #if canImport(Darwin)
    private static let serverUID = getpwnam("_windowserver").map { $0.pointee.pw_uid }
    #else
    private static let serverUID: uid_t? = nil // Linux has no macOS WindowServer.
    #endif
    static func parse(_ data: Data, serverUID: uid_t?, userUID: uid_t) -> Snapshot? {
        var rows: Snapshot = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let f = line.split(maxSplits: 8, whereSeparator: \.isWhitespace)
            guard f.count == 9 else { continue }
            let name = f[8].trimmingCharacters(in: .whitespaces)
            guard names.contains(name) else { continue }
            guard let pid = Int(f[0]), pid > 0, let uid = uid_t(f[1]) else { return nil }
            let parts = f[7].split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count) else { return nil }
            var days = 0
            if parts.count == 2 {
                guard let d = Int(parts[0]), d >= 0 else { return nil }; days = d
            }
            let clock = parts.last!.split(separator: ":", omittingEmptySubsequences: false)
            guard (2...3).contains(clock.count) else { return nil }
            var time = 0.0
            for (index, field) in clock.enumerated() {
                guard let v = Double(field), v.isFinite, v >= 0, index == 0 || v < 60 else { return nil }
                time = time * 60 + v
            }
            rows[name, default: []].append(Reading(pid: pid, start: f[2...6].joined(separator: " "),
                cpu: Double(days) * 86400 + time, verifiedOwner: uid == (name == "WindowServer" ? serverUID : userUID)))
        }
        return rows
    }

    // The bundled helper is a direct child of the app: macOS pgrep excludes
    // its own ancestors. Pin the OS-supplied parent and never adopt a sibling.
    final class LaunchHost {
        let pid: Int32
        private var start: String?
        init(_ pid: Int32) { self.pid = pid }
        func matches(_ parent: Int32) -> Bool { pid > 1 && pid == parent }
        func restrict(_ rows: inout Snapshot, parent: Int32) {
            let candidates = (rows["EdgeStash"] ?? []).filter { $0.pid == Int(pid) }
            guard matches(parent), candidates.count == 1, let row = candidates.first else {
                rows["EdgeStash"] = []; return
            }
            if row.verifiedOwner && start == nil { start = row.start }
            rows["EdgeStash"] = (start == nil || start == row.start) ? candidates : []
        }
    }

    typealias Command = (String, [String]) -> (Int32, Data)?
    static func snapshot(command: Command, withinDeadline: () -> Bool, serverUID: uid_t?, userUID: uid_t,
                         host: LaunchHost? = nil, parent: () -> Int32 = { getppid() }) -> Snapshot? {
        let pattern = host == nil ? "(WindowServer|EdgeStash)" : "WindowServer"
        guard let (found, list) = command("/usr/bin/pgrep", ["-x", pattern]),
              found == 0 || found == 1, withinDeadline() else { return nil }
        let tokens = String(decoding: list, as: UTF8.self).split(whereSeparator: \.isWhitespace)
        var pids = tokens.compactMap { Int32($0) }
        guard (found == 0) == !pids.isEmpty, pids.count == tokens.count,
              pids.count <= 32, pids.allSatisfy({ $0 > 0 }) else { return nil }
        if let host, host.matches(parent()), !pids.contains(host.pid) { pids.append(host.pid) }
        guard !pids.isEmpty else { return [:] }
        guard let (status, data) = command("/bin/ps", ["-p", pids.map(String.init).joined(separator: ","),
                                                       "-o", "pid=,uid=,lstart=,time=,ucomm="]),
              status == 0, !data.isEmpty, var rows = parse(data, serverUID: serverUID, userUID: userUID) else { return nil }
        if let host { host.restrict(&rows, parent: parent()) }
        return rows
    }

    private static func command(_ executable: String, _ arguments: [String]) -> (Int32, Data)? {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        p.environment = ["LC_ALL": "C", "TZ": "UTC"]
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            var data = Data(), overflow = false
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                if data.count + chunk.count > 65536 { overflow = true }
                if !overflow { data.append(chunk) }
            }
            p.waitUntilExit()
            return overflow ? nil : (p.terminationStatus, data)
        } catch { return nil }
    }

    // At most one pair in flight, even if the kernel stops servicing it.
    // Never signal another process. A late result belongs to its expired tick.
    private final class Sampler: @unchecked Sendable {
        let host: LaunchHost?
        init(host: LaunchHost?) { self.host = host }
        private let idle = DispatchSemaphore(value: 1)
        private final class Reply: @unchecked Sendable { var result: Snapshot? }
        func read() -> Snapshot? {
            guard idle.wait(timeout: .now()) == .success else { return nil }
            let done = DispatchSemaphore(value: 0), reply = Reply(), deadline = continuous() + 0.75
            DispatchQueue.global(qos: .utility).async { [self] in
                defer { done.signal(); idle.signal() }
                reply.result = snapshot(command: command, withinDeadline: { continuous() < deadline },
                                        serverUID: serverUID, userUID: getuid(), host: self.host)
            }
            guard done.wait(timeout: .now() + .milliseconds(750)) == .success, continuous() <= deadline else { return nil }
            return reply.result
        }
    }

    // Includes machine sleep, unlike an awake-only uptime counter. Never infer
    // whether a gap here means sleep, starvation, or a system stall.
    static func continuous() -> Double {
        #if canImport(Darwin)
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return Double(mach_continuous_time()) * Double(scale.numer) / Double(scale.denom) / 1e9
        #else
        var t = timespec()
        clock_gettime(CLOCK_BOOTTIME, &t)
        return Double(t.tv_sec) + Double(t.tv_nsec) / 1e9
        #endif
    }

    struct Metric: Codable {
        let state: String
        var pid: Int?
        var cpuPercent: Double?
    }
    struct Sample: Codable {
        var timestamp: String, elapsed: Double, intervalSeconds: Double?
        var windowServer: Metric, edgeStash: Metric
        var gap: Bool
    }
    struct Session {
        let options: Options
        var lastTime: Double?, previous: Snapshot?
        var count = 0, streak = 0, gaps = 0, valid = 0, simultaneous = 0
        var peak = 0.0
        var states: [String: [String: Int]] = [:]
        var trigger: (reason: String, time: String, elapsed: Double)?
        var context: [Sample] = [], lead: [Sample] = []

        mutating func observe(_ rows: Snapshot?, time: String, elapsed: Double) -> Sample {
            let dt = lastTime.map { elapsed - $0 }
            let gap = (dt ?? elapsed) >= Double(options.interval * 3)
            func metric(_ name: String) -> Metric {
                guard let rows else { return Metric(state: "unavailable") }
                let matches = rows[name] ?? []
                guard matches.count == 1 else { return Metric(state: matches.isEmpty ? "missing" : "multiple") }
                let r = matches[0]
                guard r.verifiedOwner else { return Metric(state: "unverified-owner") }
                guard let old = previous?[name], old.count == 1, old[0].verifiedOwner else { return Metric(state: "baseline", pid: r.pid) }
                guard r.pid == old[0].pid, r.start == old[0].start else { return Metric(state: "new-identity", pid: r.pid) }
                guard let dt, dt > 0, !gap else { return Metric(state: gap ? "after-gap" : "baseline", pid: r.pid) }
                guard r.cpu >= old[0].cpu else { return Metric(state: "counter-reset", pid: r.pid) }
                return Metric(state: "sampled", pid: r.pid, cpuPercent: (r.cpu - old[0].cpu) / dt * 100)
            }
            let ws = metric("WindowServer"), es = metric("EdgeStash")
            let row = Sample(timestamp: time, elapsed: elapsed, intervalSeconds: dt,
                             windowServer: ws, edgeStash: es, gap: gap)
            count += 1
            for (name, m) in zip(WindowServerIncident.names, [ws, es]) { states[name, default: [:]][m.state, default: 0] += 1 }
            if gap { gaps += 1 }
            if let w = ws.cpuPercent {
                peak = max(w, peak); valid += 1
                if es.cpuPercent != nil { simultaneous += 1 }
            }
            streak = (ws.cpuPercent ?? -1) >= options.threshold ? streak + 1 : 0
            if trigger == nil {
                lead.append(row)
                if lead.count > 6 { lead.removeFirst() }
                if gap || streak >= 3 {
                    let reason = gap ? (dt == nil ? "first observation delayed" : "observation gap") : "three consecutive high WindowServer intervals"
                    trigger = (reason, time, elapsed)
                    context = lead
                }
            } else if context.count < 10 { context.append(row) }
            previous = rows; lastTime = elapsed
            return row
        }

        func report(_ status: String) -> String {
            func fmt(_ n: Double?) -> String { n.map { String(format: "%.1f", $0) } ?? "n/a" }
            var detail: String
            if let trigger, let gap = context.first(where: { $0.elapsed == trigger.elapsed && $0.gap }) {
                detail = "No observations for \(fmt(gap.intervalSeconds ?? gap.elapsed)) s. CPU during that interval is unknown."
            } else if let trigger {
                let atTrigger = context.filter { $0.elapsed <= trigger.elapsed }.suffix(3)
                func average(_ key: KeyPath<Sample, Metric>) -> Double? {
                    let values = atTrigger.compactMap { row -> (Double, Double)? in
                        guard let pct = row[keyPath: key].cpuPercent, let dt = row.intervalSeconds else { return nil }
                        return (pct * dt, dt)
                    }
                    guard values.count == 3 else { return nil }
                    return values.map { $0.0 }.reduce(0,+) / values.map { $0.1 }.reduce(0,+)
                }
                let es = average(\.edgeStash).map { fmt($0) + "%" } ?? "not continuously measurable"
                detail = "During the three triggering intervals, WindowServer averaged \(fmt(average(\.windowServer)))%; EdgeStash CPU: \(es). These measure different processes, not a share of WindowServer."
            } else {
                detail = valid == 0 ? "Not enough verified WindowServer readings to assess sustained CPU." : "No sustained threshold crossing or sampling gap in the recorded intervals."
            }
            var lines = ["# EdgeStash performance report", "", "Status: \(status).",
                         "Trigger: " + (trigger.map { "\($0.reason) at \($0.time) (+\(fmt($0.elapsed)) s)." } ?? "none observed."),
                         detail, "\(count) observations; \(valid) valid WindowServer CPU intervals, \(simultaneous) with both processes measured; \(gaps) observation gaps.",
                         "WindowServer peak: " + (valid > 0 ? fmt(peak) + "%" : "not measured") + ". 100% is one CPU core.",
                         "Plan: up to \(options.seconds) s, every \(options.interval) s; trigger at ≥\(fmt(options.threshold))% for 3 consecutive intervals or a gap ≥\(3 * options.interval) s; up to \(options.after) s after the trigger.", ""]
            for name in WindowServerIncident.names {
                let counts = states[name] ?? [:]
                lines.append("\(name): " + counts.keys.sorted().map { "\($0)=\(counts[$0]!)" }.joined(separator: ", "))
            }
            let preview = trigger == nil ? lead : context
            if !preview.isEmpty {
                lines += ["", trigger == nil ? "Latest observations:" : "At first trigger:", "", "| UTC | WindowServer CPU % | EdgeStash CPU % |", "|---|---:|---:|"]
                for r in preview {
                    func cell(_ m: Metric) -> String { m.cpuPercent.map { fmt($0) } ?? m.state }
                    lines.append("| \(r.timestamp) | \(cell(r.windowServer)) | \(cell(r.edgeStash)) |")
                }
            }
            lines += ["", "Identity: exact accounting name and OS user (WindowServer service user or your user for EdgeStash), then PID and process start. In-app recordings measure only the EdgeStash process that launched the recorder. This does not verify a bundle signature.", "", "A provisional checkpoint means no final stop was recorded there. A gap is time without observations, not proof of a freeze. Missing, ambiguous or changed processes do not count as zero CPU. This watch neither pauses EdgeStash nor identifies a cause; low EdgeStash CPU does not rule out compositor work.", "", "No window or input content is recorded.", ""]
            return lines.joined(separator: "\n")
        }
    }

    // Interrupts wake the wait rather than abandoning the last complete sample.
    private final class Interrupt {
        private let wake = DispatchSemaphore(value: 0)
        private var sources: [DispatchSourceSignal] = []
        init(stopOnInputClose: Bool) {
            if stopOnInputClose {
                // Only the bundled helper receives the app-owned control pipe.
                DispatchQueue.global(qos: .utility).async { [wake] in
                    _ = try? FileHandle.standardInput.read(upToCount: 1)
                    wake.signal()
                }
            }
            for sig in [SIGINT, SIGTERM, SIGHUP] {
                _ = signal(sig, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                source.setEventHandler { [wake] in wake.signal() }
                source.resume(); sources.append(source)
            }
        }
        func wait(_ seconds: Double) -> Bool { wake.wait(timeout: .now() + max(seconds, 0)) == .success }
        deinit { for s in sources { s.cancel() } }
    }

    static func run(arguments: [String], stopOnInputClose: Bool = false, launchHost: LaunchHost? = nil) throws {
        let options = try Options(arguments), sampler = Sampler(host: launchHost), stop = Interrupt(stopOnInputClose: stopOnInputClose)
        try capture(options: options, now: continuous, read: sampler.read, wait: stop.wait)
    }

    static func capture(options o: Options, now: () -> Double, read: () -> Snapshot?,
                        wait: (Double) -> Bool) throws {
        let start = now()
        let oldMask = umask(0o077) // Standalone helper, including atomic report replacements.
        defer { _ = umask(oldMask) }
        let fm = FileManager.default, root = o.output
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let report = root.appendingPathComponent("report.md"), data = root.appendingPathComponent("samples.jsonl")
        let fd = open(data.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Problem("Cannot create samples.jsonl. Choose a fresh writable directory.") }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        let reportFD = open(report.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard reportFD >= 0 else {
            try? fm.removeItem(at: data)
            throw Problem("Cannot create report.md. Choose a fresh writable directory.")
        }
        close(reportFD)
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encoder = JSONEncoder()
        var session = Session(options: o)
        func save(_ status: String) throws {
            try Data(session.report(status).utf8).write(to: report, options: .atomic)
        }
        try save("recording; provisional checkpoint")
        var status = "time limit reached", lastCheckpoint = 0.0
        while true {
            let began = now(), rows = read(), end = now()
            // If suspended in the query itself, anchor the gap at return; do not
            // split a long interruption into two misleading midpoint intervals.
            let elapsed = (end - began <= 0.75 ? (began + end) / 2 : end) - start
            let triggered = session.trigger != nil
            let row = session.observe(rows, time: format.string(from: Date()), elapsed: elapsed)
            var encoded = try encoder.encode(row)
            encoded.append(0x0a)
            try stream.write(contentsOf: encoded)
            if (!triggered && session.trigger != nil) || session.count == 1 || elapsed - lastCheckpoint >= 30 {
                try save(session.trigger == nil ? "recording; provisional checkpoint" : "trigger captured; provisional checkpoint")
                lastCheckpoint = elapsed
            }
            let age = end - start
            if wait(0) { status = "interrupted; completed observations saved"; break }
            if let hit = session.trigger, age - hit.elapsed >= Double(o.after) { status = "incident capture complete"; break }
            if age >= Double(o.seconds) { break }
            let deadline = min(Double(o.seconds), session.trigger.map { $0.elapsed + Double(o.after) } ?? .infinity)
            if wait(min(max(0, Double(o.interval) - (end - began)), max(0, deadline - age))) {
                status = "interrupted; completed observations saved"; break
            }
        }
        try save(status)
    }
}
