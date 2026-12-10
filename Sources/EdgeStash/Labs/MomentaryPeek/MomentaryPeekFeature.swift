import EdgeStashLogic
import SwiftUI

@MainActor
final class MomentaryPeekFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let preferredTarget: () -> String?
    private let markerTarget: () -> String?
    private let interactionInside: (String, InputMonitorService.Event) -> Bool
    private let protectBorrow: (String?) -> Void
    private let isFocused: (String) -> Bool
    private var protectedID: String?
    private weak var context: EngineFeatureContext?
    private weak var focusGuard: FocusGuardFeature?
    private var hold = SmartRestashPolicy.Hold()
    private var heldKey: UInt16?
    private var release: InputSubscriptionToken?
    private var markerSpace: InputSubscriptionToken?
    private var shortcut: (AppChord, HotkeyToken)?
    private var revision: UInt = 0
    private var betweenSpaces = false
    private var admittingPeek = false

    init(spec: FeatureSpec, preferredTarget: @escaping () -> String?, markerTarget: @escaping () -> String?,
         interactionInside: @escaping (String, InputMonitorService.Event) -> Bool,
         protectBorrow: @escaping (String?) -> Void = { _ in }, isFocused: @escaping (String) -> Bool = { _ in false }) {
        self.spec = spec
        self.preferredTarget = preferredTarget
        self.markerTarget = markerTarget
        self.interactionInside = interactionInside
        self.protectBorrow = protectBorrow
        self.isFocused = isFocused
    }

    var heldSessionID: String? {
        switch hold.state {
        case .holding(let id), .promotedByInteraction(let id): return id
        default: return nil
        }
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        betweenSpaces = false
        updateShortcut()
        updateMarkerRoute()
    }

    func deactivate() {
        abandon()
        if let markerSpace { context?.unsubscribe(markerSpace) }
        if let shortcut { context?.unregisterHotkey(shortcut.1) }
        markerSpace = nil
        shortcut = nil
        focusGuard = nil
        ChordRecorder.shared.end(ifTarget: spec.id + ".shortcut")
        context = nil
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case let .presentationRequested(id, request) where id == protectedID && !request.source.isPassive:
            if admittingPeek && request.expanded && request.source == .shortcut { admittingPeek = false }
            else { abandon() }
        case .spaceWillChange: betweenSpaces = true; abandon(); updateMarkerRoute()
        case .spaceDidSettle: betweenSpaces = false; updateMarkerRoute()
        case .screenSetSettled: abandon(); updateMarkerRoute()
        case let .sessionEnded(id), let .sessionCollapsed(id):
            if protectedID == id || heldSessionID == id { abandon() }
            updateMarkerRoute()
        case let .sessionChanged(id), let .sessionExpanded(id):
            if protectedID == id || heldSessionID == id {
                let target = context?.snapshots().first { $0.id == id }
                if target?.isControllable != true || target?.visualState == .pinned || target?.visualState == .idle { abandon() }
            }
            updateMarkerRoute()
        case .preferencesChanged(let domains) where domains.contains(where: { if case .labs = $0 { return true }; return false }):
            updateShortcut()
        case .focusChanged:
            if heldSessionID == nil, let id = protectedID, !isFocused(id) { setProtected(nil) }
        case .reconcile: updateMarkerRoute()
        default: break
        }
    }

    private func updateShortcut() {
        guard let context, context.isCurrent else { return }
        let chord = QuickRecallChord.read("shortcut", in: context.featureConfig)
        guard chord != shortcut?.0 else { return }
        if let old = shortcut {
            shortcut = nil
            context.unregisterHotkey(old.1)
            if heldKey == old.0.key { finish() }
        }
        guard let chord, let token = context.registerHotkey(chord, action: { [weak self] in
            guard let self, self.heldSessionID == nil, !self.betweenSpaces, let id = self.preferredTarget() else { return }
            _ = self.begin(id: id, key: chord.key, modifiers: chord.mods)
        }) else { return }
        shortcut = (chord, token)
    }

    private func updateMarkerRoute() {
        guard let context, context.isCurrent else { return }
        let needed = !betweenSpaces && context.snapshots().contains {
            $0.visualState == .stashed && $0.presentation == .slideOffscreen && $0.isControllable
        }
        if !needed {
            if let markerSpace { context.unsubscribe(markerSpace); self.markerSpace = nil }
        } else if markerSpace == nil {
            markerSpace = context.subscribeInput { [weak self] event in
                guard case let .keyDown(49, flags, _) = event, AppShortcutPolicy.normalizedModifiers(flags) == 0,
                      let self, self.heldSessionID == nil, !self.betweenSpaces,
                      ChordRecorder.shared.activeTarget == nil, let id = self.markerTarget() else { return }
                _ = self.beginSpace(id: id)
            }
        }
    }

    @discardableResult
    func beginSpace(id: String) -> Bool {
        guard ChordRecorder.shared.activeTarget == nil else { return false }
        return begin(id: id, key: 49, modifiers: 0)
    }

    private func begin(id: String, key: UInt16, modifiers: UInt) -> Bool {
        guard !betweenSpaces, let context, context.isCurrent, heldSessionID == nil,
              let target = context.snapshots().first(where: { $0.id == id }), target.isControllable,
              target.visualState == .stashed, hold.begin(sessionID: id, presentation: target.presentation) else { return false }
        heldKey = key
        revision &+= 1
        let current = revision
        let token = context.watchKeyRelease(key, modifiers: modifiers) { [weak self] in
            guard let self, self.revision == current else { return }
            self.finish()
        }
        guard let token, context.isCurrent, revision == current else {
            if let token { context.unsubscribe(token) }
            if revision == current { abandon() }
            return false
        }
        release = token
        setProtected(id)
        observeInteraction()
        admittingPeek = true
        context.send(.peek(id: id, source: .shortcut))
        admittingPeek = false
        return true
    }

    func setGuard(_ feature: FocusGuardFeature) {
        focusGuard = feature
        observeInteraction()
    }

    func clearGuard(_ feature: FocusGuardFeature) {
        if focusGuard === feature {
            focusGuard = nil
            if heldSessionID == nil { setProtected(nil) }
        }
    }

    private func observeInteraction() {
        guard case let .holding(id) = hold.state, let key = heldKey, let focusGuard else { return }
        let current = revision
        focusGuard.watch(id: id, key: key, inside: interactionInside) { [weak self] in
            guard let self, self.revision == current else { return }
            self.hold.interact(sessionID: id, focusGuardEnabled: true)
        }
    }

    private func finish() {
        guard let context, context.isCurrent, let held = heldSessionID else { abandon(); return }
        let action = hold.release(focusGuardEnabled: context.isFeatureActive("labs.interactions.focusGuard"))
        stopWatching()
        guard case let .collapse(id)? = action else {
            if !isFocused(held) { setProtected(nil) }
            return
        }
        setProtected(nil)
        defer { hold.finishReturn(sessionID: id) }
        guard let row = context.snapshots().first(where: { $0.id == id }),
              row.isControllable, row.visualState == .peeking || row.visualState == .stashed else { return }
        // A quick key-up can precede the expand completion. Queue the inverse on the same window.
        context.send(.collapse(id: id, source: .shortcut))
    }

    private func stopWatching() {
        revision &+= 1
        heldKey = nil
        focusGuard?.stopWatching()
        if let release { context?.unsubscribe(release); self.release = nil }
    }

    private func setProtected(_ id: String?) {
        guard protectedID != id else { return }
        protectedID = id
        protectBorrow(id)
    }

    private func abandon() {
        setProtected(nil)
        stopWatching()
        hold.reset()
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(ShortcutSettings(context: context, settings: settings.settings))
    }

    private struct ShortcutSettings: View {
        @Environment(\.featureHost) private var host
        let context: EngineFeatureContext
        let settings: SettingsRepository
        var body: some View {
            let title = L10n.text("labs.interactions.momentaryPeek.shortcut")
            let chord = QuickRecallChord.read("shortcut", in: context.featureConfig)
            ShortcutEditor(targetID: context.featureID + ".shortcut", targetName: title,
                           modifiers: chord?.mods, keyCode: chord?.key,
                           model: ShortcutsSettingsModel(settings: settings, host: host), apps: [],
                           save: { QuickRecallChord.save(AppChord(mods: $0, key: $1), key: "shortcut", in: context) },
                           clear: { QuickRecallChord.save(nil, key: "shortcut", in: context) }) {
                Label(title, systemImage: "keyboard")
            }
        }
    }
}
