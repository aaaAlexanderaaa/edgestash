import AppKit
import EdgeStashLogic
import SwiftUI

@MainActor
final class FailureDiagnosticsFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let controller: FailureDiagnosticsController
    private var controls: FailureDiagnosticsControls?

    init(spec: FeatureSpec, controller: FailureDiagnosticsController = .shared) {
        self.spec = spec
        self.controller = controller
    }

    func activate(in context: EngineFeatureContext) {
        controls = FailureDiagnosticsControls(controller: controller, context: context)
    }

    func deactivate() {
        controls?.retire()
        controls = nil
    }

    func menuBarItems() -> [NSMenuItem] { controls?.items() ?? [] }

    func makeSettingsView(context: FeatureSettingsContext) -> AnyView? { controls?.settingsView }
}

@MainActor
private final class FailureDiagnosticsControls: NSObject {
    private let controller: FailureDiagnosticsController
    private weak var context: EngineFeatureContext?
    private let exportItem = NSMenuItem()

    init(controller: FailureDiagnosticsController, context: EngineFeatureContext) {
        self.controller = controller
        self.context = context
        super.init()
        exportItem.target = self
        exportItem.action = #selector(exportReport)
        controller.changed = { [weak self] in MainActor.assumeIsolated { self?.updateMenu() } }
        updateMenu()
    }

    var active: Bool { context?.isCurrent == true }

    var settingsView: AnyView {
        AnyView(FailureDiagnosticsSettingsView(controls: self, controller: controller))
    }

    func retire() {
        context = nil
        controller.changed = nil
    }

    func items() -> [NSMenuItem] {
        guard active else { return [] }
        controller.refresh()
        updateMenu()
        return [exportItem]
    }

    private func updateMenu() {
        exportItem.title = L10n.text("diagnostics.failure.export")
        exportItem.isEnabled = active
        exportItem.isHidden = !active
    }

    @objc func exportReport() {
        guard active else { return }
        controller.export()
    }

    func clearBuffer() {
        guard active else { return }
        controller.clear()
    }

    func toggleTimedLogging() {
        guard active else { return }
        controller.toggleTimedFileLogging()
    }
}

private struct FailureDiagnosticsSettingsView: View {
    let controls: FailureDiagnosticsControls
    @ObservedObject var controller: FailureDiagnosticsController

    var body: some View {
        if controls.active {
            VStack(alignment: .leading, spacing: 8) {
                summaryHeader
                if let latest = controller.summary.latest {
                    latestLine(latest)
                }
                HStack(spacing: 8) {
                    Button(L10n.text("diagnostics.failure.export"), action: controls.exportReport)
                    Button(L10n.text("diagnostics.failure.clear"), action: controls.clearBuffer)
                        .disabled(controller.summary.totalCount == 0)
                }
                .controlSize(.small)
                Toggle(L10n.text("diagnostics.failure.anonymize"), isOn: $controller.anonymizeApps)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                Divider()
                HStack(spacing: 8) {
                    Button(
                        controller.timedFileLoggingActive
                            ? L10n.text("diagnostics.failure.timedLogStop")
                            : L10n.text("diagnostics.failure.timedLogStart"),
                        action: controls.toggleTimedLogging
                    )
                    .controlSize(.small)
                    if controller.timedFileLoggingActive {
                        let minutes = max(1, (controller.timedFileLoggingRemainingSeconds + 59) / 60)
                        Text(String(format: L10n.text("diagnostics.failure.timedLogActive"), minutes))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.text("diagnostics.failure.timedLogNote"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onAppear { controller.refresh() }
        }
    }

    private var summaryHeader: some View {
        Group {
            if controller.summary.totalCount == 0 {
                Text(L10n.text("diagnostics.failure.empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(String(format: L10n.text("diagnostics.failure.count"), controller.summary.totalCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func latestLine(_ entry: FailureDiagnosticEntry) -> some View {
        let category = FailureDiagnosticsController.categoryTitle(entry.category)
        let appSuffix = entry.appBundleID.map { " (\($0))" } ?? ""
        return Text(String(format: L10n.text("diagnostics.failure.latest"), category, entry.reason + appSuffix))
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
    }
}
