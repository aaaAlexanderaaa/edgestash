public enum SpatialDecksPolicy {
    public struct Deck: Identifiable, Codable, Equatable {
        public let id: String
        public var name: String
        public var bundleIDs: [String]
        public var sessionIDs: [String]
        public var preferredScreenSetKey: String?

        public init(id: String, name: String, bundleIDs: [String] = [], sessionIDs: [String] = [],
                    preferredScreenSetKey: String? = nil) {
            self.id = id
            self.name = name
            self.bundleIDs = bundleIDs
            self.sessionIDs = sessionIDs
            self.preferredScreenSetKey = preferredScreenSetKey
        }
    }

    public struct Window {
        public let id: String
        public let bundleID: String
        public let state: WindowVisualState
        public let isControllable: Bool

        public init(id: String, bundleID: String, state: WindowVisualState, isControllable: Bool) {
            self.id = id
            self.bundleID = bundleID
            self.state = state
            self.isControllable = isControllable
        }
    }

    public enum Batch: Equatable {
        case pin([String])
        case collapse([String])
    }

    public static func batch(for deck: Deck, windows: [Window]) -> Batch? {
        let specific = Set(deck.sessionIDs)
        let apps = Set(deck.bundleIDs)
        var seen: Set<String> = []
        let members = windows.filter {
            $0.isControllable && $0.state.hasEdgeHome &&
            (specific.contains($0.id) || apps.contains($0.bundleID)) && seen.insert($0.id).inserted
        }
        guard !members.isEmpty else { return nil }
        if members.contains(where: { $0.state == .stashed }) {
            return .pin(members.filter { !$0.state.isPinned }.map(\.id))
        }
        return .collapse(members.map(\.id))
    }

    public struct Suggestions {
        private var currentKey: String?

        public init(currentKey: String?) {
            self.currentKey = currentKey
        }

        /// A settled topology offers at most one deck. Only explicit Apply requests its batch.
        public mutating func observe(settledKey: String, decks: [Deck], windows: [Window]) -> String? {
            let previous = currentKey
            currentKey = settledKey
            guard let previous, previous != settledKey, !settledKey.isEmpty else { return nil }
            return decks.first { $0.preferredScreenSetKey == settledKey && batch(for: $0, windows: windows) != nil }?.id
        }
    }
}
