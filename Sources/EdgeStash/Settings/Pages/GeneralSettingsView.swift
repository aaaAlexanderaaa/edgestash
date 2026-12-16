import EdgeStashLogic
import ServiceManagement
import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var access: AccessibilityGrant
    @StateObject private var model: GeneralSettingsModel
    private let chooseApps: (() -> Void)?
    @Environment(\.settingsPageWidth) private var pageWidth

    init(access: AccessibilityGrant, chooseApps: (() -> Void)? = nil) {
        self.access = access
        self.chooseApps = chooseApps
        _model = StateObject(wrappedValue: GeneralSettingsModel())
    }

    var body: some View {
        SettingsPageScaffold(tab: .general) {
            if access.state == .permissionRequired {
                SettingsCard(L10n.systemAx) {
                    Text(L10n.systemAccessNote)
                        .font(.callout).foregroundStyle(.secondary)
                    Button(L10n.systemGrant) {
                        if !access.refresh(prompt: true) { AccessibilityGrant.openSystemSettings() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            SettingsCard(L10n.text("general.capture")) {
                Picker(L10n.text("general.capture"), selection: $model.captureScope) {
                    Text(L10n.text("general.selected")).tag(CaptureScope.selectedApps)
                    Text(L10n.text("general.excluded")).tag(CaptureScope.allAppsExceptExcluded)
                }
                .pickerStyle(.segmented).labelsHidden()
                Text(model.captureScope == .selectedApps ? L10n.text("general.selectedNote") : L10n.text("general.excludedNote"))
                    .font(.callout).foregroundStyle(.secondary)
                if model.captureScope == .selectedApps, !model.hasSelectedApps, let chooseApps {
                    Button(L10n.text("system.chooseApps"), action: chooseApps).buttonStyle(.link)
                }
            }
            SettingsCard(L10n.text("general.defaults")) {
                StashAppearanceEditor(title: L10n.text("general.defaults"), material: model.setting(\.material),
                                      tint: model.setting(\.tint), motion: model.setting(\.motion))
                Divider()
                Picker(L10n.text("apps.stashEdges"), selection: model.setting(\.sides)) {
                    ForEach(snapSideChoices, id: \.self) { side in Text(snapSideLabel(side)).tag(side) }
                }
                Picker(L10n.text("general.hover"), selection: model.setting(\.hoverMode)) {
                    Text(L10n.text("general.roster")).tag(HoverMode.rosterFirst)
                    Text(L10n.text("general.expand")).tag(HoverMode.directExpand)
                }
                DelayTuningRow(title: L10n.behaviorRevealDelay, value: model.setting(\.revealDelayMS),
                               description: L10n.behaviorRevealDelayNote)
                if SettingsSurfacePolicy.stackHoverPreview(pageWidth: pageWidth) {
                    bufferSliders
                    bufferPreview
                } else {
                    HStack(alignment: .center, spacing: 18) {
                        bufferSliders
                        bufferPreview.frame(maxWidth: 220)
                    }
                }
                Divider()
                Toggle(L10n.systemEffects, isOn: model.setting(\.decoratesSlides)).toggleStyle(.switch)
                    .help(L10n.systemEffectsNote)
                Toggle(L10n.systemMergedStrip, isOn: model.setting(\.mergesStrips)).toggleStyle(.switch)
                    .help(L10n.systemMergedStripNote)
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(L10n.text("general.fallbackMinimizeClamped"),
                           isOn: model.setting(\.fallbackToMinimizeWhenClamped))
                        .toggleStyle(.switch)
                        .disabled(!DisplaySpaceTransport.shared.isAvailable)
                    Text(DisplaySpaceTransport.shared.isAvailable
                         ? L10n.text("general.fallbackMinimizeClampedNote")
                         : L10n.text("general.fallbackMinimizeClampedUnavailable"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            GeneralSystemCard(hasAccess: access.state != .permissionRequired)
        }
    }

    private var bufferPreview: some View {
        BufferPreview(xTol: model.defaults.gateSpanX, yTol: model.defaults.gateSpanY)
    }

    private var bufferSliders: some View {
        VStack(alignment: .leading, spacing: 16) {
            GateTuningRow(title: L10n.behaviorBufferX, value: model.setting(\.gateSpanX),
                          description: L10n.behaviorBufferXNote, range: 0...Preferences.maxGateSpanX,
                          step: 20, resetValue: Preferences.defaultGateSpanX)
            GateTuningRow(title: L10n.behaviorBufferY, value: model.setting(\.gateSpanY),
                          description: L10n.behaviorBufferYNote, range: 0...Preferences.maxGateSpanY,
                          step: 20, resetValue: Preferences.defaultGateSpanY)
        }
    }
}

private struct GeneralSystemCard: View {
    let hasAccess: Bool
    @ObservedObject private var preferences = Preferences.shared

    var body: some View {
        SettingsCard(L10n.text("general.system")) {
            if hasAccess {
                HStack {
                    Text(L10n.systemAx)
                    Spacer()
                    Label(L10n.systemGranted, systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.green)
                }
                Divider()
            }
            loginItemControl
            Toggle(L10n.systemMenuBarIcon, isOn: $preferences.menuBarItemVisible)
                .toggleStyle(.switch)
            if !preferences.menuBarItemVisible {
                Text(L10n.systemMenuBarIconNote).font(.caption).foregroundStyle(.secondary)
            }
            Picker(L10n.text("system.language"), selection: $preferences.appLanguage) {
                Text(L10n.text("system.language.system")).tag(AppLanguage.system)
                Text(L10n.text("system.language.en")).tag(AppLanguage.en)
                Text(L10n.text("system.language.zhHans")).tag(AppLanguage.zhHans)
            }
            Picker(L10n.appsAvoidDock, selection: Binding(get: { preferences.dockClearance },
                    set: preferences.setDockClearance)) {
                ForEach(DockClearanceMode.allCases, id: \.self) { mode in
                    Text(dockModeOptionRow(mode, probedSide: Preferences.detectedDockSide())).tag(mode)
                }
            }
            .help(L10n.appsAvoidDockNote)
            if preferences.persistenceFailed {
                Text(L10n.text("system.persistenceFailure"))
                    .font(.callout).foregroundStyle(.red)
                    .accessibilityAddTraits(.isStaticText)
            }
        }
    }

    private var loginItemControl: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(L10n.systemLaunchAtLogin, isOn: Binding(
                get: { preferences.loginItem.isRegistered },
                set: preferences.updateLaunchAtLogin
            ))
            .toggleStyle(.switch)
            .disabled(preferences.loginItemChange == .updating)
            switch preferences.loginItemChange {
            case .updating: loginItemNote("system.loginItemUpdating")
            case .failed: loginItemNote("system.loginItemFailed", showSettings: true)
            case .idle:
                if preferences.loginItem == .requiresApproval {
                    loginItemNote("system.loginItemApproval", showSettings: true)
                }
            }
        }
    }

    @ViewBuilder
    private func loginItemNote(_ key: String, showSettings: Bool = false) -> some View {
        Text(L10n.text(key)).font(.caption).foregroundStyle(.secondary)
        if #available(macOS 13.0, *), showSettings {
            Button(L10n.text("system.openLoginItems")) { SMAppService.openSystemSettingsLoginItems() }
                .buttonStyle(.link)
        }
    }
}
