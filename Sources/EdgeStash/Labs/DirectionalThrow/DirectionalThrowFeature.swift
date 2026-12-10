import EdgeStashLogic
import SwiftUI

@MainActor
final class DirectionalThrowFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private weak var context: EngineFeatureContext?
    private var registrations: [DisplayEdge: (chord: AppChord, token: HotkeyToken)] = [:]

    init(spec: FeatureSpec) { self.spec = spec }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        updateHotkeys()
    }

    func deactivate() {
        for item in registrations.values { context?.unregisterHotkey(item.token) }
        registrations.removeAll()
        for edge in DisplayEdge.allCases {
            ChordRecorder.shared.end(ifTarget: spec.id + "." + edge.throwKey)
        }
        context = nil
    }

    func handle(_ event: EngineEvent) {
        guard case let .preferencesChanged(domains) = event,
              domains.contains(where: { if case .labs = $0 { return true }; return false }) else { return }
        updateHotkeys()
    }

    private func updateHotkeys() {
        guard let context, context.isCurrent else { return }
        let config = context.featureConfig
        // Drop both old routes before installing replacements so a swap is atomic to input.
        for (edge, item) in registrations where edge.chord(in: config) != item.chord {
            registrations.removeValue(forKey: edge)
            context.unregisterHotkey(item.token)
        }
        for edge in DisplayEdge.allCases where registrations[edge] == nil {
            guard let chord = edge.chord(in: config),
                  let token = context.registerHotkey(chord, action: { [weak context] in
                      context?.send(.stashFocusedWindow(edge: edge, oneOff: true))
                  }) else { continue }
            registrations[edge] = (chord, token)
        }
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(ThrowSettings(context: context, settings: settings.settings))
    }
}

private extension DisplayEdge {
    var throwKey: String { self == .left ? "throwLeft" : "throwRight" }
    var throwTitle: String {
        L10n.text(self == .left ? "labs.capture.directionalThrow.left" : "labs.capture.directionalThrow.right")
    }

    func chord(in config: RawJSONObject) -> AppChord? {
        guard case let .object(fields) = config, case let .object(binding)? = fields[throwKey],
              case let .integer(rawMods)? = binding["mods"], let mods = UInt(exactly: rawMods),
              case let .integer(rawKey)? = binding["key"], let key = UInt16(exactly: rawKey)
        else { return nil }
        let normalized = AppShortcutPolicy.normalizedModifiers(mods)
        return normalized == 0 ? nil : AppChord(mods: normalized, key: key)
    }

    @MainActor func save(_ chord: AppChord?, in context: EngineFeatureContext) {
        guard context.isCurrent, case var .object(fields) = context.featureConfig else { return }
        fields[throwKey] = chord.map { .object(["mods": .integer(Int64($0.mods)), "key": .integer(Int64($0.key))]) }
        context.featureConfig = .object(fields)
    }
}

@MainActor
private struct ThrowSettings: View {
    @Environment(\.featureHost) private var host
    let context: EngineFeatureContext
    let settings: SettingsRepository

    var body: some View {
        ThrowShortcutRows(context: context, model: ShortcutsSettingsModel(settings: settings, host: host))
    }
}

@MainActor
private struct ThrowShortcutRows: View {
    let context: EngineFeatureContext
    @StateObject var model: ShortcutsSettingsModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(DisplayEdge.allCases, id: \.self) { edge in
                let chord = edge.chord(in: context.featureConfig)
                ShortcutEditor(targetID: context.featureID + "." + edge.throwKey, targetName: edge.throwTitle,
                               modifiers: chord?.mods, keyCode: chord?.key, model: model, apps: [],
                               save: { edge.save(AppChord(mods: $0, key: $1), in: context) },
                               clear: { edge.save(nil, in: context) }) {
                    Label(edge.throwTitle, systemImage: edge == .left ? "arrow.left" : "arrow.right")
                }
            }
        }
    }
}
