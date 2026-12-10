import Foundation

public enum SmartRestashPolicy {
    public enum Action: Equatable {
        case collapse(String)
    }

    public struct Hold {
        public enum State: Equatable {
            case idle
            case holding(String)
            case promotedByInteraction(String)
            case returning(String)
        }

        public private(set) var state: State = .idle
        public init() {}

        public mutating func begin(sessionID: String, presentation: StashCollapsePresentation?) -> Bool {
            guard state == .idle, presentation == .slideOffscreen else { return false }
            state = .holding(sessionID)
            return true
        }

        public mutating func interact(sessionID: String, focusGuardEnabled: Bool) {
            if focusGuardEnabled && state == .holding(sessionID) { state = .promotedByInteraction(sessionID) }
        }

        public mutating func release(focusGuardEnabled: Bool) -> Action? {
            let target: String
            switch state {
            case let .holding(id): target = id
            case let .promotedByInteraction(id):
                if focusGuardEnabled { state = .idle; return nil }
                target = id
            case .idle, .returning: return nil
            }
            state = .returning(target)
            return .collapse(target)
        }

        public mutating func finishReturn(sessionID: String) {
            if state == .returning(sessionID) { state = .idle }
        }

        public mutating func reset() { state = .idle }
    }

    public static let focusLossDelay: TimeInterval = 0.350

    public static func shouldAutoRestashOnFocusLoss(
        visualState: WindowVisualState, mouseButtonPressed: Bool, hasBlockingPanel: Bool,
        focusLostFor: TimeInterval?
    ) -> Bool {
        guard visualState.allowsAutomaticCollapse, !mouseButtonPressed, !hasBlockingPanel,
              let elapsed = focusLostFor else { return false }
        return elapsed.isFinite && elapsed >= focusLossDelay
    }
}
