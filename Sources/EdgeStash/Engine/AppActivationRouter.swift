import AppKit
import ApplicationServices
import EdgeStashLogic

/// Classifies activation from observed input; a workspace activation alone is not reveal intent.
final class AppActivationRouter {
    private let inventory: WindowInventoryService
    private let input: InputMonitorService
    private let control: WindowControlPort
    private var subscription: UUID?
    private var commandTabIntent = CommandTabIntent()
    private var hiddenPIDs = Set<pid_t>()
    private var unhiddenAt: [pid_t: TimeInterval] = [:]
    var onFocusChanged: (() -> Void)?
    var onLaunch: ((NSRunningApplication) -> Void)?
    var onOpenGroup: (([StashSession]) -> Void)?

    init(inventory: WindowInventoryService, input: InputMonitorService, control: WindowControlPort) {
        self.inventory = inventory
        self.input = input
        self.control = control
    }

    func start() {
        guard subscription == nil else { return }
        subscription = input.subscribe { [weak self] event in self?.handleInput(event) }
        inventory.onFocusedWindow = { [weak self] app, discovery in
            self?.focusedWindowChanged(app: app, discovery: discovery)
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(appDidLaunch(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidActivate(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidUnhide(_:)), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidHide(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)

    }

    func stop() {
        guard let subscription else { return }
        self.subscription = nil
        input.unsubscribe(subscription)
        inventory.onFocusedWindow = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        commandTabIntent = CommandTabIntent()
        hiddenPIDs.removeAll()
        unhiddenAt.removeAll()
        StashDock.consumeRecentClick()
        StashOwnedActivation.reset()
        StashFocusReturn.reset()
    }

    deinit { stop() }

    func prune(_ pids: Set<pid_t>) {
        hiddenPIDs.formIntersection(pids)
        let now = ProcessInfo.processInfo.systemUptime
        unhiddenAt = unhiddenAt.filter { pids.contains($0.key) && now - $0.value <= 0.8 }
    }

    private func handleInput(_ event: InputMonitorService.Event) {
        guard subscription != nil else { return }
        switch event {
        case let .leftDown(_, time), let .otherDown(_, _, time), let .keyDown(_, _, time):
            inventory.noteUserInput(at: time)
        default: break
        }
        switch event {
        case let .leftDown(point, timestamp):
            commandTabIntent.cancel(timestamp: timestamp)
            noteFrontmostInteraction()
            StashDock.noteMouseDown(atQuartz: point, control: control)
        case let .otherDown(_, _, timestamp):
            commandTabIntent.cancel(timestamp: timestamp)
            noteFrontmostInteraction()
        case let .keyDown(code, flags, timestamp):
            noteFrontmostInteraction()
            commandTabIntent.observe(keyCode: code, modifiers: flags, timestamp: timestamp)
        case let .flagsChanged(code, flags, timestamp):
            noteFrontmostInteraction()
            commandTabIntent.observe(keyCode: code, modifiers: flags, timestamp: timestamp, isModifierChange: true)
        case let .resync(_, timestamp):
            commandTabIntent.cancel(timestamp: timestamp)
        case .leftUp: break
        }
    }

    private func noteFrontmostInteraction() {
        guard !inventory.sessions.isEmpty,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        inventory.sessions.filter { $0.pid == pid }.forEach { $0.focusReturn.cancel() }
    }

    private func focusedWindowChanged(app: NSRunningApplication, discovery: WindowInventoryService.DiscoveredWindows) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier { onFocusChanged?() }
        // Exact focus identity handles duplicate titles without using a title as a window identity.
        guard subscription != nil, StashDock.hasRecentClick(), let title = StashDock.clickedWindowTitle(),
              NSWorkspace.shared.frontmostApplication?.isEqual(app) == true,
              let bundleID = app.bundleIdentifier, let focused = discovery.focused,
              let target = discovery.focusedSession, target.sameWindow(as: focused),
              let number = DockThumbnailPolicy.focusedWindow(beforeClick: StashDock.focusedWindowBeforeClick(),
                  now: control.windowID(of: focused), requestedTitle: title, observedTitle: target.readWindowTitle()),
              target.windowID == number, StashDock.bindThumbnail(to: bundleID, pid: app.processIdentifier) else { return }
        StashDock.consumeRecentClick()
        if target.presentation == .systemMinimize {
            target.noteSystemThumbnailRestore()
        } else {
            target.expandFromDock()
        }
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        guard subscription != nil,
              let launched = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if let bundleID = launched.bundleIdentifier, Preferences.shared.stashActive(bundleID: bundleID) {
            inventory.discover(app: launched, bundleID: bundleID)
        }
        onLaunch?(launched)
    }

    @objc private func appDidActivate(_ notification: Notification) {
        guard subscription != nil, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleID = app.bundleIdentifier else {
            return
        }
        onFocusChanged?()
        let complete = inventory.observesWindows(of: app, bundleID: bundleID) && inventory.discover(app: app, bundleID: bundleID).complete
        handleAppActivated(app, bundleID: bundleID, inventoryComplete: complete)
    }

    @objc private func appDidHide(_ notification: Notification) {
        guard subscription != nil, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        hiddenPIDs.insert(app.processIdentifier)
        unhiddenAt.removeValue(forKey: app.processIdentifier)
    }

    @objc private func appDidUnhide(_ notification: Notification) {
        guard subscription != nil, let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        hiddenPIDs.remove(app.processIdentifier)
        unhiddenAt[app.processIdentifier] = ProcessInfo.processInfo.systemUptime
    }

    private func handleAppActivated(_ app: NSRunningApplication, bundleID: String, inventoryComplete: Bool) {
        StashFocusReturn.noteActivation(app)
        let pid = app.processIdentifier
        let now = ProcessInfo.processInfo.systemUptime
        let observedCommandTab = commandTabIntent.consume(now: now)
        let kind: AppActivationKind = StashOwnedActivation.consume(pid, now: now) ? .ownedReveal
            : activationKind(for: pid, bundleID: bundleID, observedCommandTab: observedCommandTab, now: now)
        lazy var group = inventory.sessions.filter { $0.pid == pid && $0.bundleID == bundleID }
        let decision = StashActivationPolicy.decision(
            kind: kind,
            allStandardWindowsStashed: inventoryComplete && !group.isEmpty && group.allSatisfy(\.isManaged),
            allStashedDock: Preferences.shared.allStashedDockAction(for: bundleID)
        )
        guard decision != .doNotOpenStash else { return }
        // An exact focus notification can still identify a thumbnail after
        // partial discovery; a title alone is not unique.
        if decision == .openThumbnail && !inventoryComplete { return }
        applyActivation(decision, bundleID: bundleID, group: group)
    }

    private func activationKind(for pid: pid_t, bundleID: String,
                                observedCommandTab: Bool, now: TimeInterval) -> AppActivationKind {
        func wasHidden() -> Bool {
            hiddenPIDs.remove(pid) != nil || unhiddenAt[pid].map { (0...0.8).contains(now - $0) } == true
        }
        guard StashDock.hasRecentClick() else {
            if wasHidden() {
                return .hideApp
            }
            return observedCommandTab ? .commandTab : .unknown
        }
        let clicked = StashDock.clickedBundleID()
        let windowTitle = StashDock.clickedWindowTitle()
        if let windowTitle, !windowTitle.isEmpty {
            guard StashDock.bindThumbnail(to: bundleID, pid: pid) else { return .unknown }
            return .dockWindowThumbnail
        }
        if wasHidden() {
            StashDock.consumeRecentClick()
            return .hideApp
        }
        if clicked == bundleID {
            StashDock.consumeRecentClick()
            return .dockAppIcon
        }
        if clicked == nil, StashDock.isDockPoint(NSEvent.mouseLocation) {
            StashDock.consumeRecentClick()
            return .fileDropOrNotification
        }
        return observedCommandTab ? .commandTab : .unknown
    }

    private func applyActivation(
        _ decision: StashActivationDecision,
        bundleID: String,
        group: [StashSession]
    ) {
        switch decision {
        case .doNotOpenStash:
            return
        case .openMostRecent:
            let collapsed = group.filter { $0.acceptsPresentationRequests && !$0.desiredPresentationIsExpanded }
            guard let session = inventory.preferred(in: collapsed, bundleID: bundleID) else { return }
            session.expandFromDock()
            inventory.remember(session)
        case .openOnPointerDisplay:
            guard let displayID = pointerDisplayID() else { return }
            let matches = group.filter { $0.isManaged && $0.displayID == displayID }
            guard !matches.isEmpty else { return }
            onOpenGroup?(matches)
        case .openAllStashes:
            onOpenGroup?(group)
        case .openThumbnail:
            guard let title = StashDock.clickedWindowTitle() else { return }
            let candidates = group.compactMap { session -> DockThumbnailCandidate? in
                guard let number = session.windowID,
                      let name = session.readWindowTitle() else { return nil }
                return DockThumbnailCandidate(windowID: number, title: name, isManaged: session.isManaged,
                    isCollapsed: !session.desiredPresentationIsExpanded,
                    systemMinimize: session.presentation == .systemMinimize)
            }
            guard candidates.count == group.count,
                  let number = DockThumbnailPolicy.fallbackWindow(title: title, candidates: candidates) else { return }
            StashDock.consumeRecentClick()
            group.first { $0.windowID == number }?.expandFromDock()
        }
    }

    private func pointerDisplayID() -> String? {
        let mouse = NSEvent.mouseLocation
        let screens = NSScreen.screens
        let screen = screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return nil }
        return DisplayCatalog.identifier(for: screen, screens: screens)
    }
}

/// A rail, beacon, or shortcut reveal activates the subject app. That
/// activate must not run the Dock / Cmd-Tab all-stashed policy.
enum StashOwnedActivation {
    private static var ledger = OwnedActivationLedger()

    static func note(_ pid: pid_t) {
        ledger.note(pid: pid, now: ProcessInfo.processInfo.systemUptime)
    }

    static func consume(_ pid: pid_t, now: TimeInterval) -> Bool {
        ledger.consume(pid: pid, now: now)
    }

    static func reset() { ledger = OwnedActivationLedger() }
}
