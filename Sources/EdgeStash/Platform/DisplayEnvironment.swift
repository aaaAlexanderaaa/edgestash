import AppKit
import Combine
import EdgeStashLogic

final class DisplayEnvironment: NSObject, ObservableObject {
    static let shared = DisplayEnvironment()
    static let willChangeTopology = Notification.Name("EdgeStash.screenParametersWillChange")
    static let didChangeTopology = Notification.Name("EdgeStash.screenParametersDidChange")
    @Published private(set) var revision: UInt = 0
    private(set) var geometries: [DisplayGeometry] = []
    private(set) var primaryHeight: CGFloat = 0

    private var previousEdges: [String: DisplayEdgeSelection]?
    private var migratedEdges: [String: DisplayEdgeSelection] = [:]

    func edgePreferences(_ edges: [String: DisplayEdgeSelection]) -> [String: DisplayEdgeSelection] {
        if previousEdges != edges {
            migratedEdges = edges.isEmpty ? [:] : DisplayCatalog.migratingLegacyPreferences(edges)
            previousEdges = edges
        }
        return migratedEdges
    }

    override init() {
        super.init()
        refreshCache()
        NotificationCenter.default.addObserver(self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    func refreshCache() {
        let screens = NSScreen.screens
        geometries = DisplayCatalog.adjacencyGeometries(screens: screens)
        primaryHeight = DisplayCatalog.primaryHeight(screens: screens)
    }

    @objc private func screenParametersChanged() {
        NotificationCenter.default.post(name: Self.willChangeTopology, object: self)
        previousEdges = nil
        DisplayCatalog.invalidateIdentifierCache()
        refreshCache()
        revision &+= 1
        NotificationCenter.default.post(name: Self.didChangeTopology, object: self)
    }

    /// The Dock never sits at the top, so the side it occupies announces
    /// itself as the gap between a display's full frame and the frame macOS
    /// reports as usable. When displays disagree, the majority side wins.
    static func detectedDockSide(screens: [NSScreen] = NSScreen.screens) -> String? {
        var tallies: [String: Int] = [:]
        for screen in screens {
            let full = screen.frame
            let usable = screen.visibleFrame
            if usable.minY - full.minY > 1 {
                tallies["bottom", default: 0] += 1
            } else if usable.minX - full.minX > 1 {
                tallies["left", default: 0] += 1
            } else if full.maxX - usable.maxX > 1 {
                tallies["right", default: 0] += 1
            }
        }
        return tallies.max { $0.value < $1.value }?.key
    }

    func selection(for display: ConnectedDisplay,
        preferences: [String: DisplayEdgeSelection],
        screens: [NSScreen] = NSScreen.screens
    ) -> DisplayEdgeSelection {
        let geometries = DisplayCatalog.adjacencyGeometries(screens: screens)
        let geometry = geometries.first { $0.id == display.id }
            ?? DisplayGeometry(id: display.id, frame: display.frame)
        return DisplayEdgePolicy.resolvedSelection(
            for: geometry,
            in: geometries,
            preferences: preferences
        )
    }

}
