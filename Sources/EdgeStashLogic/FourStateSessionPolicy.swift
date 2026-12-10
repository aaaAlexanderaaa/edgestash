import Foundation

public enum WindowVisualState: String, Equatable, CaseIterable {
    case idle, stashed, peeking, pinned

    public var hasEdgeHome: Bool { self != .idle }
    public var isPinned: Bool { self == .pinned }
    public var allowsAutomaticCollapse: Bool { self == .peeking }
}

public enum FourStateSessionPolicy {
    public enum Action: CaseIterable {
        case stash, peek, pin, unpin, collapse, release
    }

    /// The requested destination, not a claim that the window has reached it.
    public static func transition(from state: WindowVisualState, action: Action) -> WindowVisualState? {
        switch (state, action) {
        case (.idle, .stash), (.peeking, .collapse), (.pinned, .collapse): return .stashed
        case (.stashed, .peek), (.pinned, .unpin): return .peeking
        case (.stashed, .pin), (.peeking, .pin): return .pinned
        case (.stashed, .release), (.peeking, .release), (.pinned, .release): return .idle
        default: return nil
        }
    }

    public static func sessionAlias(_ alias: String?, in state: WindowVisualState) -> String? {
        guard state.hasEdgeHome,
              let name = alias?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }
}
