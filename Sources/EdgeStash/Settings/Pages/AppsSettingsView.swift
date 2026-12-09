import EdgeStashLogic
import SwiftUI

struct AppsPage: View {
    @ObservedObject var appCatalog: AppCatalog
    @ObservedObject var preferences: Preferences
    @ObservedObject var access: AccessibilityGrant
    let showAccess: () -> Void
    @Environment(\.settingsPageWidth) private var pageWidth
    @State private var searchText = ""
    @State private var selectedBundleID: String?
    @State private var showsSharedSettings = false

    private var visibleApps: [AppEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return appCatalog.apps }
        return appCatalog.apps.filter {
            $0.name.localizedStandardContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    private func enablement(for app: AppEntry) -> Binding<Bool> {
        Binding(get: { preferences.stashActive(bundleID: app.id) }, set: { enabled in
            selectedBundleID = app.id
            preferences.applyAppStash(bundleID: app.id, stashOn: enabled, tint: preferences.tintKey(for: app.id))
        })
    }

    var body: some View {
        let matches = visibleApps
        let selected = matches.first { $0.id == selectedBundleID } ?? matches.first
        return VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(tab: .apps)
            DisclosureGroup(isExpanded: $showsSharedSettings) {
                SharedAppSettingsCard(preferences: preferences)
                    .padding(.top, 8)
            } label: {
                Text(L10n.appsSharedSettings).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, SettingsTheme.Space.page)
            .padding(.bottom, 16)

            HStack(alignment: .top, spacing: 16) {
                applicationList(matches, selectedID: selected?.id)
                    .frame(width: pageWidth < 620 ? 150 : 178)
                ScrollView {
                    if let app = selected {
                        StashAppRow(app: app, preferences: preferences, isEnabled: enablement(for: app),
                                    accessState: access.state, showAccess: showAccess)
                            .id(app.id)
                    } else if appCatalog.apps.isEmpty {
                        SettingsEmptyState(symbol: "macwindow", message: L10n.appsEmptyHint)
                    } else {
                        SettingsEmptyState(symbol: "magnifyingglass", message: L10n.appsSearchEmpty)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, SettingsTheme.Space.page)
            .padding(.bottom, SettingsTheme.Space.page)
        }
        .onAppear {
            if selectedBundleID == nil { selectedBundleID = selected?.id }
        }
        .onChange(of: appCatalog.apps.map(\.id)) { ids in
            if !ids.contains(where: { $0 == selectedBundleID }) { selectedBundleID = ids.first }
        }
    }

    private func applicationList(_ matches: [AppEntry], selectedID: String?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.appsSearch, text: $searchText).textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(L10n.text("apps.clearSearch"))
                        .help(L10n.text("apps.clearSearch"))
                }
            }
            .font(.subheadline)
            .padding(8)
            .background(Color.primary.opacity(0.045))
            .clipShape(RoundedRectangle(cornerRadius: 7))

            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(matches) { app in
                        HStack(spacing: 2) {
                            TickBox(isOn: enablement(for: app))
                                .accessibilityLabel(String(format: L10n.text("apps.enableFor"), app.name))
                            Button { selectedBundleID = app.id } label: {
                                HStack(spacing: 7) {
                                    AppIdentityIcon(app: app).frame(width: 22, height: 22)
                                    Text(app.name).font(.subheadline).lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selectedID == app.id ? .isSelected : [])
                        }
                        .padding(.horizontal, 5)
                        .background(selectedID == app.id ? Color.accentColor.opacity(0.12) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            Text(L10n.appsListNote)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

private struct SharedAppSettingsCard: View {
    @ObservedObject var preferences: Preferences

    var body: some View {
        let sides = Set(preferences.appProfiles.values.lazy.filter(\.stashOn).map { Preferences.normalizeSnapSide($0.sides) })
        let commonSide = sides.count == 1 ? sides.first : nil
        let sideTitle = commonSide.map(snapSideLabel) ?? L10n.text(sides.isEmpty ? "apps.noEnabledApps" : "apps.edgesMixed")
        let dockSide = preferences.resolvedDockSide()
        let probedDockSide = Preferences.detectedDockSide()

        SettingsCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.appsBulkSides).font(.headline)
                        Text(L10n.appsBulkSidesScope)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    FieldMenu(
                        title: sideTitle,
                        minWidth: defaultsFieldWidth,
                        leadingImage: commonSide.map { edgeGlyphImage(side: $0, colorScheme: colorScheme) },
                        alignment: .trailing,
                        choices: snapSideChoices.map { key in
                            let usable = canUseSnapChoice(key, dockSide: dockSide)
                            return MenuChoice(
                                title: snapSideLabel(key),
                                image: edgeGlyphImage(side: key, colorScheme: colorScheme, enabled: usable),
                                isSelected: commonSide == key,
                                isEnabled: usable
                            ) {
                                preferences.setSnapSideForEnabledApps(key)
                            }
                        }
                    )
                    .disabled(sides.isEmpty)
                }

                if let commonSide, let note = dockConflictNote(for: commonSide, dockSide: dockSide) {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(SettingsTheme.ColorToken.rail)
                }

                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.appsAvoidDock)
                            .font(.headline)
                        Text(L10n.appsAvoidDockNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    FieldMenu(
                        title: dockModeTitle(
                            preferences.dockClearance,
                            usedSide: preferences.dockClearance == .automatic ? probedDockSide : nil
                        ),
                        minWidth: defaultsFieldWidth,
                        alignment: .trailing,
                        choices: DockClearanceMode.allCases.map { mode in
                            MenuChoice(
                                title: dockModeOptionRow(mode, probedSide: probedDockSide),
                                isSelected: preferences.dockClearance == mode
                            ) {
                                preferences.setDockClearance(mode)
                            }
                        }
                    )
                }
            }
        }
    }

    @Environment(\.colorScheme) private var colorScheme

}
