import AppKit
import EdgeStashLogic
import SwiftUI

/// EdgeStash's single alert presenter: the app is transient, so every alert
/// floats above the frontmost app and activates EdgeStash first.
enum EdgeAlert {
    @discardableResult
    static func run(
        style: NSAlert.Style,
        title: String,
        detail: String,
        buttons: [String]
    ) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = detail
        for title in buttons {
            alert.addButton(withTitle: title)
        }
        alert.window.level = .floating
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var contributedItems: [NSMenuItem] = []
    private weak var trackingMenu: NSMenu?
    private var statusItem: NSStatusItem?
    private var settingsWindow: NSWindow?
    private let access = AccessibilityGrant()
    private var engine: StashEngine?
    private var trustTimer: Timer?
    private var trustTimerInterval: TimeInterval = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        L10n.shared.setPreference(SettingsRepository.shared.document.appLanguage ?? .system)
        StashDiagnostics.start()
        NSApp.setActivationPolicy(.accessory)
        installTextEditingChords()
        updateStatusBarVisibility()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMenuBarVisibilityChange),
            name: PreferenceSignal.menuBarVisibilityDidChange,
            object: nil
        )
        if access.refresh() {
            startEngine(recoveryReason: RescueTrigger.appLaunch)
        } else {
            StashRescue.recoverPending(reason: RescueTrigger.appLaunch)
            showSettings()
            if access.state == .permissionRequired, Preferences.shared.hasPendingRescueDossiers() {
                notifyPendingRescueNeedsAccessibility()
            }
        }
        updateTrustTimer()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self,
            selector: #selector(macWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(macDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(macScreensDidSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspace.addObserver(
            self,
            selector: #selector(macScreensDidWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        HaloController.shared.clear()
        FailureDiagnosticsController.shared.environmentProvider = nil
        engine?.shutdown()
        engine = nil
        StashDiagnostics.record("app.stop")
        StashDiagnostics.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    @objc func showSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(
                    x: 0,
                    y: 0,
                    width: SettingsSurfacePolicy.idealWindowWidth,
                    height: 640
                ),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.center()
            window.title = "EdgeStash"
            window.minSize = NSSize(width: SettingsSurfacePolicy.minimumWindowWidth, height: 580)
            window.isReleasedWhenClosed = false
            window.delegate = self
            let initialTab: SettingsTab = access.refresh() ? .apps : .general
            window.contentView = NSHostingView(rootView: SettingsView(initialTab: initialTab, access: access)
                .environment(\.featureHost, MainActor.assumeIsolated { engineForFeatures().featureHost }))
            settingsWindow = window
        }
        guard let window = settingsWindow else { return }
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        refreshSettingsVisibility()
    }

    private func refreshSettingsVisibility() {
        let visible = settingsWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false
        HaloController.shared.settingsVisibilityChanged(isVisible: visible && !NSApp.isHidden)
    }

    func applicationDidHide(_ notification: Notification) {
        HaloController.shared.settingsVisibilityChanged(isVisible: false)
    }

    func applicationDidUnhide(_ notification: Notification) { refreshSettingsVisibility() }

    func windowDidBecomeKey(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        Preferences.shared.refreshLaunchAtLogin()
        reconcileEngineTrust()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        ChordRecorder.shared.end()
    }

    func windowWillMiniaturize(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        CustomTintPicker.dismissActive()
        HaloController.shared.settingsVisibilityChanged(isVisible: false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        refreshSettingsVisibility()
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === settingsWindow else { return }
        CustomTintPicker.dismissActive()
        ChordRecorder.shared.end()
        HaloController.shared.settingsVisibilityChanged(isVisible: false)
    }

    private func engineForFeatures() -> StashEngine {
        if let engine { return engine }
        let result = StashEngine()
        MainActor.assumeIsolated {
            let host = result.featureHost
            host.onChange = { [weak self, weak host] in
                guard let host else { return }
                NotificationCenter.default.post(name: LabsSettingsModel.hostDidChange, object: host)
                // Never resolve a new focus target or refresh private titles behind a closed menu.
                self?.trackingMenu?.cancelTrackingWithoutAnimation()
            }
        }
        engine = result
        FailureDiagnosticsController.shared.environmentProvider = { [weak result] in
            result?.diagnosticEnvironmentSnapshot() ?? FailureDiagnosticEnvironmentSnapshot(
                appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                buildNumber: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                accessibilityTrusted: AccessibilityGrant.isTrusted(prompt: false),
                spaceTransportAvailable: DisplaySpaceTransport.shared.isAvailable,
                fallbackToMinimizeWhenClamped: Preferences.shared.fallbackToMinimizeWhenClamped,
                timedFileLoggingActive: StashDiagnostics.isTimedFileLoggingActive,
                displayCount: DisplayEnvironment.shared.geometries.count,
                managedSessionCount: 0,
                hotkeysRegistered: 0,
                hotkeysFailed: 0,
                inputMonitorStatus: "stopped",
                rescueRecordCount: Preferences.shared.rescueDossiers.count
            )
        }
        return result
    }

    private func startEngine(recoveryReason: String) {
        engineForFeatures().start(recoveryReason: recoveryReason)
        access.update(granted: true, running: engine?.isRunning == true)
    }

    private func updateTrustTimer() {
        let desired: TimeInterval = engine?.isRunning == true ? 5 : 2
        guard desired != trustTimerInterval else { return }
        trustTimer?.invalidate()
        trustTimerInterval = desired
        trustTimer = Timer.scheduledTimer(withTimeInterval: desired, repeats: true) { [weak self] _ in
            self?.reconcileEngineTrust()
        }
    }

    private func reconcileEngineTrust() {
        if access.refresh() {
            startEngine(recoveryReason: RescueTrigger.trustRegained)
        } else {
            engine?.suspendTrustLost()
        }
        updateTrustTimer()
    }

    private func notifyPendingRescueNeedsAccessibility() {
        let choice = EdgeAlert.run(
            style: .warning,
            title: L10n.alertRescueTitle,
            detail: L10n.alertRescueBody,
            buttons: [L10n.alertRescueOpenSettings, L10n.alertRescueLater]
        )
        if choice == .alertFirstButtonReturn {
            AccessibilityGrant.openSystemSettings()
        }
    }

    @objc private func macWillSleep() {
        StashDiagnostics.record("workspace.system-will-sleep", ["enginePresent": engine != nil])
        engine?.noteMacWillSleep()
    }

    @objc private func macDidWake() {
        StashDiagnostics.record("workspace.system-did-wake", ["enginePresent": engine != nil])
        engine?.noteMacDidWake()
    }

    @objc private func macScreensDidWake() {
        StashDiagnostics.record("workspace.screens-did-wake", ["enginePresent": engine != nil])
        engine?.noteMacScreensDidWake()
    }

    @objc private func macScreensDidSleep() {
        StashDiagnostics.record("workspace.screens-did-sleep", ["enginePresent": engine != nil])
        engine?.noteMacScreensDidSleep()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc private func expandAllStashes() { engine?.expandAllStashes() }

    @objc private func handleMenuBarVisibilityChange() {
        updateStatusBarVisibility()
    }

    private func updateStatusBarVisibility() {
        if Preferences.shared.menuBarItemVisible {
            if statusItem == nil {
                let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
                if let button = item.button {
                    if #available(macOS 11.0, *) {
                        button.image = NSImage(
                            systemSymbolName: "rectangle.lefthalf.inset.filled.arrow.left",
                            accessibilityDescription: "EdgeStash"
                        )
                    } else {
                        button.title = "EdgeStash"
                    }
                    button.target = self
                    button.action = #selector(openStatusMenu(_:))
                    button.sendAction(on: [.leftMouseDown, .rightMouseDown])
                }
                statusItem = item
            }
        } else if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            trackingMenu?.cancelTrackingWithoutAnimation()
        }
    }

    @MainActor @objc private func openStatusMenu(_ button: NSStatusBarButton) {
        guard trackingMenu == nil else { return }
        let menu = makeStatusMenu()
        beginStatusMenu(menu, host: engine?.featureHost)
        button.highlight(true)
        defer { button.highlight(false); endStatusMenu(menu) }
        let y = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        menu.popUp(positioning: nil, at: CGPoint(x: button.bounds.minX, y: y), in: button)
    }

    @MainActor func beginStatusMenu(_ menu: NSMenu, host: FeatureHost?) {
        guard trackingMenu == nil else { return }
        trackingMenu = menu
        refreshFeatureItems(in: menu, from: host)
    }

    @MainActor func endStatusMenu(_ menu: NSMenu) {
        guard trackingMenu === menu else { return }
        trackingMenu = nil
        MenuBarCenterFeature.revokeActions(in: contributedItems)
        refreshFeatureItems(in: menu, from: nil)
    }

    @MainActor func refreshFeatureItems(in menu: NSMenu, from host: FeatureHost?) {
        for item in contributedItems where item.menu === menu { menu.removeItem(item) }
        contributedItems = host?.menuBarItems() ?? []
        guard !contributedItems.isEmpty else { return }
        contributedItems.append(.separator())
        let index = menu.items.firstIndex { $0.action == #selector(quitApp) } ?? menu.numberOfItems
        for (offset, item) in contributedItems.enumerated() where item.menu == nil {
            menu.insertItem(item, at: min(index + offset, menu.numberOfItems))
        }
    }

    func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: L10n.menuSettings, action: #selector(showSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: L10n.text("menu.expandAll"), action: #selector(expandAllStashes), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: L10n.menuQuit, action: #selector(quitApp), keyEquivalent: "q"))
        return menu
    }

    /// EdgeStash runs as an accessory app, so AppKit installs no main menu
    /// and the standard text chords (⌘Z, ⌘C, ⌘V …) never reach the text
    /// fields in Settings. This routing menu exists only to reconnect those
    /// chords to the system text actions. An accessory app never renders its
    /// main menu, so the entries carry no titles.
    private func installTextEditingChords() {
        let chords: [(textAction: Selector, key: String)] = [
            (textAction: #selector(UndoManager.undo), key: "z"),
            (textAction: #selector(UndoManager.redo), key: "Z"),
            (textAction: #selector(NSText.cut(_:)), key: "x"),
            (textAction: #selector(NSText.copy(_:)), key: "c"),
            (textAction: #selector(NSText.paste(_:)), key: "v"),
            (textAction: #selector(NSText.selectAll(_:)), key: "a")
        ]
        let routing = NSMenu()
        for chord in chords {
            let item = NSMenuItem(title: "", action: chord.textAction, keyEquivalent: chord.key)
            item.keyEquivalentModifierMask = .command
            routing.addItem(item)
        }
        let carrier = NSMenuItem()
        carrier.submenu = routing
        let main = NSMenu()
        main.addItem(NSMenuItem())  // reserves the app-menu slot
        main.addItem(carrier)
        NSApp.mainMenu = main
    }
}
