import AppKit
import Combine
import EdgeStashLogic

final class DisplaysSettingsModel: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private let settings: SettingsRepository
    private let environment: DisplayEnvironment
    private var subscriptions = Set<AnyCancellable>()

    init(settings: SettingsRepository = .shared, environment: DisplayEnvironment = .shared) {
        self.settings = settings
        self.environment = environment
        NotificationCenter.default.publisher(for: PreferenceSignal.didChange)
            .filter { note in
                (note.object as? SettingsRepository) === settings &&
                    (note.userInfo?["domains"] as? Set<PreferenceChangeDomain>)?.contains(.displays) == true
            }
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        environment.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
    }

    var displays: [ConnectedDisplay] { DisplayCatalog.connectedDisplays() }
    var topologyRevision: UInt { environment.revision }
    var geometries: [DisplayGeometry] { environment.geometries }
    var edges: [String: DisplayEdgeSelection] { environment.edgePreferences(settings.document.edgeMap ?? [:]) }

    func selection(for display: ConnectedDisplay) -> DisplayEdgeSelection {
        environment.selection(for: display, preferences: edges)
    }

    func setEnabled(_ enabled: Bool, edge: DisplayEdge, display: ConnectedDisplay) {
        settings.update { document in
            var edges = environment.edgePreferences(document.edgeMap ?? [:])
            var selection = environment.selection(for: display, preferences: edges)
            guard selection.isEnabled(edge) != enabled else { return }
            selection.setEnabled(enabled, for: edge)
            edges[display.id] = selection
            document.edgeMap = edges
        }
    }

    func reset(displayID: String) {
        settings.update { document in
            var edges = environment.edgePreferences(document.edgeMap ?? [:])
            guard edges.removeValue(forKey: displayID) != nil else { return }
            document.edgeMap = edges
        }
    }
}
