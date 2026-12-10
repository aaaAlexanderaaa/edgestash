import Foundation

public enum QuickRecallPolicy {
    public struct Candidate {
        public let window: WindowRosterPolicy.Window
        public let displayOrder: Int
        public let edge: DisplayEdge?

        public init(window: WindowRosterPolicy.Window, displayOrder: Int, edge: DisplayEdge?) {
            self.window = window
            self.displayOrder = displayOrder
            self.edge = edge
        }
    }

    public static func rankedIDs(_ candidates: [Candidate], query: String, recentID: String? = nil) -> [String] {
        let needle = folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let ranked = candidates.compactMap { candidate -> (Int, Int, Int, String, String)? in
            let window = candidate.window
            let app = folded(window.appName)
            let rank: Int
            if needle.isEmpty {
                rank = window.sessionID == recentID ? 0 : 1
            } else {
                let alias = folded(window.sessionAlias ?? "")
                let title = folded(window.windowTitle ?? "")
                let document = folded(window.documentName ?? "")
                if alias.hasPrefix(needle) { rank = 0 }
                else if app.hasPrefix(needle) { rank = 1 }
                else if title.contains(needle) || document.contains(needle) { rank = 2 }
                else if [alias, app, title, document].contains(where: { matches(needle, within: $0) }) { rank = 3 }
                else { return nil }
            }
            return (rank, candidate.displayOrder, candidate.edge?.rawValue ?? Int.max, app, window.sessionID)
        }
        return ranked.sorted(by: <).map { $0.4 }
    }

    private static func folded(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func matches(_ needle: String, within field: String) -> Bool {
        var next = needle.startIndex
        for character in field where character == needle[next] {
            next = needle.index(after: next)
            if next == needle.endIndex { return true }
        }
        return false
    }

    public static func selectedIndex(_ previous: Int?, count: Int, queryChanged: Bool = false) -> Int? {
        guard count > 0 else { return nil }
        return queryChanged ? 0 : min(max(0, previous ?? 0), count - 1)
    }

    public static func moveSelection(from previous: Int?, delta: Int, count: Int) -> Int? {
        guard let index = selectedIndex(previous, count: count) else { return nil }
        return index + min(max(delta, -index), count - 1 - index)
    }

    public static func directSelectIndex(forDigit digit: Int, count: Int) -> Int? {
        guard (1...9).contains(digit), digit <= count else { return nil }
        return digit - 1
    }
}
