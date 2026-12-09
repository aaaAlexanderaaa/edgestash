import AppKit
import EdgeStashLogic
import SwiftUI

struct AppIdentityIcon: View {
    let app: AppEntry
    var body: some View {
        Group {
            if let icon = app.icon { Image(nsImage: icon).resizable() }
            else { Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary) }
        }
        .accessibilityHidden(true)
    }
}

/// Stable detail editor; switching enablement never reorders the app list.
struct StashAppRow: View {
    let app: AppEntry
    @ObservedObject var preferences: Preferences
    @Binding var isEnabled: Bool
    let accessState: AccessibilityGrant.State
    let showAccess: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsBehavior = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AppIdentityIcon(app: app).frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(app.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    Text(app.id).font(SettingsTheme.TypeRole.mono).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Toggle(L10n.text("apps.enable"), isOn: $isEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .fixedSize()
                    .accessibilityLabel(String(format: L10n.text("apps.enableFor"), app.name))
            }
            if isEnabled {
                switch accessState {
                case .controlling:
                    Text(stashHint)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .granted:
                    Text(L10n.text("apps.awaitingControl")).font(.caption).foregroundStyle(.secondary)
                case .permissionRequired:
                    Button(L10n.text("apps.setUpAccess"), action: showAccess)
                        .buttonStyle(.link)
                }
            }
            StashAppearanceEditor(app: app, preferences: preferences)
            SettingsCard {
                DisclosureGroup(isExpanded: $showsBehavior) {
                    behaviorFields.padding(.top, 12)
                } label: {
                    Text(L10n.text("apps.behaviorDetails")).font(.subheadline.weight(.medium))
                }
            }
        }
        .padding(.bottom, 2)
    }

    private var stashHint: String {
        guard app.isRunning else { return String(format: L10n.text("apps.openToStash"), app.name) }
        let side = preferences.snapPreference(for: app.id)
        if side != "both", !canUseSnapChoice(side, dockSide: preferences.resolvedDockSide()) {
            return L10n.text("apps.dockBlocksStash")
        }
        return L10n.text("apps.tryStash")
    }

    private var behaviorFields: some View {
        let side = preferences.snapPreference(for: app.id)
        let dockSide = preferences.resolvedDockSide()
        let action = preferences.allStashedDockAction(for: app.id)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L10n.text("apps.stashEdges")).font(.subheadline)
                Spacer(minLength: 8)
                FieldMenu(title: snapSideLabel(side), minWidth: snapFieldWidth,
                          leadingImage: edgeGlyphImage(side: side, colorScheme: colorScheme),
                          alignment: .trailing,
                          choices: snapSideChoices.map { key in
                    let available = canUseSnapChoice(key, dockSide: dockSide)
                    return MenuChoice(title: snapSideLabel(key),
                               image: edgeGlyphImage(side: key, colorScheme: colorScheme, enabled: available),
                               isSelected: key == side, isEnabled: available) {
                        preferences.applySnapSide(bundleID: app.id, snapSide: key)
                    }
                })
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.appsAllStashedDock).font(.subheadline)
                FieldMenu(title: allStashedDockLabel(action), minWidth: allStashedDockFieldWidth,
                          choices: AllStashedDockAction.allCases.map { choice in
                    MenuChoice(title: allStashedDockLabel(choice), isSelected: choice == action) {
                        preferences.setAllStashedDockAction(choice, bundleID: app.id)
                    }
                })
            }
            if let note = dockConflictNote(for: side, dockSide: dockSide) {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
