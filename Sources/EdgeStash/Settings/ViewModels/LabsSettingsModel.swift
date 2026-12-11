import Combine
import EdgeStashLogic
import SwiftUI

final class LabsSettingsModel: ObservableObject {
    static let hostDidChange = Notification.Name("EdgeStashLabsHostDidChange")
    let objectWillChange = ObservableObjectPublisher()

    struct Row: Identifiable {
        let spec: FeatureSpec
        let depth: Int
        let state: FeatureNodeState
        let badge: String?
        var id: String { spec.id }
    }

    struct Branch: Identifiable {
        let root: Row
        var children: [Row] = []
        var id: String { root.id }
    }

    private let host: FeatureHost?
    private let settings: SettingsRepository
    private let specs: [FeatureSpec]
    private var subscriptions = Set<AnyCancellable>()

    @MainActor init(host: FeatureHost?) {
        self.host = host
        settings = host?.settings ?? .shared
        specs = host?.specs ?? FeatureCatalog.allSpecs
        settings.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        if let host {
            NotificationCenter.default.publisher(for: Self.hostDidChange)
                .filter { ($0.object as? FeatureHost) === host }
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &subscriptions)
        }
    }

    var branches: [Branch] {
        let states = FeatureTreePolicy.states(specs: specs, desired: settings.document.enabledLabs)
        let ordered = FeatureTreePolicy.orderedTree(specs: specs)
        let titles = Dictionary(uniqueKeysWithValues: ordered.map { ($0.id, L10n.text($0.spec.titleKey)) })
        func badge(_ reason: FeatureDisabledReason?) -> String? {
            switch reason {
            case .parentOff(let id):
                if let ancestor = states[id]?.disabledReason { return badge(ancestor) }
                guard let title = titles[id] else { return nil }
                return String(format: L10n.text("labs.pausedParent"), title)
            case .missingPrerequisite(let ids):
                let names = ids.compactMap { titles[$0] }.joined(separator: L10n.text("list.separator"))
                return String(format: L10n.text("labs.requires"), names)
            case nil: return nil
            }
        }

        var result: [Branch] = []
        for item in ordered where item.spec.maturity == .lab {
            guard let state = states[item.id] else { continue }
            let row = Row(spec: item.spec, depth: item.depth, state: state, badge: badge(state.disabledReason))
            if item.depth == 0 { result.append(Branch(root: row)) }
            else if !result.isEmpty { result[result.count - 1].children.append(row) }
        }
        return result
    }

    func setDesired(_ enabled: Bool, for id: String) {
        settings.update { $0.enabledLabs[id] = enabled }
    }

    @MainActor func inlineSettings(for row: Row) -> AnyView? {
        guard row.state.effectiveEnabled || row.depth > 0 else { return nil }
        return host?.settingsView(for: row.id, context: FeatureSettingsContext(settings: settings))
    }
}
