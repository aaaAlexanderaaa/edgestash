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

struct StashAppRow: View {
    let app: AppEntry
    @ObservedObject var model: AppsSettingsModel
    @Binding var isListed: Bool
    let accessState: AccessibilityGrant.State
    let showAccess: () -> Void
    let showShortcuts: () -> Void
    @State private var showsBehavior = false

    private var exclusions: Bool { model.scope == .allAppsExceptExcluded }
    private var captureEnabled: Bool { exclusions ? !isListed : isListed }
    private var inheritsAppearance: Binding<Bool> {
        Binding(get: { model.usesGlobalAppearance(for: app.id) },
                set: { model.setUsesGlobalAppearance($0, for: app.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 9) {
                AppIdentityIcon(app: app).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.name).font(.headline).lineLimit(1)
                    Text(app.id).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            Toggle(L10n.text(exclusions ? "apps.exclude" : "apps.enable"), isOn: $isListed)
                .toggleStyle(.switch).controlSize(.small)
            if captureEnabled && accessState == .permissionRequired {
                Button(L10n.text("apps.setUpAccess"), action: showAccess).buttonStyle(.link)
            } else {
                Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            SettingsCard {
                Toggle(L10n.text("apps.useGlobalAppearance"), isOn: inheritsAppearance)
                    .toggleStyle(.switch).controlSize(.small)
                if !inheritsAppearance.wrappedValue {
                    Divider()
                    StashAppearanceEditor(title: app.name,
                        material: Binding(get: { model.material(for: app.id) }, set: { model.setAppearance(for: app.id, material: $0) }),
                        tint: Binding(get: { model.tint(for: app.id) }, set: { model.setAppearance(for: app.id, tint: $0) }),
                        motion: Binding(get: { model.motion(for: app.id) }, set: { model.setAppearance(for: app.id, motion: $0) }))
                }
            }
            SettingsCard {
                DisclosureGroup(isExpanded: $showsBehavior) {
                    behaviorFields.padding(.top, 10)
                } label: {
                    Text(L10n.text("apps.behaviorDetails")).font(.subheadline.weight(.medium))
                }
            }
        }
    }

    private var status: String {
        guard captureEnabled else { return L10n.text(exclusions ? "apps.excludedHint" : "apps.notSelected") }
        guard accessState == .controlling else { return L10n.text("apps.awaitingControl") }
        guard app.isRunning else { return String(format: L10n.text("apps.openToStash"), app.name) }
        let side = model.edges(for: app.id)
        if !canUseSnapChoice(side, dockSide: model.dockSide) { return L10n.text("apps.dockBlocksStash") }
        return L10n.text("apps.tryStash")
    }

    private var behaviorFields: some View {
        let edge = model.edgeOverride(for: app.id)
        let dock = model.dockSide
        let action = model.dockAction(for: app.id)
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.text("apps.stashEdges")).font(.subheadline)
            FieldMenu(title: edge.map(snapSideLabel) ?? L10n.text("apps.useGlobalEdges"),
                      choices: [MenuChoice(title: L10n.text("apps.useGlobalEdges"), isSelected: edge == nil) {
                          model.setEdges(nil, for: app.id)
                      }] + snapSideChoices.map { choice in
                          MenuChoice(title: snapSideLabel(choice), isSelected: edge == choice,
                                     isEnabled: canUseSnapChoice(choice, dockSide: dock)) {
                              model.setEdges(choice, for: app.id)
                          }
                      })
            if let note = dockConflictNote(for: model.edges(for: app.id), dockSide: dock) {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            Text(L10n.appsAllStashedDock).font(.subheadline)
            FieldMenu(title: allStashedDockLabel(action), choices: AllStashedDockAction.allCases.map { choice in
                MenuChoice(title: allStashedDockLabel(choice), isSelected: action == choice) {
                    model.setDockAction(choice, for: app.id)
                }
            })
            Button(L10n.text("apps.manageShortcut"), action: showShortcuts).buttonStyle(.link)
        }
    }
}
