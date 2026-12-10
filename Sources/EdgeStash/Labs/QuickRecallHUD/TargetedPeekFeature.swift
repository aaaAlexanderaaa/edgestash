import EdgeStashLogic
import SwiftUI

@MainActor
final class TargetedPeekFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private weak var context: EngineFeatureContext?
    private var targets: [Int: String] = [:]
    private var routes: [Int: (chord: AppChord, token: HotkeyToken)] = [:]

    init(spec: FeatureSpec) { self.spec = spec }

    static func title(for slot: Int) -> String {
        switch slot {
        case 1: return L10n.text("labs.recall.targetedPeek.slot1")
        case 2: return L10n.text("labs.recall.targetedPeek.slot2")
        default: return L10n.text("labs.recall.targetedPeek.slot3")
        }
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        updateRoutes()
    }

    func deactivate() {
        for route in routes.values { context?.unregisterHotkey(route.token) }
        for slot in 1...3 { ChordRecorder.shared.end(ifTarget: spec.id + ".slot\(slot)") }
        routes.removeAll()
        targets.removeAll()
        context = nil
    }

    func bind(slot: Int, to sessionID: String) {
        guard (1...3).contains(slot), let context, context.isCurrent,
              context.snapshots().contains(where: {
                  $0.id == sessionID && $0.isControllable && $0.visualState.hasEdgeHome
              }), context.isCurrent else { return }
        targets[slot] = sessionID
    }

    private func clear(_ sessionID: String) { targets = targets.filter { $0.value != sessionID } }

    func handle(_ event: EngineEvent) {
        switch event {
        case let .sessionEnded(id): clear(id)
        case let .sessionChanged(id) where targets.values.contains(id):
            if context?.snapshots().contains(where: { $0.id == id && $0.visualState.hasEdgeHome }) != true { clear(id) }
        case let .preferencesChanged(domains) where domains.contains(where: { if case .labs = $0 { return true }; return false }):
            updateRoutes()
        default: break
        }
    }

    private func trigger(_ slot: Int) {
        guard let context, context.isCurrent, let id = targets[slot] else { return }
        guard let target = context.snapshots().first(where: { $0.id == id && $0.visualState.hasEdgeHome })
        else { clear(id); return }
        guard context.isCurrent, target.isControllable else { return }
        switch target.visualState {
        case .stashed: context.send(.peek(id: id, source: .shortcut))
        case .peeking: context.send(.collapse(id: id, source: .shortcut))
        case .pinned, .idle: break
        }
    }

    private func updateRoutes() {
        guard let context, context.isCurrent else { return }
        let config = context.featureConfig
        for (slot, route) in routes where QuickRecallChord.read("slot\(slot)", in: config) != route.chord {
            routes.removeValue(forKey: slot)
            context.unregisterHotkey(route.token)
        }
        for slot in 1...3 where routes[slot] == nil {
            guard let chord = QuickRecallChord.read("slot\(slot)", in: config),
                  let token = context.registerHotkey(chord, action: { [weak self] in self?.trigger(slot) }) else { continue }
            routes[slot] = (chord, token)
        }
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(SlotSettings(context: context, settings: settings.settings))
    }

    private struct SlotSettings: View {
        @Environment(\.featureHost) private var host
        let context: EngineFeatureContext
        let settings: SettingsRepository
        var body: some View {
            Slots(context: context, model: ShortcutsSettingsModel(settings: settings, host: host))
        }
    }

    private struct Slots: View {
        let context: EngineFeatureContext
        @StateObject var model: ShortcutsSettingsModel

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(1...3, id: \.self) { slot in
                    let key = "slot\(slot)"
                    let title = TargetedPeekFeature.title(for: slot)
                    let chord = QuickRecallChord.read(key, in: context.featureConfig)
                    ShortcutEditor(targetID: context.featureID + "." + key, targetName: title,
                                   modifiers: chord?.mods, keyCode: chord?.key, model: model, apps: [],
                                   save: { QuickRecallChord.save(AppChord(mods: $0, key: $1), key: key, in: context) },
                                   clear: { QuickRecallChord.save(nil, key: key, in: context) }) {
                        Text(verbatim: title)
                    }
                }
            }
        }
    }
}
