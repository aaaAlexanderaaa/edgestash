import ServiceManagement
import SwiftUI

struct SystemSettingsView: View {
    @ObservedObject var recorder = PerformanceRecordingController.shared
    @ObservedObject var preferences: Preferences
    @ObservedObject var access: AccessibilityGrant
    let chooseApps: () -> Void

    var body: some View {
        SettingsPageScaffold(tab: .system) {
            SettingsCard(L10n.systemCardAccess) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(L10n.systemAx)
                        Spacer()
                        if access.state != .permissionRequired {
                            Text(L10n.systemGranted)
                                .foregroundStyle(.green)
                        } else {
                            Button(L10n.systemGrant) {
                                if !access.refresh(prompt: true) { AccessibilityGrant.openSystemSettings() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    if access.state == .permissionRequired {
                        Text(L10n.systemAccessNote)
                            .font(SettingsTheme.TypeRole.job)
                            .foregroundStyle(.secondary)
                    } else if !preferences.appProfiles.values.contains(where: \.stashOn) {
                        Button(L10n.text("system.chooseApps")) {
                            if access.refresh() { chooseApps() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            SettingsCard(L10n.systemCardGeneral) {
                VStack(alignment: .leading, spacing: 14) {
                    if preferences.persistenceFailed {
                        Text(L10n.text("system.persistenceFailure"))
                            .font(.callout)
                            .foregroundStyle(.red)
                            .accessibilityAddTraits(.isStaticText)
                    }
                    loginItemControl

                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(L10n.systemMenuBarIcon, isOn: $preferences.menuBarItemVisible)
                            .toggleStyle(.switch)
                        if !preferences.menuBarItemVisible {
                            Text(L10n.systemMenuBarIconNote)
                                .font(SettingsTheme.TypeRole.job)
                                .foregroundStyle(SettingsTheme.ColorToken.rail)
                        }
                    }
                    if Bundle.main.object(forInfoDictionaryKey: "EdgeStashRuntimeDiagnostics") as? Bool == true
                        || preferences.diagnosticsRecorderEnabled {
                        Toggle(L10n.text("performance.title"), isOn: $preferences.diagnosticsRecorderEnabled)
                            .controlSize(.small)
                    }
                    if recorder.phase.showsControls(optedIn: preferences.diagnosticsRecorderEnabled) {
                        recordingControls
                    }
                }
            }
        }
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("performance.detail"))
                .font(SettingsTheme.TypeRole.job)
                .foregroundStyle(.secondary)
            HStack {
                if recorder.phase == .recording {
                    Button(recorder.primaryTitle, action: recorder.stopAndSave)
                } else {
                    Button(recorder.primaryTitle, action: recorder.start).disabled(!recorder.primaryEnabled)
                }
                if recorder.phase == .idle, recorder.latest != nil {
                    Button(L10n.text("performance.saveLast"), action: recorder.saveLast)
                }
            }
            .controlSize(.small)
        }
        .onAppear { recorder.refresh() }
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
            case .updating:
                loginItemNote("system.loginItemUpdating")
            case .failed:
                loginItemNote("system.loginItemFailed", showSettings: true)
            case .idle:
                if preferences.loginItem == .requiresApproval {
                    loginItemNote("system.loginItemApproval", showSettings: true)
                }
            }
        }
    }

    @ViewBuilder
    private func loginItemNote(_ key: String, showSettings: Bool = false) -> some View {
        Text(L10n.text(key))
            .font(SettingsTheme.TypeRole.job)
            .foregroundStyle(.secondary)
        if #available(macOS 13.0, *), showSettings {
            Button(L10n.text("system.openLoginItems")) { SMAppService.openSystemSettingsLoginItems() }
                .buttonStyle(.link)
        }
    }
}
