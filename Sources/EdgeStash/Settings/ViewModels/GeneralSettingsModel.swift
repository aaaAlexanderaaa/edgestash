import Combine
import EdgeStashLogic
import SwiftUI

final class GeneralSettingsModel: ObservableObject {
    private let repository: SettingsRepository
    var objectWillChange: ObservableObjectPublisher { repository.objectWillChange }

    init(repository: SettingsRepository = .shared) {
        self.repository = repository
    }

    var captureScope: CaptureScope {
        get { repository.document.captureScope }
        set { repository.update { $0.captureScope = newValue } }
    }

    var defaults: GlobalStashDefaults { repository.document.globalDefaults }
    var hasSelectedApps: Bool { repository.document.apps.values.contains(where: \.stashOn) }

    func setting<Value>(_ field: WritableKeyPath<GlobalStashDefaults, Value>) -> Binding<Value> {
        Binding(get: { self.defaults[keyPath: field] }, set: { value in
            self.repository.update { $0.globalDefaults[keyPath: field] = value }
        })
    }
}
