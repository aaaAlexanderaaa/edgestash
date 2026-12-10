import AppKit
import EdgeStashLogic
import SwiftUI

enum FeatureCatalog {
    static let coreMerge = FeatureSpec(id: "core.merge", titleKey: "core.merge.title",
        summaryKey: "core.merge.summary", maturity: .core, defaultEnabled: true)
    static let perfRecorder = FeatureSpec(id: "labs.diagnostics.perfRecorder", parentID: "labs.diagnostics",
        titleKey: "labs.diagnostics.perfRecorder.title", summaryKey: "labs.diagnostics.perfRecorder.summary",
        maturity: .lab, defaultEnabled: false)

    static let specs: [FeatureSpec] = [
        coreMerge,
        branch("labs.capture", enabled: true),
        branch("labs.recall", enabled: true),
        branch("labs.interactions", enabled: true),
        branch("labs.workspaces", enabled: false),
        branch("labs.diagnostics", enabled: false),
        perfRecorder
    ]

    @MainActor
    static func factories(inventory: WindowInventoryService, seam: SeamApproachController,
                          clock: ClockPort) -> [String: @MainActor () -> any EdgeStashFeature] {
        [
            coreMerge.id: {
                CoreMergeFeature(spec: coreMerge, coordinator: StashMergeCoordinator(clock: clock),
                                 sessions: { inventory.sessions }, seam: seam)
            },
            perfRecorder.id: { PerfRecorderFeature(spec: perfRecorder) }
        ]
    }

    @MainActor static func finishingMenuItems() -> [NSMenuItem] { PerfRecorderFeature.finishingMenuItems() }

    @MainActor static func finishingSettingsView(_ id: String) -> AnyView? {
        PerfRecorderFeature.finishingSettingsView(for: id)
    }

    private static func branch(_ id: String, enabled: Bool) -> FeatureSpec {
        FeatureSpec(id: id, titleKey: id + ".title", summaryKey: id + ".summary",
                    maturity: .lab, defaultEnabled: enabled)
    }
}
