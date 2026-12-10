import AppKit
import EdgeStashLogic
import SwiftUI

@MainActor
final class FeatureHost {
    enum ResourceKind { case input, hotkey, timer, presentation }
    private struct Activation {
        let feature: any EdgeStashFeature
        let context: EngineFeatureContext
    }

    var onChange: (() -> Void)?
    let specs: [FeatureSpec]
    let input: InputMonitorService
    let presentation: PresentationHost
    let snapshots: (Bool) -> [SessionSnapshot]
    let perform: (EngineCommand) -> Void
    private let finishingMenuItems: () -> [NSMenuItem]
    private let finishingSettingsView: (String) -> AnyView?
    var settings: SettingsRepository { settingsSource ?? .shared }
    var displays: DisplayEnvironment { displaySource ?? .shared }
    private let settingsSource: SettingsRepository?
    private let displaySource: DisplayEnvironment?
    private let factories: [String: @MainActor () -> any EdgeStashFeature]
    private let order: [String]
    private var active: [String: Activation] = [:]
    private var generations: [String: UInt64] = [:]
    private var reconciling = false
    private var pending: Set<String>?

    init(specs: [FeatureSpec], factories: [String: @MainActor () -> any EdgeStashFeature],
         input: InputMonitorService, presentation: PresentationHost,
         snapshots: @escaping (Bool) -> [SessionSnapshot], perform: @escaping (EngineCommand) -> Void,
         settings: SettingsRepository? = nil, displays: DisplayEnvironment? = nil,
         finishingMenuItems: @escaping () -> [NSMenuItem] = { [] },
         finishingSettingsView: @escaping (String) -> AnyView? = { _ in nil }) {
        self.specs = specs
        self.factories = factories
        self.input = input
        self.presentation = presentation
        self.snapshots = snapshots
        self.perform = perform
        self.finishingMenuItems = finishingMenuItems
        self.finishingSettingsView = finishingSettingsView
        settingsSource = settings
        displaySource = displays
        switch FeatureTreePolicy.dependencyOrder(specs) {
        case .success(let nodes): order = nodes.map(\.id).filter { factories[$0] != nil }
        case .failure: order = []
        }
    }

    var activeFeatureCount: Int { active.count }
    func isActive(_ id: String) -> Bool { active[id]?.context.isCurrent == true }
    func hasLabRegistration(_ chord: AppChord) -> Bool {
        active.values.contains { $0.context.isCurrent && $0.context.registeredChords.contains(chord) }
    }

    var activeLabShortcuts: [(id: String, titleKey: String, chords: [AppChord])] {
        order.compactMap { id in
            guard let entry = active[id], entry.context.isCurrent, entry.feature.spec.maturity == .lab else { return nil }
            let chords = entry.context.registeredChords.filter { !StashHotkeys.isCoreShortcut($0, in: settings.document) }
            return chords.isEmpty ? nil : (id, entry.feature.spec.titleKey, chords)
        }
    }

    func isCurrent(_ id: String, _ generation: UInt64) -> Bool {
        active[id]?.context.activationGeneration == generation && generations[id] == generation
    }

    func resourceCount(for kind: ResourceKind) -> Int {
        active.values.reduce(0) { $0 + $1.context.resourceCount(for: kind) }
    }

    func reconcile(desired: [String: Bool], allowActivation: Bool = true) {
        let states = FeatureTreePolicy.states(specs: specs, desired: desired)
        update(to: Set(order.filter { states[$0]?.effectiveEnabled == true && (allowActivation || active[$0] != nil) }))
    }

    func shutdown() { update(to: []) }

    private func update(to wanted: Set<String>) {
        pending = wanted
        // Nested OFF takes effect before returning to the caller. Nested ON waits for teardown.
        guard !reconciling else { retire(except: wanted); return }
        let previous = active.mapValues { $0.context.activationGeneration }
        reconciling = true
        defer {
            reconciling = false
            if active.mapValues({ $0.context.activationGeneration }) != previous { onChange?() }
        }
        while let next = pending {
            pending = nil
            retire(except: next)
            for id in order where next.contains(id) && active[id] == nil {
                guard pending == nil else { break }
                guard let feature = factories[id]?(), feature.spec.id == id else { continue }
                guard pending == nil else { break }
                generations[id, default: 0] += 1
                let context = EngineFeatureContext(host: self, featureID: id, generation: generations[id]!)
                active[id] = Activation(feature: feature, context: context)
                feature.activate(in: context)
            }
        }
    }

    private func retire(except wanted: Set<String>) {
        // Cut off delivery to the whole disabled set before calling any plugin code.
        let retiring = order.reversed().compactMap { id -> Activation? in
            guard !wanted.contains(id), let entry = active.removeValue(forKey: id) else { return nil }
            generations[id, default: 0] += 1
            return entry
        }
        for entry in retiring {
            entry.feature.deactivate()
            entry.context.revokeAll()
        }
    }

    private func contributions<T>(_ body: (any EdgeStashFeature) -> [T]) -> [T] {
        let recipients = order.compactMap { active[$0] }
        return recipients.flatMap { entry -> [T] in
            guard entry.context.isCurrent else { return [] }
            let values = body(entry.feature)
            return entry.context.isCurrent ? values : []
        }
    }

    func handle(_ event: EngineEvent) {
        let recipients = order.compactMap { active[$0] }
        for entry in recipients where entry.context.isCurrent { entry.feature.handle(event) }
    }

    func menuBarItems() -> [NSMenuItem] { contributions { $0.menuBarItems() } + finishingMenuItems() }
    func seamApproachSegments() -> [SeamApproachSegment] { contributions { $0.seamApproachSegments() } }
    func suppressedMarkerSessionIDs() -> Set<String> { Set(contributions { Array($0.suppressedMarkerSessionIDs()) }) }

    func settingsView(for id: String, context: FeatureSettingsContext) -> AnyView? {
        guard let entry = active[id] else { return finishingSettingsView(id) }
        let view = entry.feature.makeSettingsView(context: context)
        return entry.context.isCurrent ? view : nil
    }
}
