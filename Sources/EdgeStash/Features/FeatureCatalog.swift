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
    static let failureDiagnostics = FeatureSpec(id: "labs.diagnostics.failureDiagnostics", parentID: "labs.diagnostics",
        titleKey: "labs.diagnostics.failureDiagnostics.title", summaryKey: "labs.diagnostics.failureDiagnostics.summary",
        maturity: .lab, defaultEnabled: true)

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

    static let momentaryPeek = FeatureSpec(id: "labs.interactions.momentaryPeek", parentID: "labs.interactions",
        titleKey: "labs.interactions.momentaryPeek.title", summaryKey: "labs.interactions.momentaryPeek.summary",
        maturity: .lab, defaultEnabled: true)
    static let focusGuard = FeatureSpec(id: "labs.interactions.focusGuard", parentID: momentaryPeek.id,
        titleKey: "labs.interactions.focusGuard.title", summaryKey: "labs.interactions.focusGuard.summary",
        maturity: .lab, defaultEnabled: true)
    static let smartRestash = FeatureSpec(id: "labs.interactions.smartRestash", parentID: "labs.interactions",
        titleKey: "labs.interactions.smartRestash.title", summaryKey: "labs.interactions.smartRestash.summary",
        maturity: .lab, defaultEnabled: false)

    static let spatialDecks = FeatureSpec(id: "labs.workspaces.spatialDecks", parentID: "labs.workspaces",
        titleKey: "labs.workspaces.spatialDecks.title", summaryKey: "labs.workspaces.spatialDecks.summary",
        maturity: .lab, defaultEnabled: false)
    static let shakePocket = FeatureSpec(id: "labs.capture.shakePocket", parentID: "labs.capture", requires: [insetPocket.id],
        titleKey: "labs.capture.shakePocket.title", summaryKey: "labs.capture.shakePocket.summary",
        maturity: .lab, defaultEnabled: false)

    static let springPortal = FeatureSpec(id: "labs.interactions.springPortal", parentID: "labs.interactions",
        titleKey: "labs.interactions.springPortal.title", summaryKey: "labs.interactions.springPortal.summary",
        maturity: .lab, defaultEnabled: false)

    static let allSpecs: [FeatureSpec] = [
        coreMerge,
        branch("labs.capture", enabled: true), insetPocket, directionalThrow, shakePocket,
        branch("labs.recall", enabled: true), hoverRoster, sessionAlias, menuBarCenter, quickHud, targetedPeek,
        branch("labs.interactions", enabled: true), momentaryPeek, focusGuard, smartRestash, springPortal,
        branch("labs.workspaces", enabled: false), spatialDecks,
        branch("labs.diagnostics", enabled: false),
        failureDiagnostics,
        perfRecorder
    ]

    @MainActor
    static func factories(inventory: WindowInventoryService, seam: SeamApproachController,
                          clock: ClockPort, claimShake: @escaping () -> Void) -> [String: @MainActor () -> any EdgeStashFeature] {
        weak var inset: InsetPocketFeature?
        weak var momentary: MomentaryPeekFeature?
        weak var protectedBorrow: StashSession?
        weak var protectedPortal: StashSession?
        weak var roster: HoverRosterFeature?
        func session(_ id: String) -> StashSession? { inventory.sessions.first { $0.mergeID == id } }
        func protect(_ id: String?, forPortal: Bool) {
            let previous = forPortal ? protectedPortal : protectedBorrow
            let next = id.flatMap(session)
            if forPortal { protectedPortal = next } else { protectedBorrow = next }
            if let previous, previous !== protectedPortal, previous !== protectedBorrow {
                previous.leaveWatcher.suspendsLeaveForBorrow = false
            }
            next?.leaveWatcher.suspendsLeaveForBorrow = true
        }
        func isFocused(_ subject: StashSession) -> Bool? {
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            guard front.processIdentifier == subject.pid else { return false }
            guard let focused = subject.services.control.focusedWindow(of: subject.appElement) else { return nil }
            return subject.sameWindow(as: focused)
        }
        func eligible(_ session: StashSession) -> Bool {
            session.isCollapsed && session.presentation == .slideOffscreen && session.acceptsPresentationRequests &&
                !session.busy && !session.markerHiddenForSpace
        }
        func markerTarget() -> String? {
            let point = NSEvent.mouseLocation
            // A merged rail can span several sessions; pick the actual highlighted segment.
            let candidates = inventory.sessions.filter { eligible($0) }
            if let mark = candidates.first(where: { !$0.markerSuppressed && $0.chrome.markerFrame?.contains(point) == true &&
                $0.displayID.flatMap { DisplayCatalog.screen(withID: $0, screens: NSScreen.screens) }?.visibleFrame.contains(point) == true }) {
                return mark.mergeID
            }
            let groups = MergeGroupPolicy.groups(from: inventory.sessions.filter(\.markerSuppressed).compactMap(\.mergeMember))
            for group in groups where group.screenFrame.contains(point) {
                guard let layout = MergeGroupPolicy.layout(group: group, labelWidths: []),
                      layout.mouseOpaqueFrame.contains(point) else { continue }
                let local = CGPoint(x: point.x - layout.panelFrame.minX, y: point.y - layout.panelFrame.minY)
                if let id = layout.segments.first(where: { $0.slotRect.minY <= local.y && local.y <= $0.slotRect.maxY })?.id,
                   candidates.contains(where: { $0.mergeID == id }) { return id }
            }
            return nil
        }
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
            insetPocket.id: {
                let feature = InsetPocketFeature.live(spec: insetPocket, inventory: inventory)
                inset = feature
                return feature
            },
            shakePocket.id: {
                ShakePocketFeature(spec: shakePocket, inset: { inset }, now: { clock.uptime }, claimDrag: claimShake)
            },
            spatialDecks.id: {
                SpatialDecksFeature(spec: spatialDecks, topology: { context in
                    let displays = context.displays
                    guard !displays.isEmpty else { return nil }
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = .sortedKeys
                    return (try? encoder.encode(ScreenSetPolicy.fingerprint(displays: displays))).flatMap {
                        String(data: $0, encoding: .utf8)
                    }
                }, bannerScreen: {
                    let screens = NSScreen.screens
                    return (screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? screens.first)?.visibleFrame
                })
            },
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
                feature.momentarySpace = { id in
                    guard let momentary else { return false }
                    if ChordRecorder.shared.activeTarget != nil || momentary.heldSessionID != nil { return true }
                    return momentary.beginSpace(id: id)
                }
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
            momentaryPeek.id: {
                let feature = MomentaryPeekFeature(spec: momentaryPeek, preferredTarget: {
                    if let id = roster?.highlightedMomentaryID, let hovered = session(id), eligible(hovered) { return id }
                    return markerTarget() ?? inventory.sessions.filter { eligible($0) }
                        .max(by: { $0.preferredOrder < $1.preferredOrder })?.mergeID
                }, markerTarget: markerTarget, interactionInside: { id, event in
                    guard let target = session(id) else { return false }
                    switch event {
                    case let .leftDown(point, _), let .otherDown(point, _, _):
                        guard let windows = target.services.surface.onScreenWindows(),
                              let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: windows) else { return false }
                        return hit.pid == target.pid && hit.windowID == target.windowID
                    case .keyDown: return isFocused(target) == true
                    default: return false
                    }
                }, protectBorrow: { id in
                    protect(id, forPortal: false)
                }, isFocused: { id in session(id).flatMap(isFocused) == true })
                momentary = feature
                return feature
            },
            focusGuard.id: { FocusGuardFeature(spec: focusGuard, momentary: { momentary }) },
            smartRestash.id: {
                SmartRestashFeature(spec: smartRestash, focus: { window in session(window.id).flatMap(isFocused) },
                    hasBlockingPanel: { window in
                        guard let target = session(window.id) else { return nil }
                        if target === protectedPortal { return true }
                        let control = target.services.control
                        guard let sheet = control.attachedSheet(on: target.windowElement) else { return nil }
                        if sheet { return true }
                        guard let focused = control.focusedWindow(of: target.appElement),
                              let subrole = control.subrole(of: focused) else { return nil }
                        guard subrole == kAXStandardWindowSubrole else { return true }
                        guard let role = control.focusedTopLevelRole(in: target.appElement) else { return nil }
                        guard role == kAXWindowRole else { return true }
                        switch control.boolResult(focused, kAXModalAttribute as String) {
                        case let .value(value): return value
                        case .failure(.attributeUnsupported): return false
                        case .failure: return nil
                        }
                    }, mouseButtonPressed: { NSEvent.pressedMouseButtons != 0 }, heldSessionID: { momentary?.heldSessionID })
            },
            springPortal.id: {
                SpringPortalFeature(spec: springPortal, rails: {
                    (NSApp?.windows ?? []).compactMap { $0.isVisible ? $0 as? any SpringPortalRail : nil }
                }, target: { rail, point in
                    let candidate: StashSession?
                    if let strip = rail as? StashMergeStrip, let segment = strip.springSegment(at: point) {
                        candidate = inventory.sessions.first { $0.markerSuppressed && ObjectIdentifier($0) == segment }
                    } else if let marker = rail as? StashMarkerWindow, marker.springHit(point) {
                        candidate = inventory.sessions.first { !$0.markerSuppressed && $0.marker === marker }
                    } else { return nil }
                    guard let target = candidate, target.acceptsPresentationRequests, target.isCollapsed, !target.busy,
                          !target.markerHiddenForSpace, target.presentation != .systemMinimize || target.canBeginSeamReveal,
                          let display = target.displayID.flatMap({ DisplayCatalog.screen(withID: $0, screens: NSScreen.screens) }),
                          display.visibleFrame.contains(point) else { return nil }
                    return target.mergeID
                }, pointerInside: { id in
                    guard let target = session(id), let frame = target.services.control.frame(of: target.windowElement) else { return nil }
                    return frame.contains(appKitPoint(NSEvent.mouseLocation))
                }, interactionInside: { id, event in
                    guard let target = session(id) else { return false }
                    switch event {
                    case let .leftDown(point, _), let .otherDown(point, _, _):
                        guard let windows = target.services.surface.onScreenWindows(), let number = target.windowID else { return true }
                        guard let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: windows) else { return false }
                        return hit.pid == target.pid && hit.windowID == number
                    case .keyDown: return isFocused(target) != false
                    default: return false
                    }
                }, protect: { protect($0, forPortal: true) },
                   haptic: { NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now) })
            },
            failureDiagnostics.id: { FailureDiagnosticsFeature(spec: failureDiagnostics) },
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
