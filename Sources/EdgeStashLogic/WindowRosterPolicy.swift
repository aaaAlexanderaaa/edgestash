import Foundation

public struct RosterRowModel: Equatable {
    public enum Badge: Equatable { case pinned, seam, oneOff }

    public let sessionID: String
    public let primaryTitle: String
    public let subtitle: String
    public let badge: Badge?
    public let ordinalLabel: String?
}

public enum WindowRosterPolicy {
    public struct Window {
        public let sessionID: String, appName: String
        public let windowTitle: String?, documentName: String?, sessionAlias: String?
        public let isPinned: Bool, isSeam: Bool, isOneOff: Bool

        public init(sessionID: String, appName: String, windowTitle: String? = nil,
                    documentName: String? = nil, sessionAlias: String? = nil,
                    isPinned: Bool = false, isSeam: Bool = false, isOneOff: Bool = false) {
            self.sessionID = sessionID
            self.appName = appName
            self.windowTitle = windowTitle
            self.documentName = documentName
            self.sessionAlias = sessionAlias
            self.isPinned = isPinned
            self.isSeam = isSeam
            self.isOneOff = isOneOff
        }

        fileprivate var alias: String? { WindowRosterPolicy.trim(sessionAlias) }
        fileprivate var title: String { alias ?? WindowRosterPolicy.trim(windowTitle) ?? appName }
    }

    public static let hoverDwell: TimeInterval = 0.10
    public static let dismissalGrace: TimeInterval = 0.18
    private static let gap: CGFloat = 10

    public static func rows(_ windows: [Window]) -> [RosterRowModel] {
        let ordered = windows.sorted { ($0.appName, $0.sessionID) < ($1.appName, $1.sessionID) }
        let counts = Dictionary(grouping: ordered, by: \.title).mapValues(\.count)
        var next: [String: Int] = [:]
        return ordered.map { window in
            let title = window.title
            var details: [String] = []
            if let document = basename(window.documentName), document != title { details.append(document) }
            if window.appName != title && details.last != window.appName { details.append(window.appName) }
            var ordinal: String?
            if window.alias == nil, counts[title, default: 0] > 1 {
                next[title, default: 0] += 1
                ordinal = "#\(next[title, default: 0])"
            }
            return RosterRowModel(sessionID: window.sessionID, primaryTitle: title,
                                  subtitle: details.joined(separator: " · "),
                                  badge: window.isPinned ? .pinned : window.isSeam ? .seam : window.isOneOff ? .oneOff : nil,
                                  ordinalLabel: ordinal)
        }
    }

    private static func trim(_ input: String?) -> String? {
        guard let value = input?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    private static func basename(_ input: String?) -> String? {
        guard let value = trim(input) else { return nil }
        let path = value.contains("://") ? URLComponents(string: value)?.percentEncodedPath.removingPercentEncoding : value
        guard let leaf = path?.split(separator: "/").last, leaf != ".", leaf != ".." else { return nil }
        return trim(String(leaf))
    }

    public static func cardFrame(rail: CGRect, edge: DisplayEdge, visibleFrame: CGRect,
                                 height: CGFloat, width: CGFloat = 256) -> CGRect {
        guard !visibleFrame.isEmpty, height > 0 else { return .zero }
        let w = min(visibleFrame.width, min(280, max(240, width)))
        let h = min(visibleFrame.height, height)
        let idealX = edge == .left ? rail.maxX + gap : rail.minX - gap - w
        return CGRect(x: max(visibleFrame.minX, min(idealX, visibleFrame.maxX - w)),
                      y: max(visibleFrame.minY, min(rail.midY - h / 2, visibleFrame.maxY - h)),
                      width: w, height: h)
    }

    public static func contains(pointer: CGPoint, rail: CGRect, card: CGRect) -> Bool {
        if rail.contains(pointer) || card.contains(pointer) { return true }
        guard !rail.isEmpty, !card.isEmpty else { return false }
        let (left, right) = rail.midX < card.midX ? (rail, card) : (card, rail)
        let width = right.minX - left.maxX
        let y = max(rail.minY, card.minY), top = min(rail.maxY, card.maxY)
        guard width > 0, width <= gap, top > y else { return false }
        return CGRect(x: left.maxX, y: y, width: width, height: top - y).contains(pointer)
    }
}
