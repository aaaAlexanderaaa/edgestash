import AppKit
import Combine
import EdgeStashLogic
import SwiftUI

struct HaloPreviewTarget: Equatable {
    let displayID: String
    let edge: DisplayEdge
}

final class HaloController: ObservableObject {
    static let shared = HaloController()

    private var window: EdgeHaloWindow?
    @Published private(set) var target: HaloPreviewTarget?
    private var settingsTabIsBehavior = false
    private var settingsWindowVisible = false

    private init() {}

    func settingsVisibilityChanged(isVisible: Bool) {
        settingsWindowVisible = isVisible
        if !isVisible { clear() }
    }

    func settingsTabChanged(_ tab: SettingsTab) {
        settingsTabIsBehavior = tab == .behavior
        if !settingsTabIsBehavior { clear() }
    }

    func select(displayID: String, edge: DisplayEdge) {
        guard canPreview else { return }
        let next = HaloPreviewTarget(displayID: displayID, edge: edge)
        if target != next { target = next }
        refreshSelection()
    }

    func clear() {
        guard target != nil else { return }
        target = nil
        window?.hide(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private var canPreview: Bool {
        !HaloPreviewPolicy.shouldForgetTarget(settingsTabIsBehavior: settingsTabIsBehavior,
                                             settingsWindowVisible: settingsWindowVisible)
    }

    func refreshSelection() {
        guard canPreview, let target else { return }
        let screens = NSScreen.screens
        let geometries = DisplayCatalog.adjacencyGeometries(screens: screens)
        guard let screen = DisplayCatalog.screen(withID: target.displayID, screens: screens),
              let geometry = geometries.first(where: { $0.id == target.displayID }) else {
            clear()
            return
        }
        let selection = DisplayEdgePolicy.resolvedSelection(
            for: geometry, in: geometries, preferences: Preferences.shared.displayEdgePreferences
        )
        let kind = DisplayArrangementPolicy.previewKind(
            at: target.edge,
            of: geometry,
            in: geometries,
            selection: selection
        )
        let frame = StashGeometryPolicy.haloBand(edge: target.edge, displayAppKit: screen.frame)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if window == nil {
            window = EdgeHaloWindow()
        }
        window?.show(kind: kind, frame: frame, reduceMotion: reduceMotion)
    }
}
