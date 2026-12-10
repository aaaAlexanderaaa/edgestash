import EdgeStashLogic

@MainActor
final class SessionAliasFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let onAvailability: (Bool) -> Void

    init(spec: FeatureSpec, onAvailability: @escaping (Bool) -> Void = { _ in }) {
        self.spec = spec
        self.onAvailability = onAvailability
    }

    func activate(in context: EngineFeatureContext) {
        guard context.isCurrent else { return }
        onAvailability(true)
    }

    func deactivate() { onAvailability(false) }
}
