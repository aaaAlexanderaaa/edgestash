import EdgeStashLogic
import SwiftUI

struct AppsSettingsView: View {
    @ObservedObject var appCatalog: AppCatalog
    @ObservedObject var access: AccessibilityGrant
    let showAccess: () -> Void
    let showShortcuts: () -> Void
    @StateObject private var model = AppsSettingsModel()
    @Environment(\.settingsPageWidth) private var pageWidth
    @State private var search = ""
    @State private var selectedID: String?

    private func membership(for app: AppEntry) -> Binding<Bool> {
        let scope = model.scope
        return Binding(get: { model.isListed(app.id) }, set: { listed in
            guard model.scope == scope else { return }
            selectedID = app.id
            model.setListed(listed, for: app.id)
        })
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = model.entries(in: appCatalog.apps).filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
        let selected = matches.first { $0.id == selectedID } ?? matches.first
        VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(tab: .apps)
            HStack(alignment: .top, spacing: 14) {
                applicationList(matches, selected: selected?.id)
                    .frame(width: pageWidth < 620 ? 148 : 180)
                Divider()
                ScrollView {
                    if let app = selected {
                        StashAppRow(app: app, model: model, isListed: membership(for: app),
                                    accessState: access.state, showAccess: showAccess, showShortcuts: showShortcuts)
                            .id(app.id)
                    } else {
                        SettingsEmptyState(symbol: query.isEmpty ? "macwindow" : "magnifyingglass",
                                           message: query.isEmpty ? L10n.appsEmptyHint : L10n.appsSearchEmpty)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, SettingsTheme.Space.page)
            .padding(.bottom, SettingsTheme.Space.page)
        }
    }

    private func applicationList(_ matches: [AppEntry], selected: String?) -> some View {
        let exclusions = model.scope == .allAppsExceptExcluded
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text(exclusions ? "apps.exclusions" : "apps.selected")).font(.headline)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(L10n.appsSearch, text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).accessibilityLabel(L10n.text("apps.clearSearch"))
                }
            }
            .font(.subheadline).padding(8)
            .background(Color.primary.opacity(0.045)).clipShape(RoundedRectangle(cornerRadius: 7))
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(matches) { app in
                        HStack(spacing: 3) {
                            TickBox(isOn: membership(for: app))
                                .accessibilityLabel(String(format: L10n.text(exclusions ? "apps.excludeFor" : "apps.enableFor"), app.name))
                            Button { selectedID = app.id } label: {
                                HStack(spacing: 7) {
                                    AppIdentityIcon(app: app).frame(width: 20, height: 20)
                                    Text(app.name).font(.subheadline).lineLimit(1)
                                    Spacer(minLength: 0)
                                }.padding(.vertical, 8).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == app.id ? .isSelected : [])
                        }.padding(.horizontal, 4)
                        .background(selected == app.id ? Color.accentColor.opacity(0.12) : .clear)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
            Text(exclusions ? L10n.text("apps.exclusionNote") : L10n.appsListNote)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
