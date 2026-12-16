import AppKit
import EdgeStashLogic
import SwiftUI

public typealias WindowVisualState = EdgeStashLogic.WindowVisualState

struct SessionSnapshot: Identifiable, Equatable {
    let id: String
    let pid: pid_t
    let bundleID: String
    let appName: String
    let windowID: UInt32?
    let windowTitle: String?
    let documentName: String?
    let sessionAlias: String?
    let visualState: WindowVisualState
    let displayID: String?
    let edge: DisplayEdge?
    let presentation: StashCollapsePresentation?
    let railKind: StashOverlayKind
    let restoreFrame: CGRect?
    let markerFrame: CGRect?
    let isTemporaryOneOff: Bool
    let isControllable: Bool
    let tint: NSColor
    let material: StashMaterial
}

typealias PresentationSource = StashRequestSource

enum EngineCommand {
    case stashFocusedWindow(edge: DisplayEdge?, oneOff: Bool, locked: WindowInventoryService.LockedWindow? = nil)
    case stashSession(id: String, edge: DisplayEdge, displayID: String?, oneOff: Bool, allowDefaultSharedSeam: Bool = false)
    case peek(id: String, source: PresentationSource)
    case pin(id: String, source: PresentationSource)
    case unpin(id: String)
    case collapse(id: String, source: PresentationSource)
    case release(id: String)
    case setSessionAlias(id: String, alias: String?)
    case expandAll
    case collapseAll(ids: [String])
    case reevaluateSeamApproach
}

enum EngineEvent {
    case sessionChanged(String), sessionCollapsed(String), sessionExpanded(String), sessionEnded(String)
    case presentationRequested(String, StashPresentationRequest)
    case spaceWillChange, spaceDidSettle, screenSetSettled
    case preferencesChanged(Set<PreferenceChangeDomain>)
    case reconcile, focusChanged
}

struct FeatureSettingsContext {
    let settings: SettingsRepository
}

@MainActor
protocol EdgeStashFeature: AnyObject {
    var spec: FeatureSpec { get }
    func activate(in context: EngineFeatureContext)
    func deactivate()
    func handle(_ event: EngineEvent)
    func makeSettingsView(context: FeatureSettingsContext) -> AnyView?
    func seamApproachSegments() -> [SeamApproachSegment]
    func suppressedMarkerSessionIDs() -> Set<String>
    func menuBarItems() -> [NSMenuItem]
}

extension EdgeStashFeature {
    func handle(_ event: EngineEvent) {}
    func makeSettingsView(context: FeatureSettingsContext) -> AnyView? { nil }
    func seamApproachSegments() -> [SeamApproachSegment] { [] }
    func suppressedMarkerSessionIDs() -> Set<String> { [] }
    func menuBarItems() -> [NSMenuItem] { [] }
}

private struct FeatureHostKey: EnvironmentKey {
    static let defaultValue: FeatureHost? = nil
}

extension EnvironmentValues {
    var featureHost: FeatureHost? {
        get { self[FeatureHostKey.self] }
        set { self[FeatureHostKey.self] = newValue }
    }
}

struct InputSubscriptionToken: Hashable { fileprivate let id: UUID }
struct HotkeyToken: Hashable { fileprivate let id: UUID }
struct FeatureTimerToken: Hashable { fileprivate let id = UUID() }

@MainActor
final class EngineFeatureContext {
    private weak var host: FeatureHost?
    let featureID: String
    let activationGeneration: UInt64
    private var inputTokens = Set<InputSubscriptionToken>()
    private var hotkeys = [HotkeyToken: AppChord]()
    var registeredChords: [AppChord] { hotkeys.values.sorted { ($0.mods, $0.key) < ($1.mods, $1.key) } }
    private var timers = [FeatureTimerToken: Timer]()
    private var presentations = Set<PresentationToken>()

    init(host: FeatureHost, featureID: String, generation: UInt64) {
        self.host = host
        self.featureID = featureID
        activationGeneration = generation
    }

    var isCurrent: Bool { host?.isCurrent(featureID, activationGeneration) == true }

    func send(_ command: EngineCommand) {
        guard isCurrent else { return }
        host?.perform(command)
    }

    func snapshots(includeMetadata: Bool = false) -> [SessionSnapshot] {
        guard isCurrent else { return [] }
        return host?.snapshots(includeMetadata) ?? []
    }

    func isFeatureActive(_ id: String) -> Bool { isCurrent && host?.isActive(id) == true }

    var modifierFlags: UInt { isCurrent ? host?.input.modifierFlags ?? 0 : 0 }

