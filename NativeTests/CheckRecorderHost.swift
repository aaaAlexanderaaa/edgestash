// swiftc -parse-as-library scripts/WindowServerIncident.swift NativeTests/CheckRecorderHost.swift -o .build/check-recorder-host
import Foundation

@main private enum CheckRecorderHost {
    static func main() throws {
        typealias W = WindowServerIncident
        let host = W.LaunchHost(80)
        let opts = try W.Options(["--output", "/unused"])
        var session = W.Session(options: opts)
        func tick(_ t: Int, start: String = "01:00:00", parent: Int32 = 80,
                  withWS: Bool = true, name: String = "EdgeStash") -> W.Sample {
            let snapshot = W.snapshot(command: { path, args in
                if path == "/usr/bin/pgrep" {
                    precondition(args == ["-x", "WindowServer"])
                    return withWS ? (0, Data("7\n".utf8)) : (1, Data())
                }
                let expected = (withWS ? ["7"] : []) + (parent == 80 ? ["80"] : [])
                precondition(path == "/bin/ps" && args == ["-p", expected.joined(separator: ","), "-o", "pid=,lstart=,time=,ucomm="])
                let servers = withWS ? "7 Tue Dec 8 02:00:00 2026 0:\(2 * t) WindowServer\n" : ""
                // Same-name sibling 79 must not replace the launching host 80.
                let rows = servers + "79 Tue Dec 8 01:00:00 2026 0:55 EdgeStash\n" +
                           "80 Tue Dec 8 \(start) 2026 0:\(t) \(name)\n"
                return (0, Data(rows.utf8))
            }, withinDeadline: { true }, host: host, parent: { parent })
            return session.observe(snapshot, time: "fixture", elapsed: Double(t * 2))
        }
        for t in 0..<9 {
            let out = tick(t)
            precondition(t == 0 ? out.edgeStash.state == "baseline" : out.edgeStash.cpuPercent == 50 && out.windowServer.cpuPercent == 100)
        }
        precondition(session.simultaneous == 8 && session.report("complete").contains("8 with both processes measured"))
        precondition(tick(9, name: "Other").edgeStash.cpuPercent == nil)
        precondition(tick(10, start: "01:10:00").edgeStash.cpuPercent == nil && tick(11, start: "01:10:00").edgeStash.cpuPercent == nil)
        precondition(tick(12, parent: 1).edgeStash.cpuPercent == nil)
        precondition(tick(13, withWS: false).edgeStash.state == "baseline" && tick(14, withWS: false).edgeStash.cpuPercent == 50)
        print("PASS: recorder host attribution (8 paired intervals, sibling/restart/orphan filtered).")
    }
}
