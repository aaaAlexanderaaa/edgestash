import AppKit
import ApplicationServices
import Combine

/// Settings observes the same permission check that starts or suspends the engine.
final class AccessibilityGrant: ObservableObject {
    enum State { case permissionRequired, granted, controlling }
    @Published private(set) var state: State = .permissionRequired

    @discardableResult
    func refresh(prompt: Bool = false) -> Bool {
        let granted = Self.isTrusted(prompt: prompt)
        update(granted: granted, running: state == .controlling)
        return granted
    }

    func update(granted: Bool, running: Bool) {
        let next: State = granted ? (running ? .controlling : .granted) : .permissionRequired
        if state != next { state = next }
    }

    static func isTrusted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    static func openSystemSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            "x-apple.systempreferences:com.apple.Settings.PrivacySecurity.PrivacyAccessibility"
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) {
                return
            }
        }
    }
}