    var displays: [DisplayGeometry] { isCurrent ? host?.displays.geometries ?? [] : [] }

    var featureConfig: RawJSONObject {
        get { isCurrent ? host?.settings.document.labConfigs[featureID] ?? .object([:]) : .object([:]) }
        set {
            guard isCurrent, case .object = newValue else { return }
            host?.settings.update { $0.labConfigs[featureID] = newValue }
        }
    }

    @discardableResult
    func subscribeInput(_ receive: @escaping (InputMonitorService.Event) -> Void) -> InputSubscriptionToken? {
        guard isCurrent, let input = host?.input else { return nil }
        let id = input.subscribe { [weak self] event in
            guard self?.isCurrent == true else { return }
            receive(event)
        }
        let token = InputSubscriptionToken(id: id)
        inputTokens.insert(token)
        return token
    }

    func watchKeyRelease(_ code: UInt16, modifiers: UInt, _ ended: @escaping () -> Void) -> InputSubscriptionToken? {
        guard isCurrent, let input = host?.input else { return nil }
        var token: InputSubscriptionToken?
        guard let id = input.watchKeyRelease(code, modifiers: modifiers, { [weak self] in
            guard let self, let token, self.isCurrent else { return }
            self.unsubscribe(token)
            ended()
        }) else { return nil }
        let registered = InputSubscriptionToken(id: id)
        token = registered
        inputTokens.insert(registered)
        return registered
    }

    @discardableResult
    func trackPointer(_ receive: @escaping (CGPoint) -> Void) -> InputSubscriptionToken? {
        guard isCurrent, let input = host?.input else { return nil }
        let id = input.trackPointer { [weak self] point in
            guard self?.isCurrent == true else { return }
            receive(point)
        }
        guard isCurrent else { input.unsubscribe(id); return nil }
        let token = InputSubscriptionToken(id: id)
        inputTokens.insert(token)
        return token
    }

    func unsubscribe(_ token: InputSubscriptionToken) {
        if inputTokens.remove(token) != nil { host?.input.unsubscribe(token.id) }
    }

    @discardableResult
    func registerHotkey(_ chord: AppChord, action: @escaping () -> Void) -> HotkeyToken? {
        let mods = AppShortcutPolicy.normalizedModifiers(chord.mods)
        guard mods != 0, isCurrent, let input = host?.input else { return nil }
        let normalized = AppChord(mods: mods, key: chord.key)
        guard let host, !host.hasLabRegistration(normalized) else { return nil }
        let id = StashHotkeys.registerFeatureChord(normalized, in: input, active: { [weak self, weak host] in
            guard self?.isCurrent == true, let host else { return false }
            return !StashHotkeys.isCoreShortcut(normalized, in: host.settings.document)
        }, action: action)
        let token = HotkeyToken(id: id)
        hotkeys[token] = normalized
        NotificationCenter.default.post(name: LabsSettingsModel.hostDidChange, object: host)
        return isCurrent ? token : nil
    }

    func unregisterHotkey(_ token: HotkeyToken) {
        if hotkeys.removeValue(forKey: token) != nil {
            host?.input.unsubscribe(token.id)
            if isCurrent { NotificationCenter.default.post(name: LabsSettingsModel.hostDidChange, object: host) }
        }
    }

    @discardableResult
    func schedule(after delay: TimeInterval, _ action: @escaping () -> Void) -> FeatureTimerToken? {
        guard isCurrent else { return nil }
        let token = FeatureTimerToken()
        let timer = Timer(timeInterval: max(0, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.timers.removeValue(forKey: token) != nil, self.isCurrent else { return }
                action()
            }
        }
        timers[token] = timer
        RunLoop.main.add(timer, forMode: .common)
        return token
    }

    func cancel(_ token: FeatureTimerToken) { timers.removeValue(forKey: token)?.invalidate() }

    @discardableResult
    func present(_ intent: PresentationIntent) -> PresentationToken? {
        guard isCurrent, let presentation = host?.presentation else { return nil }
        let token = presentation.present(intent: intent) { token in
            presentations = presentations.filter(presentation.isActive)
            presentations.insert(token)
        }
        guard isCurrent, presentation.isActive(token) else { presentations.remove(token); return nil }
        return token
    }

    func dismiss(_ token: PresentationToken) {
        if presentations.remove(token) != nil { host?.presentation.dismiss(token: token) }
    }

    func resourceCount(for kind: FeatureHost.ResourceKind) -> Int {
        switch kind {
        case .input: return inputTokens.count
        case .hotkey: return hotkeys.count
        case .timer: return timers.count
        case .presentation: return presentations.filter { host?.presentation.isActive($0) == true }.count
        }
    }

