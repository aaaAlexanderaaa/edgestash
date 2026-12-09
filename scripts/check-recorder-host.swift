// swiftc -parse-as-library scripts/{WindowServerIncident,check-recorder-host}.swift -o /tmp/check-recorder-host
import Foundation

@main private enum CheckRecorderHost {
    static func main() throws {
        typealias W = WindowServerIncident
        let host = W.LaunchHost(80)
        let opts = try W.Options(["--output", "/unused"])
        var session = W.Session(options: opts)
        func tick(_ t: Int, start: String = "01:00:00", uid: Int = 501,
                  parentBefore: Int32 = 80, parentAfter: Int32 = 80, withWS: Bool = true,
                  name: String = "EdgeStash") -> W.Sample {
            var reads = 0
            let snapshot = W.snapshot(command: { path,args in
                if path == "/usr/bin/pgrep" {
                    precondition(args == ["-x","WindowServer"])
                    return withWS ? (0,Data("7\n".utf8)) : (1,Data())
                }
                let expected = (withWS ? ["7"] : []) + (parentBefore == 80 ? ["80"] : [])
                precondition(path == "/bin/ps" && args == ["-p",expected.joined(separator: ","),"-o","pid=,uid=,lstart=,time=,ucomm="])
                let servers = withWS ? "7 88 Tue Dec 8 02:00:00 2026 0:\(2*t) WindowServer\n" : ""
                // A same-name sibling is present in the supplied data: it may never become the measured app.
                let rows = servers + "79 501 Tue Dec 8 01:00:00 2026 0:55 EdgeStash\n" +
                           "80 \(uid) Tue Dec 8 \(start) 2026 0:\(t) \(name)\n"
                return (0,Data(rows.utf8))
            },withinDeadline:{true},serverUID:88,userUID:501,host:host,parent:{
                reads += 1;return reads == 1 ? parentBefore : parentAfter
            })
            return session.observe(snapshot,time:"fixture",elapsed:Double(t*2))
        }
        for t in 0..<9 {
            let out = tick(t)
            precondition(t==0 ? out.edgeStash.state=="baseline" : out.edgeStash.cpuPercent==50 && out.windowServer.cpuPercent==100)
        }
        precondition(session.simultaneous==8 && session.report("complete").contains("8 with both processes measured"))
        precondition(tick(9,uid:99).edgeStash.state=="unverified-owner")
        precondition(tick(10,name:"Other").edgeStash.cpuPercent==nil)
        precondition(tick(11,start:"01:10:00").edgeStash.cpuPercent==nil && tick(12,start:"01:10:00").edgeStash.cpuPercent==nil)
        precondition(tick(13,parentAfter:1).edgeStash.cpuPercent==nil)
        precondition(tick(14,parentBefore:1,parentAfter:1).edgeStash.cpuPercent==nil)
        precondition(tick(15,withWS:false).edgeStash.state=="baseline" && tick(16,withWS:false).edgeStash.cpuPercent==50)
        print("PASS: 9 observations → 8 paired intervals with ancestor omitted; no sibling, wrong UID/name, replacement birth or orphan attribution.")
    }
}
