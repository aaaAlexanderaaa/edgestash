import AppKit
import Carbon
import EdgeStashLogic
import SwiftUI

enum FeatureCatalog {
    static let coreMerge = FeatureSpec(id: "core.merge", titleKey: "core.merge.title",
        summaryKey: "core.merge.summary", maturity: .core, defaultEnabled: true)
    static let perfRecorder = FeatureSpec(id: "labs.diagnostics.perfRecorder", parentID: "labs.diagnostics",
        titleKey: "labs.diagnostics.perfRecorder.title", summaryKey: "labs.diagnostics.perfRecorder.summary",
        maturity: .lab, defaultEnabled: false)

    static let insetPocket = FeatureSpec(id: "labs.capture.insetPocket", parentID: "labs.capture",
        titleKey: "labs.capture.insetPocket.title", summaryKey: "labs.capture.insetPocket.summary",
        maturity: .lab, defaultEnabled: true)
    static let directionalThrow = FeatureSpec(id: "labs.capture.directionalThrow", parentID: "labs.capture",
        titleKey: "labs.capture.directionalThrow.title", summaryKey: "labs.capture.directionalThrow.summary",
        maturity: .lab, defaultEnabled: true)

    static let hoverRoster = FeatureSpec(id: "labs.recall.hoverRoster", parentID: "labs.recall",
        titleKey: "labs.recall.hoverRoster.title", summaryKey: "labs.recall.hoverRoster.summary",
        maturity: .lab, defaultEnabled: true)
    static let quickHud = FeatureSpec(id: "labs.recall.quickHud", parentID: "labs.recall",
        titleKey: "labs.recall.quickHud.title", summaryKey: "labs.recall.quickHud.summary",
        maturity: .lab, defaultEnabled: true)
    static let targetedPeek = FeatureSpec(id: "labs.recall.targetedPeek", parentID: quickHud.id,
        titleKey: "labs.recall.targetedPeek.title", summaryKey: "labs.recall.targetedPeek.summary",
        maturity: .lab, defaultEnabled: false)
    static let menuBarCenter = FeatureSpec(id: "labs.recall.menuBarCenter", parentID: "labs.recall",
        titleKey: "labs.recall.menuBarCenter.title", summaryKey: "labs.recall.menuBarCenter.summary",
        maturity: .lab, defaultEnabled: true)
    static let sessionAlias = FeatureSpec(id: "labs.recall.sessionAlias", parentID: hoverRoster.id,
        titleKey: "labs.recall.sessionAlias.title", summaryKey: "labs.recall.sessionAlias.summary",
        maturity: .lab, defaultEnabled: true)

    static let specs: [FeatureSpec] = [
        coreMerge,
        branch("labs.capture", enabled: true), insetPocket, directionalThrow,
        branch("labs.recall", enabled: true), hoverRoster, sessionAlias, menuBarCenter, quickHud, targetedPeek,
        branch("labs.interactions", enabled: true),
        branch("labs.workspaces", enabled: false),
        branch("labs.diagnostics", enabled: false),
        perfRecorder
    ]