    func revokeAll() {
        for token in inputTokens { unsubscribe(token) }
        for token in hotkeys.keys { unregisterHotkey(token) }
        for token in timers.keys { cancel(token) }
        for token in presentations { dismiss(token) }
    }
}


extension EngineCommand {
    static func present(_ group: [StashSession], expanded: Bool?, source: PresentationSource, commandID: UInt) {
        let members = group.filter(\.isManaged)
        let plan = StashCommandPlan(members: members.map {
            StashCommandMember(id: $0.mergeID, available: $0.acceptsPresentationRequests,
                               desiredExpanded: $0.desiredPresentationIsExpanded)
        }, expanded: expanded)
        StashDiagnostics.record("presentation.command", ["command": commandID, "source": source.rawValue,
            "targetExpanded": plan.expanded.map { $0 as Any } ?? "none", "targets": plan.targets, "skipped": plan.skipped])
        for session in members where plan.skipped.contains(session.mergeID) {
            session.diagnose("session.command-skipped", ["command": commandID, "source": source.rawValue,
                                                       "reason": "control-or-environment-unavailable"])
        }
        guard let target = plan.expanded else { return }
        let targets = members.filter { plan.targets.contains($0.mergeID) }
        if target, source != .system, source != .recovery {
            // Pick once, before the first synchronous member can complete.
            // max(by:) keeps the first member when preference orders tie.
            let candidates = targets.filter { !$0.desiredPresentationIsExpanded || $0.isCollapsed }
            if let selected = candidates.max(by: { $0.preferredOrder < $1.preferredOrder }) {
                selected.reserveRevealFocus()
            } else {
                // The user has chosen an already open window. An older
                // delayed reveal must no longer be allowed to move focus.
                targets.first?.environmentGate.revealFocus = nil
            }
        }
        for session in targets {
            session.setPresentation(expanded: target, source: source, commandID: commandID)
        }
    }

    func execute(in engine: StashEngine) {
        let inventory = engine.inventory
        func resolve(_ id: String) -> StashSession? { inventory.sessions.first { $0.mergeID == id } }
        switch self {
        case let .stashFocusedWindow(edge, once, locked):
            guard let target = locked ?? NSWorkspace.shared.frontmostApplication.flatMap(inventory.lockFocusedWindow(in:)) else { return }
            engine.stashFocusedWindow(target, edge: edge, oneOff: once)
        case let .stashSession(id, edge, displayID, once, allowDefaultSharedSeam):
            guard let session = resolve(id) else { return }
            engine.stash(session, edge: edge, displayID: displayID, oneOff: once, allowDefaultSharedSeam: allowDefaultSharedSeam)
        case let .peek(id, source):
            guard let session = resolve(id), session.visualState.hasEdgeHome else { return }
            session.setPresentation(expanded: true, source: source)
        case let .pin(id, source):
            guard let session = resolve(id), session.acceptsPresentationRequests,
                  FourStateSessionPolicy.transition(from: session.visualState, action: .pin) != nil else { return }
            if session.isExpanded, !session.busy { session.togglePin() }
            else {
                // Capture the admission before expand can synchronously call back or finish.
                let admission = session.presentationRequests.revision &+ 1
                let previous = engine.pinRevisions.updateValue(admission, forKey: id)
                if !session.expand(fromDock: false, source: source), engine.pinRevisions[id] == admission {
                    engine.pinRevisions[id] = previous
                }
            }
        case let .unpin(id):
            guard let session = resolve(id), session.acceptsPresentationRequests,
                  session.isPinned, !session.busy else { return }
            session.togglePin()
        case let .collapse(id, source):
            guard let session = resolve(id), session.acceptsPresentationRequests else { return }
            if session.isPinned, !source.isPassive { session.togglePin() }
            session.setPresentation(expanded: false, source: source)
        case let .release(id):
            guard let session = resolve(id) else { return }
            engine.pinRevisions[id] = nil
            session.releaseToDesktop()
        case let .setSessionAlias(id, alias):
            resolve(id)?.setAlias(alias)
        case .expandAll: engine.expandAllStashes()
        case let .collapseAll(ids):
            let selected = Set(ids)
            let targets = inventory.sessions.filter { selected.contains($0.mergeID) && $0.acceptsPresentationRequests }
            for session in targets where session.isPinned { session.togglePin() }
            engine.applyPresentationCommand(targets, expanded: false, source: .explicit)
        case .reevaluateSeamApproach: engine.seam.reevaluate()
        }
    }
}

