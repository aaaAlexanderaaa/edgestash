import Combine
import EdgeStashLogic
import Foundation

/// Runtime copy catalog backed by standard `.lproj/Localizable.strings` bundles.
///
/// Copy is addressed by stable dotted identifiers rather than by product strings.
/// The active language follows macOS preferred languages by default (`system`)
/// and can be switched live through `setPreference(_:)`.
final class L10n: ObservableObject {
    static let shared = L10n()

    private let lock = NSLock()
    private var preference: AppLanguage = .system
    private var preferredLanguagesOverride: [String]?
    private var resourceBundle: Bundle = .main
    private var bundleCache: [String: Bundle] = [:]
    private(set) var revision: UInt64 = 0

    private init() {}

    var currentPreference: AppLanguage {
        lock.lock()
        defer { lock.unlock() }
        return preference
    }

    var resolvedCode: String {
        lock.lock()
        defer { lock.unlock() }
        return resolvedCodeLocked()
    }

    var locale: Locale {
        Locale(identifier: resolvedCode)
    }

    func setPreference(_ next: AppLanguage) {
        lock.lock()
        let changed = preference != next
        if changed {
            preference = next
            revision &+= 1
        }
        lock.unlock()
        if changed { notifyChange() }
    }

    func configureForTesting(
        preference: AppLanguage = .system,
        preferredLanguages: [String]? = nil,
        resourceBundle: Bundle = .main
    ) {
        lock.lock()
        self.preference = preference
        self.preferredLanguagesOverride = preferredLanguages
        self.resourceBundle = resourceBundle
        self.bundleCache.removeAll()
        self.revision &+= 1
        lock.unlock()
        notifyChange()
    }

    private func notifyChange() {
        if Thread.isMainThread {
            objectWillChange.send()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
            }
        }
    }

    private func resolvedCodeLocked() -> String {
        LocalizationPolicy.resolvedCode(
            preference: preference,
            preferredLanguages: preferredLanguagesOverride ?? Locale.preferredLanguages
        )
    }

    private func bundleLocked(for code: String) -> Bundle? {
        if let cached = bundleCache[code] { return cached }
        guard let path = resourceBundle.path(forResource: code, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return nil }
        bundleCache[code] = bundle
        return bundle
    }

    private func lookup(_ id: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        let code = resolvedCodeLocked()
        let missing = "\u{0000}"
        if let bundle = bundleLocked(for: code) {
            let value = bundle.localizedString(forKey: id, value: missing, table: "Localizable")
            if value != missing { return value }
        }
        if code != "en", let english = bundleLocked(for: "en") {
            let value = english.localizedString(forKey: id, value: missing, table: "Localizable")
            if value != missing { return value }
        }
        return id
    }

    static func text(_ id: String) -> String {
        shared.lookup(id)
    }
}

/// Named accessors so call sites read as prose and typos fail at compile time.
extension L10n {
    static var tabApps: String { text("tab.apps") }

    static var appsAutoColorNote: String { text("apps.autoColorNote") }
    static var appsEmptyHint: String { text("apps.emptyHint") }
    static var appsSearch: String { text("apps.search") }
    static var appsSearchEmpty: String { text("apps.searchEmpty") }
    static var appsListNote: String { text("apps.listNote") }
    static var appsAvoidDock: String { text("apps.avoidDock") }
    static var appsAvoidDockNote: String { text("apps.avoidDock.note") }
    static var appsAllStashedDock: String { text("apps.allStashedDock") }
    static var appsAllStashedDockLeaveClosed: String { text("apps.allStashedDock.leaveClosed") }
    static var appsAllStashedDockOpenMostRecent: String { text("apps.allStashedDock.openMostRecent") }
    static var appsAllStashedDockOpenOnPointerDisplay: String { text("apps.allStashedDock.openOnPointerDisplay") }
    static var appsAllStashedDockOpenAll: String { text("apps.allStashedDock.openAll") }

    static var sideLeftOnly: String { text("side.leftOnly") }
    static var sideRightOnly: String { text("side.rightOnly") }
    static var sideBoth: String { text("side.both") }

    static var dockBlockedLeft: String { text("dock.blockedLeft") }
    static var dockBlockedRight: String { text("dock.blockedRight") }
    static var dockSideLeft: String { text("dock.sideLeft") }
    static var dockSideRight: String { text("dock.sideRight") }
    static var dockSideBottom: String { text("dock.sideBottom") }
    static var dockUnknown: String { text("dock.unknown") }
    static var dockAutoLabel: String { text("dock.autoLabel") }
    static func dockAutoDetected(_ side: String) -> String {
        String(format: text("dock.autoDetected"), side)
    }
    static var dockAtLeft: String { text("dock.atLeft") }
    static var dockAtRight: String { text("dock.atRight") }
    static var dockAtBottom: String { text("dock.atBottom") }

