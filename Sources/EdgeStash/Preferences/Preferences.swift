import AppKit
import Combine
import EdgeStashLogic

/// Compatibility bindings for the existing Settings pages. Each edit goes to one domain store.
final class Preferences: ObservableObject {
    static let shared = Preferences()
    let objectWillChange = ObservableObjectPublisher()
    static let defaultGateSpanX: CGFloat = 60
    static let defaultGateSpanY: CGFloat = 60
    static let maxGateSpanX: CGFloat = 500
    static let maxGateSpanY: CGFloat = 500
    static let defaultRevealDelayMS = 150

    private let repository: SettingsRepository
    private let displays = DisplayEnvironment.shared
    private let rescue = RescueJournalStore.shared
    private let screenSets = ScreenSetStore.shared
    private let login: LoginItemAdapter
    private var subscriptions = Set<AnyCancellable>()
    private var document: StoredDocumentV4 { repository.document }
    private var defaults: GlobalStashDefaults { document.globalDefaults }

    private init() {
        PreferenceStore.sweepStaleDefaultKeys(in: .standard)
        let repository = SettingsRepository.shared
        self.repository = repository
        login = LoginItemAdapter(storedFlag: repository.document.launchAtLogin) { enabled in
            repository.update { $0.launchAtLogin = enabled }
        }
        for publisher in [repository.objectWillChange, login.objectWillChange, displays.objectWillChange,
                          rescue.objectWillChange, screenSets.objectWillChange] {
            publisher.sink { [weak self] in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
    }

    var gateSpanX: CGFloat {
        get { defaults.gateSpanX }
        set { repository.update { $0.globalDefaults.gateSpanX = min(max(0, newValue), Self.maxGateSpanX) } }
    }
    var gateSpanY: CGFloat {
        get { defaults.gateSpanY }
        set { repository.update { $0.globalDefaults.gateSpanY = min(max(0, newValue), Self.maxGateSpanY) } }
    }
    var revealDelayMS: Int {
        get { defaults.revealDelayMS }
        set { repository.update { $0.globalDefaults.revealDelayMS = newValue } }
    }
    var mergesStrips: Bool {
        get { defaults.mergesStrips }
        set { repository.update { $0.globalDefaults.mergesStrips = newValue } }
    }
    var decoratesSlides: Bool {
        get { defaults.decoratesSlides }
        set { repository.update { $0.globalDefaults.decoratesSlides = newValue } }
    }
    var fallbackToMinimizeWhenClamped: Bool {
        get { defaults.fallbackToMinimizeWhenClamped }
        set { repository.update { $0.globalDefaults.fallbackToMinimizeWhenClamped = newValue } }
    }
    var menuBarItemVisible: Bool {
        get { document.showsMenuBarToggle ?? true }
        set { repository.update { $0.showsMenuBarToggle = newValue } }
    }
    var appLanguage: AppLanguage {
        get { document.appLanguage ?? .system }
        set { repository.update { $0.appLanguage = newValue == .system ? nil : newValue } }
    }
    var diagnosticsRecorderEnabled: Bool {
        get { document.diagnosticsRecorderEnabled ?? false }
        set { repository.update { $0.diagnosticsRecorderEnabled = newValue } }
    }
    var advisedSeamRevealLimitation: Bool {
        get { document.advisedSeamRevealLimitation ?? false }
        set { repository.update { $0.advisedSeamRevealLimitation = newValue } }
    }
    var persistenceFailed: Bool { repository.lastSaveFailed || rescue.rescueSaveFailed || screenSets.saveFailed }
    var storedScreenSets: [StoredScreenSet] { screenSets.storedScreenSets }
    var rescueDossiers: [RescueDossier] { rescue.records }
    func hasPendingRescueDossiers() -> Bool { !rescue.records.isEmpty }
    @discardableResult func upsertRescueDossier(_ dossier: RescueDossier, replacing expected: RescueDossier? = nil) -> Bool {
        rescue.upsert(dossier, replacing: expected)
    }

    var appProfiles: [String: AppStashProfile] { document.apps }
    func stashActive(bundleID: String) -> Bool {
        CaptureScopePolicy.admitsPassiveDrag(bundleID: bundleID, scope: document.captureScope,
            whitelisted: appProfiles[bundleID]?.stashOn == true, excluded: document.excludedBundleIDs.contains(bundleID))
    }
    func tintKey(for bundleID: String) -> String { appProfiles[bundleID]?.tint ?? defaults.tint }
    func stripColor(for bundleID: String) -> NSColor { Self.stripColor(token: tintKey(for: bundleID)) }
    static func stripColor(token: String) -> NSColor { StashColorResolver.stripColor(token: token) }
    func snapPreference(for bundleID: String) -> String { Self.normalizeSnapSide(appProfiles[bundleID]?.sides ?? defaults.sides) }
    static func normalizeSnapSide(_ rawValue: String?) -> String {
        rawValue == "left" ? "left" : rawValue == "right" ? "right" : "both"
    }

    func applyAppStash(bundleID: String, stashOn: Bool, tint: String) {
        repository.update {
            var profile = $0.apps[bundleID] ?? AppStashProfile(stashOn: false)
            profile.stashOn = stashOn
            if (profile.tint ?? $0.globalDefaults.tint) != tint { profile.tint = tint }
            $0.apps[bundleID] = profile
        }
    }
    func appearance(for bundleID: String) -> StashAppearance {
        let saved = appProfiles[bundleID]?.appearance
        return StashAppearance(material: saved?.material ?? defaults.material.rawValue,
                               motion: saved?.motion ?? defaults.motion.rawValue)
    }
    func applyAppearance(bundleID: String, material: StashMaterial? = nil, motion: StashWindowMotion? = nil) {
        let current = appearance(for: bundleID)
        var override = appProfiles[bundleID]?.appearance ?? StashAppearance()
        if let material, material != current.resolvedMaterial { override.material = material.rawValue }
        if let motion, motion != current.resolvedMotion { override.motion = motion.rawValue }
        guard override != (appProfiles[bundleID]?.appearance ?? StashAppearance()) else { return }
        repository.update { $0.apps[bundleID, default: AppStashProfile(stashOn: false)].appearance = override }
    }
    func applySnapSide(bundleID: String, snapSide: String) {
        repository.update { $0.apps[bundleID, default: AppStashProfile(stashOn: false)].sides = Self.normalizeSnapSide(snapSide) }
    }
    func setSnapSideForEnabledApps(_ snapSide: String) {
        let side = Self.normalizeSnapSide(snapSide)
        repository.update { document in
            for (id, app) in document.apps where app.stashOn && (app.sides ?? document.globalDefaults.sides) != side {
                document.apps[id]?.sides = side
            }
        }
    }

    var displayTopologyRevision: UInt { displays.revision }
    var dockClearance: DockClearanceMode { document.dockClearance.flatMap(DockClearanceMode.init(rawValue:)) ?? .automatic }
    func setDockClearance(_ mode: DockClearanceMode) { repository.update { $0.dockClearance = mode.rawValue } }
    func resolvedDockSide() -> String? { dockClearance == .automatic ? Self.detectedDockSide() : dockClearance.rawValue }
    static func detectedDockSide(screens: [NSScreen] = NSScreen.screens) -> String? { DisplayEnvironment.detectedDockSide(screens: screens) }
    var displayEdgePreferences: [String: DisplayEdgeSelection] { displays.edgePreferences(document.edgeMap ?? [:]) }
    func displayEdgeSelection(for display: ConnectedDisplay, screens: [NSScreen] = NSScreen.screens) -> DisplayEdgeSelection {
        displays.selection(for: display, preferences: displayEdgePreferences, screens: screens)
    }
    func setDisplayEdgeEnabled(_ enabled: Bool, edge: DisplayEdge, display: ConnectedDisplay, screens: [NSScreen] = NSScreen.screens) {
        var selection = displayEdgeSelection(for: display, screens: screens)
        selection.setEnabled(enabled, for: edge)
        var edges = displayEdgePreferences
        edges[display.id] = selection
        repository.update { $0.edgeMap = edges }
    }
    func resetDisplayEdgeSelection(displayID: String) {
        var edges = displayEdgePreferences
        edges.removeValue(forKey: displayID)
        repository.update { $0.edgeMap = edges }
    }

    var transientChordModifiers: UInt? { document.transientMods }
    var transientChordKeyCode: UInt16? { document.transientKey }
    func setTransientChord(modifiers: UInt, keyCode: UInt16) {
        repository.update { $0.transientMods = AppShortcutPolicy.normalizedModifiers(modifiers); $0.transientKey = keyCode }
    }
    func clearTransientChord() { repository.update { $0.transientMods = nil; $0.transientKey = nil } }
    func setChord(bundleID: String, modifiers: UInt, keyCode: UInt16) {
        repository.update { $0.apps[bundleID]?.chord = AppChord(mods: AppShortcutPolicy.normalizedModifiers(modifiers), key: keyCode) }
    }
    func clearChord(bundleID: String, matching chord: AppChord, expectedEnabled: Bool) {
        guard let app = appProfiles[bundleID], app.chord == chord, app.stashOn == expectedEnabled else { return }
        repository.update { $0.apps[bundleID]?.chord = nil }
    }
    func chordScope(for bundleID: String) -> AppShortcutWindowScope { AppShortcutPolicy.resolvedScope(appProfiles[bundleID]?.chordScope) }
    func setShortcutWindowScope(_ scope: AppShortcutWindowScope, bundleID: String) {
        repository.update { $0.apps[bundleID]?.chordScope = scope }
    }
    func allStashedDockAction(for bundleID: String) -> AllStashedDockAction {
        StashActivationPolicy.resolvedDockAction(appProfiles[bundleID]?.allStashedDock.flatMap(AllStashedDockAction.init(rawValue:)))
    }
    func setAllStashedDockAction(_ action: AllStashedDockAction, bundleID: String) {
        repository.update { $0.apps[bundleID, default: AppStashProfile(stashOn: false)].allStashedDock = action.rawValue }
    }
    var loginItem: LaunchAtLoginSync.Registration { login.loginItem }
    var loginItemChange: LoginItemAdapter.LoginItemChange { login.loginItemChange }
    func updateLaunchAtLogin(_ enable: Bool) { login.updateLaunchAtLogin(enable) }
    func refreshLaunchAtLogin() { login.refreshLaunchAtLogin() }
}
