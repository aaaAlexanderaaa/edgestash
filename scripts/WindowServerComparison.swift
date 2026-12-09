import Foundation

/// Compare three local measurements made by the standalone WindowServer diagnostic.
enum WindowServerComparison {
    private struct Measurement: Decodable {
        struct ProcessRow: Decodable { let pid: Int32; let cpuSeconds: Double; let state: String }
        struct Sample: Decodable { let elapsed: Double; let processes: [ProcessRow] }
        let requestedSeconds, elapsed: Double
        let samples: [Sample]
    }

    private struct Phase {
        let intervals: [Double] // Sorted CPU%, where 100% is one core.
        let covered, requested: Double
        let stopped, samples: Int
        let firstWS, lastWS, firstApp, lastApp: Double

        var median: Double {
            let i = intervals.count / 2
            return intervals.count.isMultiple(of: 2)
                ? intervals[i - 1] + (intervals[i] - intervals[i - 1]) / 2 : intervals[i]
        }

        // At least two thirds of observations lie on the named side of each bound.
        var low: Double { intervals[intervals.count / 3] }
        var high: Double { intervals[intervals.count - 1 - intervals.count / 3] }
    }
    private struct Issue: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static func read(_ url: URL, ws: Int32, app: Int32, paused: Bool) throws -> Phase {
        guard let kind = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              kind.isRegularFile == true, kind.isSymbolicLink != true else { throw Issue("Measurement file missing or unreadable.") }
        guard let size = kind.fileSize, size <= 1_048_576 else { throw Issue("Measurement exceeds 1 MiB.") }
        guard let data = try? Data(contentsOf: url) else { throw Issue("Measurement file unreadable.") }
        guard let m = try? JSONDecoder().decode(Measurement.self, from: data),
              (2...60).contains(m.requestedSeconds), m.elapsed.isFinite, m.elapsed > 0,
              m.samples.count >= 2 else { throw Issue("Invalid measurement or missing samples.") }

        var intervals: [Double] = [], covered = 0.0, stopped = 0
        var previous: (time: Double, ws: Double, app: Double)?
        var firstWS = 0.0, firstApp = 0.0
        for sample in m.samples {
            let w = sample.processes.filter { $0.pid == ws }, a = sample.processes.filter { $0.pid == app }
            guard w.count == 1, a.count == 1 else { throw Issue("A target PID is missing or duplicated.") }
            let server = w[0], engine = a[0]
            guard sample.elapsed.isFinite, sample.elapsed >= 0, sample.elapsed <= m.elapsed,
                  server.cpuSeconds.isFinite, server.cpuSeconds >= 0, engine.cpuSeconds.isFinite, engine.cpuSeconds >= 0,
                  let s = engine.state.first, "RSDIUT".contains(s),
                  let wsState = server.state.first, "RSDIU".contains(wsState) else {
                throw Issue("Invalid time, CPU counter or process state.")
            }
            if s == "T" { stopped += 1 }
            if let p = previous {
                let dt = sample.elapsed - p.time
                guard dt > 0, server.cpuSeconds >= p.ws, engine.cpuSeconds >= p.app else {
                    throw Issue("Time or a process CPU counter moved backwards.")
                }
                // The recorder samples every two seconds. Ignore short end fragments and long gaps.
                if (1...3.5).contains(dt) {
                    let rate = (server.cpuSeconds - p.ws) / dt * 100
                    guard rate.isFinite else { throw Issue("Invalid WindowServer CPU interval.") }
                    intervals.append(rate)
                    covered += dt
                }
            } else {
                firstWS = server.cpuSeconds
                firstApp = engine.cpuSeconds
            }
            previous = (sample.elapsed, server.cpuSeconds, engine.cpuSeconds)
        }
        guard let last = previous else { throw Issue("Missing process samples.") }
        guard paused ? stopped == m.samples.count : stopped == 0 else {
            throw Issue("EdgeStash stopped in \(stopped)/\(m.samples.count) samples; expected \(paused ? "all" : "none").")
        }
        if paused && last.app != firstApp { throw Issue("EdgeStash used CPU between stopped samples.") }
        guard intervals.count >= 3, covered >= 0.75 * max(m.requestedSeconds, m.elapsed) else {
            throw Issue("Sparse: \(intervals.count) usable intervals, \(number(covered)) s covered of \(number(m.requestedSeconds)) s requested.")
        }
        return Phase(intervals: intervals.sorted(), covered: covered, requested: m.requestedSeconds,
                     stopped: stopped, samples: m.samples.count, firstWS: firstWS, lastWS: last.ws,
                     firstApp: firstApp, lastApp: last.app)
    }

    private static func number(_ value: Double) -> String { String(format: "%.1f", value) }

    /// Arguments after "comparison-summary": results directory, WindowServer PID, EdgeStash PID.
    static func run(arguments: [String]) throws {
        guard arguments.count == 3, let ws = Int32(arguments[1]), let app = Int32(arguments[2]),
              ws > 0, app > 0, ws != app else { throw Issue("Use comparison-summary DIRECTORY WINDOWSERVER_PID EDGESTASH_PID.") }
        let directory = URL(fileURLWithPath: arguments[0], isDirectory: true)
        var phases: [Phase] = [], rows: [String] = []
        for (name, filename, paused) in [("Normal", "baseline.json", false), ("Paused", "engine-paused.json", true),
                                           ("Resumed", "resumed.json", false)] {
            do {
                let p = try read(directory.appendingPathComponent(filename), ws: ws, app: app, paused: paused)
                phases.append(p)
                rows.append("| \(name) | \(number(p.median))% | \(p.intervals.count) (\(number(p.covered)) / \(number(p.requested)) s) | \(p.stopped)/\(p.samples) stopped |")
            } catch {
                rows.append("| \(name) | — | — | \((error as? Issue)?.message ?? "Unreadable measurement.") |")
            }
        }

        let conclusion: String
        if phases.count != 3 {
            conclusion = "Incomplete comparison. Fix the phase marked below and repeat with the same scene."
        } else if zip(phases, phases.dropFirst()).contains(where: { old, new in
            old.requested != new.requested || old.lastWS > new.firstWS || old.lastApp > new.firstApp
        }) {
            conclusion = "Incomplete comparison. Phase lengths differ or a process CPU counter restarted between phases."
        } else {
            let paused = phases[1].high
            func abovePause(_ normal: Phase) -> Bool { normal.low - paused >= max(5, 0.2 * normal.low) }
            if abovePause(phases[0]) && abovePause(phases[2]) {
                conclusion = "WindowServer CPU fell during the pause and rose after resume. The pattern is consistent with an ongoing EdgeStash contribution; repeat in the same scene."
            } else {
                conclusion = "An ongoing EdgeStash contribution was not established by this comparison. Pausing the process leaves its windows and previously submitted drawing in place."
            }
        }
        print("# WindowServer pause comparison\n\n\(conclusion)\n")
        print("| Phase | Median WindowServer CPU | Usable intervals (covered / requested) | EdgeStash state or issue |")
        print("|---|---:|---|---|")
        print(rows.joined(separator: "\n"))
        print("\n100% is one CPU core. Use the default 12 s per phase for at least three usable intervals. A sustained change needs at least two thirds of each normal phase above two thirds of the paused phase by both 5 percentage points and 20% of the normal level.")
    }
}
