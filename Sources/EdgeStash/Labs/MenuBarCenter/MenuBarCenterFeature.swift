import AppKit
import EdgeStashLogic

@MainActor
final class MenuBarCenterFeature: NSObject, EdgeStashFeature {
    let spec: FeatureSpec
    private let snapshots: (EngineFeatureContext) -> [SessionSnapshot]
    private let displays: (EngineFeatureContext) -> [ConnectedDisplay]
    private let prepareStash: (EngineFeatureContext) -> (() -> Void)?
    private let icon: (String) -> NSImage?
    private weak var context: EngineFeatureContext?
    private var revision: UInt64 = 0

    init(spec: FeatureSpec, snapshots: @escaping (EngineFeatureContext) -> [SessionSnapshot],
         displays: @escaping (EngineFeatureContext) -> [ConnectedDisplay],
         prepareStash: @escaping (EngineFeatureContext) -> (() -> Void)?, icon: @escaping (String) -> NSImage?) {
        self.spec = spec
        self.snapshots = snapshots
        self.displays = displays
        self.prepareStash = prepareStash
        self.icon = icon
    }

    func activate(in context: EngineFeatureContext) { self.context = context }

    func deactivate() {
        revision &+= 1
        context = nil
    }

    private struct Invocation {
        let revision: UInt64
        let run: (EngineFeatureContext) -> Void
    }

    static func revokeActions(in items: [NSMenuItem]) {
        for item in items {
            if item.target is MenuBarCenterFeature { item.representedObject = nil }
            if let submenu = item.submenu { revokeActions(in: submenu.items) }
        }
    }

    @objc private func performMenuAction(_ sender: NSMenuItem) {
        guard let invocation = sender.representedObject as? Invocation, invocation.revision == revision,
              sender.isEnabled, let context, context.isCurrent else { return }
        invocation.run(context)
    }

    private func label(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func submenu(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        item.submenu = menu
        return item
    }

    func menuBarItems() -> [NSMenuItem] {
        guard let context, context.isCurrent else { return [] }
        revision &+= 1
        let render = revision
        let once = prepareStash(context)
        guard render == revision, context.isCurrent else { return [] }
        let managed = snapshots(context).filter { $0.visualState.hasEdgeHome }
        let screens = displays(context).sorted {
            ($0.frame.minX, $0.frame.minY, $0.id) < ($1.frame.minX, $1.frame.minY, $1.id)
        }
        guard render == revision, context.isCurrent else { return [] }

        func action(_ title: String, enabled: Bool = true, _ run: @escaping (EngineFeatureContext) -> Void) -> NSMenuItem {
            guard enabled else { return label(title) }
            let item = NSMenuItem(title: title, action: #selector(performMenuAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = Invocation(revision: render, run: run)
            return item
        }

        let countTitle = managed.isEmpty ? L10n.text("labs.recall.menuBarCenter.empty") :
            managed.count == 1 ? L10n.text("labs.recall.menuBarCenter.one") : String(format: L10n.text("labs.recall.menuBarCenter.count"), managed.count)
        var items = [label(countTitle)]
        let actions = submenu(L10n.text("labs.recall.menuBarCenter.actions")), more = submenu(L10n.text("labs.recall.menuBarCenter.more"))
        let rows = WindowRosterPolicy.rows(managed.map {
            WindowRosterPolicy.Window(sessionID: $0.id, appName: $0.appName, windowTitle: $0.windowTitle,
                sessionAlias: $0.sessionAlias, isPinned: $0.visualState == .pinned,
                isSeam: $0.presentation == .systemMinimize, isOneOff: $0.isTemporaryOneOff)
        })
        let byID = Dictionary(uniqueKeysWithValues: managed.map { ($0.id, $0) })
        let screenIDs = Set(screens.map(\.id))
        let grouped = Dictionary(grouping: rows) { row -> String? in
            guard let id = byID[row.sessionID]?.displayID, screenIDs.contains(id) else { return nil }
            return id
        }
        let sections: [(id: String?, name: String)] = screens.map { ($0.id, $0.name) } + [(nil, L10n.text("labs.recall.menuBarCenter.otherDisplay"))]
        var displayed = 0
        for section in sections {
            guard let group = grouped[section.id] else { continue }
            for (offset, row) in group.enumerated() {
                guard let window = byID[row.sessionID] else { continue }
                let id = row.sessionID
                let name = [row.primaryTitle, row.ordinalLabel].compactMap { $0 }.joined(separator: " ")
                let edge = window.edge.map { $0 == .left ? L10n.displayLeftEdge : L10n.displayRightEdge }
                let pinned = window.visualState == .pinned
                let title = [name, edge, pinned ? L10n.text("labs.recall.hoverRoster.pinned") : nil]
                    .compactMap { $0 }.joined(separator: " · ")
                let primary = action(title, enabled: window.isControllable) { $0.send(.pin(id: id, source: .explicit)) }
                let sourceIcon = icon(window.bundleID) ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)
                primary.image = sourceIcon?.copy() as? NSImage
                primary.image?.size = NSSize(width: 16, height: 16)
                let alternate = action(String(format: L10n.text("labs.recall.menuBarCenter.releaseNamed"), name), enabled: window.isControllable) {
                    $0.send(.release(id: id))
                }
                alternate.isAlternate = true
                alternate.keyEquivalentModifierMask = .option
                var pair = [primary, alternate]
                if (screens.count > 1 || grouped.count > 1) && (offset == 0 || displayed == 15) {
                    pair.insert(label(section.name), at: 0)
                }
                if displayed < 15 { items += pair } else { pair.forEach { more.submenu?.addItem($0) } }
                displayed += 1

                // Keep the primary row directly clickable: AppKit consumes a parent item's action for its submenu.
                let choices = submenu(title)
                choices.submenu?.addItem(action(pinned ? L10n.text("labs.recall.hoverRoster.unpin") : L10n.text("labs.recall.menuBarCenter.pin"),
                    enabled: window.isControllable) { $0.send(pinned ? .unpin(id: id) : .pin(id: id, source: .explicit)) })
                choices.submenu?.addItem(action(L10n.text("labs.recall.menuBarCenter.peek"), enabled: window.isControllable) {
                    $0.send(.peek(id: id, source: .explicit))
                })
                choices.submenu?.addItem(action(L10n.text("labs.recall.menuBarCenter.release"), enabled: window.isControllable) { $0.send(.release(id: id)) })
                actions.submenu?.addItem(choices)
            }
        }
        if displayed > 15 { items.append(more) }
        if displayed > 0 { items.append(actions) }
        items.append(action(L10n.text("labs.recall.menuBarCenter.once"), enabled: once != nil) { _ in once?() })
        let expanded = managed.filter { $0.isControllable && ($0.visualState == .peeking || $0.visualState == .pinned) }.map(\.id)
        if !expanded.isEmpty { items.append(action(L10n.text("labs.recall.menuBarCenter.collapse")) { $0.send(.collapseAll(ids: expanded)) }) }
        return render == revision && context.isCurrent ? items : []
    }
}