extension StashEngine {
    func stashFocusedWindow(_ locked: WindowInventoryService.LockedWindow, edge: DisplayEdge?, oneOff: Bool) {
        guard isRunning, !environmentGate.state.blocksUserGeometry, oneOff || settings.document.admitsAppShortcut(locked.bundleID) else {
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.stash-rejected",
                reason: "disallowedOrBlocked",
                appBundleID: locked.bundleID,
                details: ["oneOff": oneOff ? "true" : "false"]
            )
            return
        }
        guard let session = inventory.session(for: locked, oneOff: oneOff) else {
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.stash-rejected",
                reason: "windowIneligibleOrUnreadable",
                appBundleID: locked.bundleID,
                details: ["oneOff": oneOff ? "true" : "false"]
            )
            return
        }
        if oneOff && session.isManaged {
            let command: EngineCommand = session.desiredPresentationIsExpanded
                ? .collapse(id: session.mergeID, source: .shortcut) : .pin(id: session.mergeID, source: .shortcut)
            send(command)
        } else {
            stash(session, edge: edge, displayID: nil, oneOff: oneOff)
        }
    }

    fileprivate func stash(_ session: StashSession, edge: DisplayEdge?, displayID: String?, oneOff: Bool, allowDefaultSharedSeam: Bool = false) {
        if session.needsIdleVisibilityReconciliation {
            _ = session.reconcileIdleVisibilityDebt(retireTemporary: false)
        }
        guard FourStateSessionPolicy.transition(from: session.visualState, action: .stash) != nil,
              session.isIdle, !session.ownsWindowPresentation, !session.busy, !session.awaitingWindowControl,
              oneOff || settings.document.admitsAppShortcut(session.bundleID) else {
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.stash-rejected",
                reason: "sessionBusyOrUnavailable",
                appBundleID: session.bundleID,
                details: ["oneOff": oneOff ? "true" : "false"]
            )
            return
        }
        let captured = edge.map {
            session.captureCommand(edge: $0, displayID: displayID, allowDefaultSharedSeam: allowDefaultSharedSeam)
        } ?? session.captureNearestAllowed()
        if captured {
            if oneOff { session.markTemporary() }
            inventory.remember(session)
        } else {
            StashDiagnostics.recordFailure(
                category: .shortcutFailed,
                event: "shortcut.stash-rejected",
                reason: "captureRefused",
                appBundleID: session.bundleID,
                details: [
                    "oneOff": oneOff ? "true" : "false",
                    "edge": edge.map { $0 == .left ? "left" : "right" } ?? "nearest"
                ]
            )
            inventory.discardUncapturedOneOff(session)
        }
    }
}

private extension StashSession {
    func captureCommand(edge: DisplayEdge, displayID target: String?, allowDefaultSharedSeam: Bool = false) -> Bool {
        let control = services.control
        guard let frame = control.frame(of: windowElement),
              CaptureScopePolicy.admitsExplicitOneOff(isStandard: control.isStandardWindow(windowElement),
                  minimized: control.isMinimized(windowElement), fullScreen: control.isFullScreen(windowElement),
                  hasWindowNumber: windowID != nil, frame: frame) else { return false }
        let screens = NSScreen.screens
        let height = DisplayCatalog.primaryHeight(screens: screens)
        let geometries = DisplayCatalog.adjacencyGeometries(screens: screens)
        let display: DisplayGeometry?
        if let target {
            display = geometries.first { $0.id == target }
        } else {
            display = owningDisplay(for: frame, screens: screens, primaryHeight: height)?.0
        }
        guard let display, let screen = DisplayCatalog.screen(withID: display.id, screens: screens) else { return false }
        let connected = ConnectedDisplay(id: display.id, name: screen.localizedName, frame: screen.frame,
            isMain: DisplayCatalog.displayID(for: screen).map { CGDisplayIsMain($0) != 0 } ?? false)
        let selection = allowDefaultSharedSeam
            ? DisplayEdgePolicy.explicitPocketSelection(
                for: display,
                in: geometries,
                preferences: Preferences.shared.displayEdgePreferences,
                sharedSeamAvailable: services.spaces.isAvailable
            )
            : Preferences.shared.displayEdgeSelection(for: connected)
        let blockedDock = DisplayEdgePolicy.blockedDockSide(
            for: display,
            in: geometries,
            dockSide: Preferences.shared.resolvedDockSide()
        )
        guard StashSessionPolicy.canCapture(edge: edge, snapSide: Preferences.shared.snapPreference(for: bundleID),
                  blockedDockSide: blockedDock,
                  edgeEnabled: selection.isEnabled(edge))
        else { return false }
        return capture(edge: edge, frame: frame, display: display, screen: screen, primaryHeight: height)
    }
}
