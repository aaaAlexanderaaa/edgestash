import AppKit
import Combine
import EdgeStashLogic
import ServiceManagement

final class LoginItemAdapter: ObservableObject {
    enum LoginItemChange: Equatable {
        case idle, updating, failed(requested: Bool)
    }
    @Published private(set) var loginItem: LaunchAtLoginSync.Registration = .off
    @Published private(set) var loginItemChange: LoginItemChange = .idle

    let onRegistrationChange: (Bool) -> Void

    init(storedFlag: Bool?, onRegistrationChange: @escaping (Bool) -> Void) {
        self.onRegistrationChange = onRegistrationChange
        loadLaunchAtLogin(storedLaunchFlag: storedFlag)
    }

    func updateLaunchAtLogin(_ enable: Bool) {
        guard loginItemChange != .updating else { return }
        if #available(macOS 13.0, *) {
            let service = SMAppService.mainApp
            let before = Self.registration(for: service.status)
            if before.isRegistered != enable {
                loginItemChange = .updating
                do {
                    if enable { try service.register() } else { try service.unregister() }
                } catch {
                    NSLog("[EdgeStash] Login item update failed: \(error)")
                }
            }
            finishLoginItemChange(enable, observed: Self.registration(for: service.status))
        } else {
            guard loginItem.isRegistered != enable else { return }
            loginItemChange = .updating
            let escapedPath = Self.appleScriptEscaped(Bundle.main.bundlePath)
            let script = enable
                ? "tell application \"System Events\" to make login item at end with properties {path:\"\(escapedPath)\", hidden:false, name:\"EdgeStash\"}"
                : "tell application \"System Events\" to delete login item \"EdgeStash\""
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", script]
                let succeeded: Bool
                do {
                    try process.run()
                    process.waitUntilExit()
                    succeeded = process.terminationStatus == 0
                } catch {
                    succeeded = false
                    NSLog("[EdgeStash] osascript login item update failed: \(error)")
                }
                DispatchQueue.main.async {
                    let observed: LaunchAtLoginSync.Registration = succeeded ? (enable ? .enabled : .off) : self.loginItem
                    self.finishLoginItemChange(enable, observed: observed)
                }
            }
        }
    }

    @available(macOS 13.0, *)
    private static func registration(for status: SMAppService.Status) -> LaunchAtLoginSync.Registration {
        switch status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        default: return .off
        }
    }

    private func loadLaunchAtLogin(storedLaunchFlag: Bool?) {
        if #available(macOS 13.0, *) {
            refreshLaunchAtLogin()
        } else {
            let enabled = LaunchAtLoginSync.resolvedInitialStatus(
                queriedExists: Self.legacyLoginItemExists(), cachedStatus: storedLaunchFlag
            )
            loginItem = enabled ? .enabled : .off
        }
    }

    // Returning from Login Items only reads macOS's decision; it never registers again.
    func refreshLaunchAtLogin() {
        guard #available(macOS 13.0, *), loginItemChange != .updating else { return }
        let observed = Self.registration(for: SMAppService.mainApp.status)
        if loginItem != observed { loginItem = observed }
        if case let .failed(requested) = loginItemChange, observed.isRegistered == requested {
            loginItemChange = .idle
        }
    }

    private func finishLoginItemChange(_ requested: Bool, observed: LaunchAtLoginSync.Registration) {
        let changed = loginItem.isRegistered != observed.isRegistered
        if loginItem != observed { loginItem = observed }
        let accepted = observed.isRegistered == requested
        loginItemChange = accepted ? .idle : .failed(requested: requested)
        if accepted && changed { onRegistrationChange(observed.isRegistered) }
    }

    private static func legacyLoginItemExists(itemName: String = "EdgeStash") -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", LaunchAtLoginSync.existsScript(itemName: itemName)]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            return LaunchAtLoginSync.parseExistsOutput(text)
        } catch {
            NSLog("[EdgeStash] osascript login item query failed: \(error)")
            return nil
        }
    }

    private static func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
