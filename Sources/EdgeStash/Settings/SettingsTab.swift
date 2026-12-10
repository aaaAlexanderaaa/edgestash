import SwiftUI

enum SettingsTab: String, CaseIterable {
    case general, apps, displays, shortcuts, labs, about

    static let primary: [Self] = [.general, .apps, .displays, .shortcuts, .labs]
    var supportsEdgeHaloPreview: Bool { self == .displays }

    var iconName: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .apps: return "square.grid.2x2"
        case .displays: return "display.2"
        case .shortcuts: return "command"
        case .labs: return "testtube.2"
        case .about: return "info.circle"
        }
    }

    var displayName: String { L10n.text("tab.\(rawValue)") }
    var jobLine: String { L10n.text("tab.\(rawValue).summary") }
}