    static var behaviorRevealDelay: String { text("behavior.revealDelay") }
    static var behaviorRevealDelayNote: String { text("behavior.revealDelay.note") }
    static var behaviorBufferX: String { text("behavior.bufferX") }
    static var behaviorBufferXNote: String { text("behavior.bufferX.note") }
    static var behaviorBufferY: String { text("behavior.bufferY") }
    static var behaviorBufferYNote: String { text("behavior.bufferY.note") }
    static var behaviorShortcutsEmpty: String { text("behavior.shortcutsEmpty") }
    static var hoverReset: String { text("hover.reset") }
    static func hoverResetLabel(_ title: String) -> String {
        String(format: text("hover.resetFor"), title)
    }
    static var hoverInstant: String { text("hover.instant") }
    static var hoverPreviewTitle: String { text("hover.previewTitle") }
    static var hoverPreviewCaption: String { text("hover.previewCaption") }
    static var hoverSampleWindow: String { text("hover.sampleWindow") }

    static var displayCard: String { text("display.card") }
    static var displayIntro: String { text("display.intro") }
    static var displayNone: String { text("display.none") }
    static var displaySharedNote: String { text("display.sharedNote") }
    static var displaySharedUnavailable: String { text("display.sharedUnavailable") }
    static var displaySharedHowTo: String { text("display.sharedHowTo") }
    static var displayOpenDockPane: String { text("display.openDockPane") }
    static var displayPrimary: String { text("display.primary") }
    static var displaySafeDefaults: String { text("display.safeDefaults") }
    static var displayLeftEdge: String { text("display.leftEdge") }
    static var displayRightEdge: String { text("display.rightEdge") }
    static var displayOuterEdge: String { text("display.outerEdge") }
    static var displayPartialShared: String { text("display.partialShared") }
    static var displayFullyShared: String { text("display.fullyShared") }
    static var displayPartialSharedUnavailable: String { text("display.partialSharedUnavailable") }
    static var displayFullySharedUnavailable: String { text("display.fullySharedUnavailable") }

    static var mapCard: String { text("map.card") }
    static var mapIntro: String { text("map.intro") }
    static var mapStateOff: String { text("map.stateOff") }
    static var mapStateOuter: String { text("map.stateOuter") }

    static var shortcutStashFront: String { text("shortcut.stashFront") }
    static var shortcutStashFrontNote: String { text("shortcut.stashFront.note") }
    static var shortcutScopeAll: String { text("shortcut.scopeAll") }
    static var shortcutScopeAllNote: String { text("shortcut.scopeAll.note") }
    static func shortcutTaken(_ owner: String) -> String {
        String(format: text("shortcut.taken"), owner)
    }
    static func shortcutSystemClash(_ note: String) -> String {
        String(format: text("shortcut.systemClash"), note)
    }

    static var systemLaunchAtLogin: String { text("system.launchAtLogin") }
    static var systemMenuBarIcon: String { text("system.menuBarIcon") }
    static var systemMenuBarIconNote: String { text("system.menuBarIcon.note") }
    static var systemAx: String { text("system.ax") }
    static var systemGranted: String { text("system.granted") }
    static var systemGrant: String { text("system.grant") }
    static var systemAccessNote: String { text("system.access.note") }

    static var systemEffects: String { text("system.effects") }
    static var systemEffectsNote: String { text("system.effects.note") }
    static var systemMergedStrip: String { text("system.merged") }
    static var systemMergedStripNote: String { text("system.merged.note") }

    static var alertRescueTitle: String { text("alert.rescue.title") }
    static var alertRescueBody: String { text("alert.rescue.body") }
    static var alertRescueOpenSettings: String { text("alert.rescue.openSettings") }
    static var alertRescueLater: String { text("alert.rescue.later") }
    static var menuSettings: String { text("menu.settings") }
    static var menuQuit: String { text("menu.quit") }

    static var seamLimitationTitle: String { text("seam.limitation.title") }
    static var seamFullscreenDisabled: String { text("seam.fullscreenDisabled") }
    static var seamRevealFailed: String { text("seam.revealFailed") }

    static var pinRelease: String { text("pin.release") }
    static var pinPlace: String { text("pin.place") }

    static var aboutOfflineLine: String { text("about.offlineLine") }
    static var aboutCardPrivacy: String { text("about.cardPrivacy") }
    static var aboutPrivacyBody: String { text("about.privacy.body") }
    static var aboutPrivacyAx: String { text("about.privacy.ax") }

    static var tintCustom: String { text("tint.custom") }

    static var chordUndo: String { text("chord.undo") }
    static var chordRedo: String { text("chord.redo") }
    static var chordCut: String { text("chord.cut") }
    static var chordCopy: String { text("chord.copy") }
    static var chordPaste: String { text("chord.paste") }
    static var chordSelectAll: String { text("chord.selectAll") }
    static var chordFind: String { text("chord.find") }
    static var chordClose: String { text("chord.close") }
    static var chordMinimize: String { text("chord.minimize") }
    static var chordHide: String { text("chord.hide") }
    static var chordQuit: String { text("chord.quit") }
    static var chordSwitchApp: String { text("chord.switchApp") }
    static var chordSwitchWindow: String { text("chord.switchWindow") }
    static var chordSpotlight: String { text("chord.spotlight") }
    static var chordScreenshotFull: String { text("chord.screenshotFull") }
    static var chordScreenshotArea: String { text("chord.screenshotArea") }
    static var chordScreenshotPanel: String { text("chord.screenshotPanel") }
    static var chordForceQuit: String { text("chord.forceQuit") }
}
