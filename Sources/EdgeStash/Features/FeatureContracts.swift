import AppKit
import EdgeStashLogic
import SwiftUI

public enum WindowVisualState: String, Equatable {
    case idle, stashed, peeking, pinned
}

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
    let restoreFrame: CGRect?
    let markerFrame: CGRect?
    let isTemporaryOneOff: Bool
    let isControllable: Bool
    let tint: NSColor
    let material: StashMaterial
}

typealias PresentationSource = StashRequestSource

enum EngineCommand {
    case stashFocusedWindow(edge: DisplayEdge?, oneOff: Bool)
    case stashSession(id: String, edge: DisplayEdge, displayID: String?, oneOff: Bool)
    case peek(id: String, source: PresentationSource)
    case pin(id: String, source: PresentationSource)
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
    case reconcile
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
    private var hotkeys = Set<HotkeyToken>()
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
        let id = input.subscribe { [weak self] event in
            guard case let .keyDown(code, flags, _) = event, code == chord.key,
                  AppShortcutPolicy.normalizedModifiers(flags) == mods, self?.isCurrent == true,
                  ChordRecorder.shared.activeTarget == nil else { return }
            action()
        }
        let token = HotkeyToken(id: id)
        hotkeys.insert(token)
        return token
    }

    func unregisterHotkey(_ token: HotkeyToken) {
        if hotkeys.remove(token) != nil { host?.input.unsubscribe(token.id) }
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
        for token in hotkeys { unregisterHotkey(token) }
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
        for session in members where plan.targets.contains(session.mergeID) {
            session.setPresentation(expanded: target, source: source, commandID: commandID)
        }
    }

    func execute(in engine: StashEngine) {
        let inventory = engine.inventory
        func resolve(_ id: String) -> StashSession? { inventory.sessions.first { $0.mergeID == id } }
        func admitted(_ bundleID: String, oneOff: Bool) -> Bool {
            let settings = engine.settings.document
            return oneOff || CaptureScopePolicy.admitsPassiveDrag(bundleID: bundleID, scope: settings.captureScope,
                whitelisted: settings.apps[bundleID]?.stashOn == true, excluded: settings.excludedBundleIDs.contains(bundleID))
        }
        func stash(_ session: StashSession, edge: DisplayEdge?, displayID: String?, once: Bool) {
            guard session.isIdle, !session.busy, !session.awaitingWindowControl, admitted(session.bundleID, oneOff: once) else { return }
            if let edge {
                guard session.captureCommand(edge: edge, displayID: displayID) else { return }
            } else if !session.captureNearestAllowed() { return }
            inventory.remember(session)
            if once {
                engine.temporarySession = session
                if engine.settings.document.apps[session.bundleID]?.stashOn != true {
                    session.markTemporary()
                    inventory.watchFocusedWindow(app: session.application, appElement: session.appElement)
                }
            }
        }
        switch self {
        case let .stashFocusedWindow(edge, once):
            guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
                  TemporaryShortcutPolicy.canBegin(frontBundleID: app.bundleIdentifier, selfBundleID: Bundle.main.bundleIdentifier,
                                                   isRegular: app.activationPolicy == .regular),
                  let id = app.bundleIdentifier, admitted(id, oneOff: once),
                  let session = inventory.discover(app: app, bundleID: id, forTemporaryShortcut: once).focusedSession else { return }
            if once && session.isManaged {
                session.toggleFromShortcut()
                engine.temporarySession = session
            } else {
                stash(session, edge: edge, displayID: nil, once: once)
            }
        case let .stashSession(id, edge, displayID, once):
            guard let session = resolve(id) else { return }
            stash(session, edge: edge, displayID: displayID, once: once)
        case let .peek(id, source):
            resolve(id)?.setPresentation(expanded: true, source: source)
        case let .pin(id, source):
            guard let session = resolve(id), session.acceptsPresentationRequests, !session.isPinned else { return }
            if session.isExpanded, !session.busy { session.togglePin() }
            else {
                // Capture the admission before expand can synchronously call back or finish.
                let admission = session.presentationRequests.revision &+ 1
                let previous = engine.pinRevisions.updateValue(admission, forKey: id)
                if !session.expand(fromDock: false, source: source), engine.pinRevisions[id] == admission {
                    engine.pinRevisions[id] = previous
                }
            }
        case let .collapse(id, source):
            guard let session = resolve(id), session.acceptsPresentationRequests else { return }
            if session.isPinned, !source.isPassive { session.togglePin() }
            session.setPresentation(expanded: false, source: source)
        case let .release(id):
            guard let session = resolve(id), session.acceptsPresentationRequests else { return }
            engine.pinRevisions[id] = nil
            session.sessionAlias = nil
            session.shutdown(event: .visibleFallback)
            if !session.ownsWindowPresentation, let windowID = session.windowID {
                session.environmentGate.onForgetPlacement?(windowID, session.bundleID, false)
            }
        case let .setSessionAlias(id, alias):
            guard let session = resolve(id), session.isManaged else { return }
            let text = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
            let value = text?.isEmpty == false ? text : nil
            guard session.sessionAlias != value else { return }
            session.sessionAlias = value
            session.notifyChanged()
        case .expandAll: engine.expandAllStashes()
        case let .collapseAll(ids):
            let selected = Set(ids)
            engine.applyPresentationCommand(inventory.sessions.filter { selected.contains($0.mergeID) }, expanded: false, source: .explicit)
        case .reevaluateSeamApproach: engine.seam.reevaluate()
        }
    }
}

private extension StashSession {
    func captureCommand(edge: DisplayEdge, displayID target: String?) -> Bool {
        let control = services.control
        guard let frame = control.frame(of: windowElement),
              CaptureScopePolicy.admitsExplicitOneOff(isStandard: control.isStandardWindow(windowElement),
                  minimized: control.isMinimized(windowElement), fullScreen: control.isFullScreen(windowElement),
                  hasWindowNumber: windowID != nil, frame: frame) else { return false }
        let screens = NSScreen.screens
        let height = DisplayCatalog.primaryHeight(screens: screens)
        let display: DisplayGeometry?
        if let target {
            display = DisplayCatalog.adjacencyGeometries(screens: screens).first { $0.id == target }
        } else {
            display = owningDisplay(for: frame, screens: screens, primaryHeight: height)?.0
        }
        guard let display, let screen = DisplayCatalog.screen(withID: display.id, screens: screens) else { return false }
        let connected = ConnectedDisplay(id: display.id, name: screen.localizedName, frame: screen.frame,
            isMain: DisplayCatalog.displayID(for: screen).map { CGDisplayIsMain($0) != 0 } ?? false)
        guard StashSessionPolicy.canCapture(edge: edge, snapSide: Preferences.shared.snapPreference(for: bundleID),
                  blockedDockSide: Preferences.shared.resolvedDockSide(),
                  edgeEnabled: Preferences.shared.displayEdgeSelection(for: connected).isEnabled(edge))
        else { return false }
        return capture(edge: edge, frame: frame, display: display, screen: screen, primaryHeight: height)
    }
}
