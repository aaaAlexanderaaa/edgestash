import AppKit
import Combine
import EdgeStashLogic
import Foundation
import UniformTypeIdentifiers

final class FailureDiagnosticsController: ObservableObject {
    static let shared = FailureDiagnosticsController()

    @Published private(set) var summary = FailureDiagnosticSummary(
        totalCount: 0,
        droppedCount: 0,
        countsByCategory: [:],
        countsByApp: [:],
        latest: nil
    )
    @Published private(set) var recentEntries: [FailureDiagnosticEntry] = []
    @Published private(set) var timedFileLoggingActive = false
    @Published private(set) var timedFileLoggingRemainingSeconds = 0
    @Published var anonymizeApps = false

    var changed: (() -> Void)?
    var environmentProvider: (() -> FailureDiagnosticEnvironmentSnapshot)?

    private let work = DispatchQueue(label: "top.whatif.edgestash.failure-report", qos: .utility)
    private var choosingFile = false
    private var countdownTimer: Timer?

    private init() {
        StashDiagnostics.setFailureObserver { [weak self] in
            self?.refresh()
        }
        refresh()
    }

    func refresh() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.refresh() }
            return
        }
        let (entries, latestSummary) = StashDiagnostics.failureSnapshot()
        summary = latestSummary
        recentEntries = Array(entries.suffix(5).reversed())
        timedFileLoggingActive = StashDiagnostics.isTimedFileLoggingActive
        timedFileLoggingRemainingSeconds = StashDiagnostics.timedFileLoggingRemainingSeconds
        updateCountdownTimer()
        changed?()
    }

    func toggleTimedFileLogging() {
        if StashDiagnostics.isTimedFileLoggingActive {
            StashDiagnostics.disableTimedFileLogging()
        } else {
            StashDiagnostics.enableTimedFileLogging()
        }
        refresh()
    }

    func clear() {
        StashDiagnostics.clearFailures()
        refresh()
    }

    func renderReportMarkdown() -> String {
        let (entries, latestSummary) = StashDiagnostics.failureSnapshot()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let generatedAt = formatter.string(from: Date())
        let environment = environmentProvider?() ?? fallbackEnvironment()
        return FailureDiagnosticReport.renderMarkdown(
            generatedAtISO8601: generatedAt,
            environment: environment,
            entries: entries,
            droppedCount: latestSummary.droppedCount,
            anonymizeApps: anonymizeApps
        )
    }

    func export() {
        guard !choosingFile else { return }
        choosingFile = true
        let bytes = Data(renderReportMarkdown().utf8)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "EdgeStash Failure Report.md"
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [self] response in
            choosingFile = false
            guard response == .OK, let destination = panel.url else { return }
            work.async {
                do {
                    try bytes.write(to: destination, options: .atomic)
                } catch {
                    DispatchQueue.main.async { self.showError("diagnostics.failure.saveFailed") }
                }
            }
        }
    }

    private func showError(_ key: String) {
        EdgeAlert.run(
            style: .warning,
            title: L10n.text("diagnostics.failure.title"),
            detail: L10n.text(key),
            buttons: [L10n.text("performance.ok")]
        )
    }

    private func updateCountdownTimer() {
        guard timedFileLoggingActive else {
            countdownTimer?.invalidate()
            countdownTimer = nil
            return
        }
        guard countdownTimer == nil else { return }
        let timer = Timer(timeInterval: 10, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        countdownTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func fallbackEnvironment() -> FailureDiagnosticEnvironmentSnapshot {
        let info = Bundle.main.infoDictionary
        return FailureDiagnosticEnvironmentSnapshot(
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "unknown",
            buildNumber: info?["CFBundleVersion"] as? String ?? "unknown",
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            accessibilityTrusted: AccessibilityGrant.isTrusted(prompt: false),
            spaceTransportAvailable: DisplaySpaceTransport.shared.isAvailable,
            fallbackToMinimizeWhenClamped: Preferences.shared.fallbackToMinimizeWhenClamped,
            timedFileLoggingActive: StashDiagnostics.isTimedFileLoggingActive,
            displayCount: DisplayEnvironment.shared.geometries.count,
            managedSessionCount: 0,
            hotkeysRegistered: 0,
            hotkeysFailed: 0,
            inputMonitorStatus: "stopped",
            rescueRecordCount: Preferences.shared.rescueDossiers.count
        )
    }

    static func categoryTitle(_ category: FailureDiagnosticCategory) -> String {
        switch category {
        case .captureRejected: return L10n.text("diagnostics.failure.category.captureRejected")
        case .shortcutFailed: return L10n.text("diagnostics.failure.category.shortcutFailed")
        case .outerParkRejected: return L10n.text("diagnostics.failure.category.outerParkRejected")
        case .outerParkFallbackMinimize: return L10n.text("diagnostics.failure.category.outerParkFallbackMinimize")
        case .seamRevealFailed: return L10n.text("diagnostics.failure.category.seamRevealFailed")
        case .axError: return L10n.text("diagnostics.failure.category.axError")
        case .axLaneBusy: return L10n.text("diagnostics.failure.category.axLaneBusy")
        case .inputMonitorDegraded: return L10n.text("diagnostics.failure.category.inputMonitorDegraded")
        case .recoveryFailed: return L10n.text("diagnostics.failure.category.recoveryFailed")
        case .persistenceFailed: return L10n.text("diagnostics.failure.category.persistenceFailed")
        }
    }
}
