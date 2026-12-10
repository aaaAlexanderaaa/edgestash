import SwiftUI

@MainActor
struct ShortcutsSettingsView: View {
    @ObservedObject private var appCatalog: AppCatalog
    @StateObject private var model: ShortcutsSettingsModel
    @State private var showsSaved = false

    init(appCatalog: AppCatalog, host: FeatureHost?) {
        self.appCatalog = appCatalog
        _model = StateObject(wrappedValue: ShortcutsSettingsModel(settings: host?.settings ?? .shared, host: host))
    }

    var body: some View {
        let apps = appCatalog.shortcutApps
        let doc = model.document
        let enabled = apps.filter { doc.admitsAppShortcut($0.id) }
        let saved = apps.filter { !doc.admitsAppShortcut($0.id) && doc.apps[$0.id]?.chord != nil }
        let labs = model.labShortcuts

        return SettingsPageScaffold(tab: .shortcuts) {
            SettingsCard(L10n.text("shortcuts.global")) {
                GlobalChordRow(title: L10n.shortcutStashFront, note: L10n.shortcutStashFrontNote,
                               symbol: "macwindow", targetID: transientChordTarget,
                               modifiers: doc.transientMods, keyCode: doc.transientKey,
                               model: model, apps: apps, update: model.setTransient)
                Divider()
                GlobalChordRow(title: L10n.text("menu.expandAll"), note: L10n.text("shortcuts.expandAll.note"),
                               symbol: "rectangle.on.rectangle", targetID: expandAllChordTarget,
                               modifiers: doc.expandAllChord?.mods, keyCode: doc.expandAllChord?.key,
                               model: model, apps: apps, update: model.setExpandAll)
            }
            if !labs.isEmpty {
                SettingsCard(L10n.text("shortcuts.labs")) {
                    ForEach(labs, id: \.id) { entry in
                        HStack {
                            Text(L10n.text(entry.titleKey))
                            Spacer()
                            Text(entry.chords.map {
                                SystemChordCatalog.glyphs(for: $0.mods) + KeyGlyphs.label(for: $0.key)
                            }.joined(separator: "  ·  ")).monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            SettingsCard(L10n.text("shortcuts.apps")) {
                if enabled.isEmpty {
                    SettingsEmptyState(symbol: "keyboard", message: L10n.behaviorShortcutsEmpty)
                }
                ForEach(enabled) { app in
                    AppChordRow(app: app, model: model, appInfos: apps)
                }
                if !saved.isEmpty {
                    DisclosureGroup(isExpanded: $showsSaved) {
                        ForEach(saved) { app in
                            AppChordRow(app: app, model: model, appInfos: apps)
                        }
                    } label: {
                        Text(L10n.text("shortcut.appsOff")).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}
