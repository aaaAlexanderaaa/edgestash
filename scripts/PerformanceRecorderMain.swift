import Foundation

@main
private enum PerformanceRecorderMain {
    static func main() {
        let args = CommandLine.arguments.dropFirst()
        guard args.first == "watch" else {
            FileHandle.standardError.write(Data("Usage: EdgeStashPerformanceRecorder watch --output DIR [--seconds N]\n".utf8))
            exit(2)
        }
        do {
            let host = WindowServerIncident.LaunchHost(getppid())
            try WindowServerIncident.run(arguments: Array(args.dropFirst()), stopOnInputClose: true, launchHost: host)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
