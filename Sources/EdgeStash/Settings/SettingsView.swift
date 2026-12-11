import SwiftUI

struct SettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.featureHost) private var featureHost
    @StateObject private var appCatalog = AppCatalog()
    @ObservedObject private var localization = L10n.shared
    @State private var selectedTab: SettingsTab
    let access: AccessibilityGrant

    init(initialTab: SettingsTab, access: AccessibilityGrant) {
        self.access = access
        _selectedTab = State(initialValue: initialTab)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selectedTab {
        case .general:
            GeneralSettingsView(access: access, chooseApps: { selectedTab = .apps })
        case .apps:
            AppsSettingsView(appCatalog: appCatalog, access: access,
                             showAccess: { selectedTab = .general },
                             showShortcuts: { selectedTab = .shortcuts })
        case .displays:
            DisplaysSettingsView()
        case .shortcuts:
            ShortcutsSettingsView(appCatalog: appCatalog, host: featureHost)
        case .labs:
            LabsSettingsView(host: featureHost)
        case .about:
            AboutSettingsView()
        }
    }

    var body: some View {
        Group {
            HStack(spacing: 0) {
                SettingsRail(
                    tabs: SettingsTab.primary,
                    selectedTab: $selectedTab,
                    showsEmbeddedTitle: true
                )
                .frame(width: SettingsTheme.Space.railWidth)

                Divider()

                pageHost
            }
            .id(localization.revision)
            .environment(\.locale, localization.locale)
        }
        .frame(minHeight: 580, idealHeight: 640)
        .onAppear {
            HaloController.shared.settingsTabChanged(selectedTab)
        }
        .onChange(of: selectedTab) { tab in
            if tab != .shortcuts { ChordRecorder.shared.end() }
            HaloController.shared.settingsTabChanged(tab)
        }
        .onDisappear {
            HaloController.shared.settingsVisibilityChanged(isVisible: false)
            ChordRecorder.shared.end()
        }
    }

    private var pageHost: some View {
        GeometryReader { geo in
            detailContent
                .id(selectedTab)
                .transition(SettingsMotion.pageTransition(reduceMotion: reduceMotion, fromRail: true))
                .animation(SettingsMotion.reveal(reduceMotion: reduceMotion), value: selectedTab)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .environment(\.settingsPageWidth, geo.size.width)
        }
        .background(SettingsTheme.ColorToken.pageBackground(for: colorScheme).ignoresSafeArea())
    }
}
