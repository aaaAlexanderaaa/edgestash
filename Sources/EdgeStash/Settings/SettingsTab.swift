import SwiftUI

enum SettingsTab: String, CaseIterable {
    case apps
    case behavior
    case system
    case labs
    case about

    var supportsEdgeHaloPreview: Bool { self == .behavior }

    var iconName: String {
        switch self {
        case .apps: return "square.grid.2x2"
        case .behavior: return "hand.draw"
        case .system: return "slider.horizontal.3"
        case .labs: return "testtube.2"
        case .about: return "book.closed"
        }
    }

    var displayName: String {
        switch self {
        case .apps: return L10n.tabApps
        case .behavior: return L10n.tabBehavior
        case .system: return L10n.tabSystem
        case .labs: return L10n.text("tab.labs")
        case .about: return L10n.tabAbout
        }
    }

    var jobLine: String {
        switch self {
        case .apps: return L10n.tabAppsSummary
        case .behavior: return L10n.tabBehaviorSummary
        case .system: return L10n.tabSystemSummary
        case .labs: return L10n.text("tab.labs.summary")
        case .about: return L10n.tabAboutSummary
        }
    }
}