    @MainActor
    static func factories(inventory: WindowInventoryService, seam: SeamApproachController,
                          clock: ClockPort) -> [String: @MainActor () -> any EdgeStashFeature] {
        weak var roster: HoverRosterFeature?
        weak var slots: TargetedPeekFeature?
        func appKitPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: p.x, y: DisplayCatalog.primaryHeight(screens: NSScreen.screens) - p.y)
        }
        func recallWindows() -> [SessionSnapshot] {
            inventory.sessions.filter { $0.visualState.hasEdgeHome }.map { $0.makeSnapshot(includeMetadata: true) }
        }
        func stashOrigin(_ app: NSRunningApplication?, in context: EngineFeatureContext) -> (() -> Void)? {
            guard let app, let lock = inventory.lockFocusedWindow(in: app) else { return nil }
            return { [weak context] in context?.send(.stashFocusedWindow(edge: nil, oneOff: true, locked: lock)) }
        }
        return [
            coreMerge.id: {
                CoreMergeFeature(spec: coreMerge, coordinator: StashMergeCoordinator(clock: clock),
                                 sessions: { inventory.sessions }, seam: seam)
            },
            insetPocket.id: { InsetPocketFeature.live(spec: insetPocket, inventory: inventory) },
            directionalThrow.id: { DirectionalThrowFeature(spec: directionalThrow) },
            hoverRoster.id: {
                let feature = HoverRosterFeature(spec: hoverRoster,
                    targets: { rosterTargets(in: inventory.sessions) },
                    rosterFirst: { SettingsRepository.shared.document.globalDefaults.hoverMode == .rosterFirst },
                    configureHover: { enabled in
                        for session in inventory.sessions { session.chrome.prefersRosterHover = enabled }
                    },
                    toAppKit: appKitPoint,
                    pointer: { NSEvent.mouseLocation },
                    metadata: { ids in
                        let wanted = Set(ids)
                        return inventory.sessions.filter { wanted.contains($0.mergeID) && $0.visualState.hasEdgeHome }
                            .map { $0.makeSnapshot(includeMetadata: true) }
                    },
                    allowsHover: { !IsSecureEventInputEnabled() && NSEvent.pressedMouseButtons & 1 == 0 })
                roster = feature
                return feature
            },
            sessionAlias.id: { SessionAliasFeature(spec: sessionAlias, onAvailability: { roster?.setAliasEnabled($0) }) },
            menuBarCenter.id: {
                MenuBarCenterFeature(spec: menuBarCenter, snapshots: { _ in recallWindows() },
                    displays: { _ in DisplayCatalog.connectedDisplays() }, prepareStash: { context in
                    stashOrigin(NSWorkspace.shared.frontmostApplication, in: context)
                }, icon: { id in
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
                })
            },
            quickHud.id: {
                QuickRecallHUDFeature(spec: quickHud, snapshots: recallWindows, displays: { DisplayCatalog.connectedDisplays() },
                    pointerScreen: {
                        let location = NSEvent.mouseLocation
                        return NSScreen.screens.first { $0.frame.contains(location) }?.visibleFrame
                    }, toAppKit: appKitPoint, captureOrigin: { context in
                        let app = NSWorkspace.shared.frontmostApplication
                        return .init(stashFocused: stashOrigin(app, in: context), restore: {
                            guard let app, !app.isTerminated, !app.isHidden, app.activationPolicy == .regular,
                                  app.processIdentifier != getpid(),
                                  NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() else { return }
                            _ = app.activate()
                        })
                    }, targeted: { slots })
            },
            targetedPeek.id: {
                let feature = TargetedPeekFeature(spec: targetedPeek)
                slots = feature
                return feature
            },
            perfRecorder.id: { PerfRecorderFeature(spec: perfRecorder) }
        ]
    }

    @MainActor
    private static func rosterTargets(in sessions: [StashSession]) -> [HoverRosterTarget] {
        let eligible = sessions.filter { $0.visualState.hasEdgeHome && !$0.awaitingWindowControl && !$0.markerHiddenForSpace }
        guard !eligible.isEmpty else { return [] }
        let screens = NSScreen.screens
        var rails: [HoverRosterTarget] = []
        for session in eligible where !session.markerSuppressed {
            guard let edge = session.edge, let id = session.displayID, let frame = session.chrome.markerFrame,
                  let screen = DisplayCatalog.screen(withID: id, screens: screens) else { continue }
            rails.append(.init(ids: [session.mergeID], rail: frame, edge: edge, visibleFrame: screen.visibleFrame))
        }
        let merged = eligible.filter(\.markerSuppressed).compactMap(\.mergeMember)
        for group in MergeGroupPolicy.groups(from: merged) {
            guard let screen = screens.first(where: { $0.frame == group.screenFrame }),
                  let layout = MergeGroupPolicy.layout(group: group, labelWidths: []) else { continue }
            rails.append(.init(ids: group.members.map(\.id).sorted(), rail: layout.mouseOpaqueFrame,
                               edge: group.edge, visibleFrame: screen.visibleFrame))
        }
        return rails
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
