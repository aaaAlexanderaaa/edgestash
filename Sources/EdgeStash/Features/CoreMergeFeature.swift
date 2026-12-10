import EdgeStashLogic

@MainActor
final class CoreMergeFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let coordinator: StashMergeCoordinator
    private let sessions: () -> [StashSession]
    private let seam: SeamApproachController
    private weak var context: EngineFeatureContext?
    private var mouseUp: InputSubscriptionToken?
    private var suppressed = Set<String>()
    private var changingSpace = false

    init(spec: FeatureSpec, coordinator: StashMergeCoordinator,
         sessions: @escaping () -> [StashSession], seam: SeamApproachController) {
        self.spec = spec
        self.coordinator = coordinator
        self.sessions = sessions
        self.seam = seam
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        changingSpace = false
        coordinator.onPointerActivity = { [weak context] in context?.send(.reevaluateSeamApproach) }
        seam.onFeatureTarget = { [weak coordinator, weak context] id in
            guard context?.isCurrent == true else { return }
            coordinator?.updateSeamApproachTarget(id)
        }
        reconcile()
    }

    func deactivate() {
        seam.onFeatureTarget = nil
        coordinator.onPointerActivity = nil
        reset()
        context = nil
    }

    func handle(_ event: EngineEvent) {
        guard context?.isCurrent == true else { return }
        switch event {
        case .sessionChanged, .sessionCollapsed, .sessionExpanded, .sessionEnded, .reconcile, .screenSetSettled:
            reconcile()
        case let .presentationRequested(id, request):
            if let session = sessions().first(where: { $0.mergeID == id }) {
                coordinator.notePresentationRequest(session, request: request)
            }
        case .focusChanged: break
        case .spaceWillChange:
            changingSpace = true
            reset()
        case .spaceDidSettle:
            changingSpace = false
            reconcile()
        case let .preferencesChanged(domains):
            if domains.contains(.general) || domains.contains(.displays) { reconcile() }
        }
    }

    func seamApproachSegments() -> [SeamApproachSegment] { coordinator.seamApproachSegments }
    func suppressedMarkerSessionIDs() -> Set<String> { suppressed }

    private func reconcile() {
        guard !changingSpace, let context else { return }
        let current = sessions()
        coordinator.reconcile(sessions: current)
        suppressed = Set(current.lazy.filter(\.markerSuppressed).map(\.mergeID))
        if suppressed.isEmpty {
            stopListeningForMouseUp()
        } else if mouseUp == nil {
            mouseUp = context.subscribeInput { [weak coordinator] event in
                if case .leftUp = event { coordinator?.rearmHoverAfterMouseUp() }
            }
        }
    }

    private func reset() {
        stopListeningForMouseUp()
        suppressed.removeAll()
        coordinator.resetForSpaceChange(sessions: sessions())
    }

    private func stopListeningForMouseUp() {
        if let mouseUp { context?.unsubscribe(mouseUp) }
        mouseUp = nil
    }
}
