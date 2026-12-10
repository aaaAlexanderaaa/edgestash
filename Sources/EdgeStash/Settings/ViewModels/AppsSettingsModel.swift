import AppKit
import Combine
import EdgeStashLogic

final class AppsSettingsModel: ObservableObject {
    private let repository: SettingsRepository
    var objectWillChange: ObservableObjectPublisher { repository.objectWillChange }

    init(repository: SettingsRepository = .shared) { self.repository = repository }

    private var document: StoredDocumentV4 { repository.document }
    var scope: CaptureScope { document.captureScope }

    func isListed(_ id: String) -> Bool {
        switch scope {
        case .selectedApps: return document.apps[id]?.stashOn == true
        case .allAppsExceptExcluded: return document.excludedBundleIDs.contains(id)
        }
    }

    func setListed(_ listed: Bool, for id: String) {
        repository.update { doc in
            switch doc.captureScope {
            case .selectedApps:
                guard (doc.apps[id]?.stashOn == true) != listed else { return }
                doc.apps[id, default: AppStashProfile(stashOn: false)].stashOn = listed
            case .allAppsExceptExcluded:
                if listed {
                    if !doc.excludedBundleIDs.contains(id) { doc.excludedBundleIDs.append(id) }
                } else {
                    doc.excludedBundleIDs.removeAll { $0 == id }
                }
            }
        }
    }

    func entries(in catalog: [AppEntry]) -> [AppEntry] {
        guard scope == .allAppsExceptExcluded else { return catalog }
        let missing = Set(document.excludedBundleIDs).subtracting(catalog.map(\.id))
        let offline = missing.sorted().map { id in
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
            let name = url?.deletingPathExtension().lastPathComponent ?? id
            return AppEntry(id: id, name: name, icon: nil, isRunning: false)
        }
        return catalog + offline
    }

    func usesGlobalAppearance(for id: String) -> Bool {
        guard let profile = document.apps[id] else { return true }
        return profile.appearance?.material == nil && profile.appearance?.motion == nil && profile.tint == nil
    }

    func setUsesGlobalAppearance(_ inherit: Bool, for id: String) {
        guard inherit != usesGlobalAppearance(for: id) else { return }
        repository.update { doc in
            var profile = doc.apps[id] ?? AppStashProfile(stashOn: false)
            profile.appearance = inherit ? nil : StashAppearance(material: doc.globalDefaults.material.rawValue,
                                                                  motion: doc.globalDefaults.motion.rawValue)
            profile.tint = inherit ? nil : doc.globalDefaults.tint
            doc.apps[id] = profile
        }
    }

    func material(for id: String) -> StashMaterial {
        document.apps[id]?.appearance?.material.map { StashMaterial(rawValue: $0) ?? .glass } ?? document.globalDefaults.material
    }

    func motion(for id: String) -> StashWindowMotion {
        document.apps[id]?.appearance?.motion.map { StashWindowMotion(rawValue: $0) ?? .slide } ?? document.globalDefaults.motion
    }

    func tint(for id: String) -> String { document.apps[id]?.tint ?? document.globalDefaults.tint }

    func setAppearance(for id: String, material: StashMaterial? = nil, tint: String? = nil, motion: StashWindowMotion? = nil) {
        guard !usesGlobalAppearance(for: id) else { return }
        repository.update { doc in
            guard var profile = doc.apps[id] else { return }
            if let material { var style = profile.appearance ?? StashAppearance(); style.material = material.rawValue; profile.appearance = style }
            if let motion { var style = profile.appearance ?? StashAppearance(); style.motion = motion.rawValue; profile.appearance = style }
            if let tint { profile.tint = tint }
            doc.apps[id] = profile
        }
    }

    func edgeOverride(for id: String) -> String? { document.apps[id]?.sides }
    func edges(for id: String) -> String { Preferences.normalizeSnapSide(edgeOverride(for: id) ?? document.globalDefaults.sides) }
    func setEdges(_ side: String?, for id: String) {
        repository.update { $0.apps[id, default: AppStashProfile(stashOn: false)].sides = side }
    }
    var dockSide: String? {
        let mode = document.dockClearance.flatMap(DockClearanceMode.init(rawValue:)) ?? .automatic
        return mode == .automatic ? DisplayEnvironment.detectedDockSide() : mode.rawValue
    }
    func dockAction(for id: String) -> AllStashedDockAction {
        StashActivationPolicy.resolvedDockAction(document.apps[id]?.allStashedDock.flatMap(AllStashedDockAction.init(rawValue:)))
    }
    func setDockAction(_ action: AllStashedDockAction, for id: String) {
        repository.update { $0.apps[id, default: AppStashProfile(stashOn: false)].allStashedDock = action.rawValue }
    }
}
