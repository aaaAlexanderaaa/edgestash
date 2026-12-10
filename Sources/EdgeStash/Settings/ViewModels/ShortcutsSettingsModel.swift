import Combine
import EdgeStashLogic
import Foundation

final class ShortcutsSettingsModel: ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private let settings: SettingsRepository
    private weak var host: FeatureHost?
    private var subscriptions = Set<AnyCancellable>()

    @MainActor init(settings: SettingsRepository, host: FeatureHost? = nil) {
        self.settings = settings
        self.host = host
        settings.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        if let host {
            NotificationCenter.default.publisher(for: LabsSettingsModel.hostDidChange)
                .filter { ($0.object as? FeatureHost) === host }
                .sink { [weak self] _ in self?.objectWillChange.send() }
                .store(in: &subscriptions)
        }
    }

}

@MainActor
extension ShortcutsSettingsModel {
    var document: StoredDocumentV4 { settings.document }
    var labShortcuts: [(id: String, titleKey: String, chords: [AppChord])] { host?.activeLabShortcuts ?? [] }

    func setExpandAll(_ chord: AppChord?) {
        settings.update { $0.expandAllChord = chord }
    }

    func setTransient(_ chord: AppChord?) {
        settings.update { $0.transientMods = chord?.mods; $0.transientKey = chord?.key }
    }

    func setAppChord(_ chord: AppChord, for id: String) {
        settings.update { doc in
            guard doc.admitsAppShortcut(id) else { return }
            doc.apps[id, default: AppStashProfile(stashOn: false)].chord = chord
        }
    }

    func clearAppChord(_ chord: AppChord, for id: String, expectedEnabled: Bool) {
        settings.update { doc in
            guard doc.apps[id]?.chord == chord, doc.admitsAppShortcut(id) == expectedEnabled else { return }
            doc.apps[id]?.chord = nil
        }
    }

    func setScope(_ scope: AppShortcutWindowScope, for id: String) {
        settings.update { doc in
            guard doc.admitsAppShortcut(id) else { return }
            doc.apps[id, default: AppStashProfile(stashOn: false)].chordScope = scope
        }
    }
}
