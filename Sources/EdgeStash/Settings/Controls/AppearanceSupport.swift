import SwiftUI
import EdgeStashLogic

let snapSideChoices: [String] = ["left", "right", "both"]

let defaultsFieldWidth: CGFloat = 176
let snapFieldWidth: CGFloat = 172
let allStashedDockFieldWidth: CGFloat = 196

func snapSideLabel(_ key: String) -> String {
    switch key {
    case "left":
        return L10n.sideLeftOnly
    case "right":
        return L10n.sideRightOnly
    default:
        return L10n.sideBoth
    }
}

/// This is an app-wide preference; each display's own edge switches still apply.
func canUseSnapChoice(_ side: String, dockSide: String?) -> Bool {
    DisplayEdge.allCases.contains {
        StashSessionPolicy.canCapture(edge: $0, snapSide: side, blockedDockSide: dockSide, edgeEnabled: true)
    }
}

func dockConflictNote(for side: String, dockSide: String?) -> String? {
    switch dockSide {
    case "left" where StashSessionPolicy.snapSideAllows(edge: .left, snapSide: side): return L10n.dockBlockedLeft
    case "right" where StashSessionPolicy.snapSideAllows(edge: .right, snapSide: side): return L10n.dockBlockedRight
    default: return nil
    }
}

func dockSideLabel(_ side: String?) -> String {
    switch side {
    case "left":
        return L10n.dockSideLeft
    case "right":
        return L10n.dockSideRight
    case "bottom":
        return L10n.dockSideBottom
    default:
        return L10n.dockUnknown
    }
}

/// The picker's current-value title and its option rows intentionally differ:
/// the title shows the side as it will actually be used (falling back to the
/// live probe when the mode is automatic), while the automatic row advertises
/// the probe result.
func dockModeTitle(_ mode: DockClearanceMode, usedSide: String?) -> String {
    dockModeText(mode, side: usedSide)
}

func dockModeOptionRow(_ mode: DockClearanceMode, probedSide: String?) -> String {
    dockModeText(mode, side: probedSide)
}

private func dockModeText(_ mode: DockClearanceMode, side: String?) -> String {
    switch mode {
    case .automatic:
        guard let side else { return L10n.dockAutoLabel }
        return L10n.dockAutoDetected(side)
    case .left:
        return L10n.dockAtLeft
    case .right:
        return L10n.dockAtRight
    case .bottom:
        return L10n.dockAtBottom
    }
}

func allStashedDockLabel(_ action: AllStashedDockAction) -> String {
    switch action {
    case .leaveClosed:
        return L10n.appsAllStashedDockLeaveClosed
    case .openMostRecent:
        return L10n.appsAllStashedDockOpenMostRecent
    case .openOnPointerDisplay:
        return L10n.appsAllStashedDockOpenOnPointerDisplay
    case .openAll:
        return L10n.appsAllStashedDockOpenAll
    }
}
