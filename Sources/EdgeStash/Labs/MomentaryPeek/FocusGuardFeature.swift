import EdgeStashLogic

@MainActor
final class FocusGuardFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let momentary: () -> MomentaryPeekFeature?
    private weak var context: EngineFeatureContext?
    private var input: InputSubscriptionToken?

    init(spec: FeatureSpec, momentary: @escaping () -> MomentaryPeekFeature?) {
        self.spec = spec
        self.momentary = momentary
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        momentary()?.setGuard(self)
    }

    func deactivate() {
        stopWatching()
        momentary()?.clearGuard(self)
        context = nil
    }

    func watch(id: String, key: UInt16, inside: @escaping (String, InputMonitorService.Event) -> Bool,
               promote: @escaping () -> Void) {
        stopWatching()
        guard let context, context.isCurrent else { return }
        input = context.subscribeInput { [weak self] event in
            switch event {
            case .leftDown, .otherDown: break
            case .keyDown(let pressed, _, _) where pressed != key && pressed != 53: break
            default: return
            }
            guard let self, self.momentary()?.heldSessionID == id, inside(id, event),
                  self.context?.isCurrent == true, self.momentary()?.heldSessionID == id else { return }
            self.stopWatching()
            promote()
        }
    }

    func stopWatching() {
        if let input { context?.unsubscribe(input); self.input = nil }
    }
}
