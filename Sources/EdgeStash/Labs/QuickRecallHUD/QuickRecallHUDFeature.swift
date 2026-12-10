import AppKit
import EdgeStashLogic
import SwiftUI

enum QuickRecallHUDAction {
    case move(Int), select(String), open, digit(Int), peek, release, editAlias, saveAlias(String), cancelAlias
    case bind(Int, to: String), dismiss, stashFocused
}

@MainActor
final class QuickRecallHUDModel: ObservableObject {
    struct Row: Identifiable {
        let id: String, title: String, subtitle: String, section: String
        let alias: String?
        let controllable: Bool
    }
    @Published var query = "" { didSet { if query != oldValue { rank(queryChanged: true) } } }
    @Published fileprivate(set) var rows: [Row] = []
    @Published fileprivate(set) var selected: Int?
    @Published fileprivate(set) var editingID: String?
    @Published fileprivate(set) var aliasEnabled = false
    @Published fileprivate(set) var slotsEnabled = false
    @Published fileprivate(set) var canStashFocused = false
    var hasStashes: Bool { !candidates.isEmpty }
    fileprivate var perform: ((QuickRecallHUDAction) -> Void)?
    fileprivate var layout: (() -> Void)?
    fileprivate var recentID: String?
    private var candidates: [QuickRecallPolicy.Candidate] = []
    private var byID: [String: Row] = [:]

    func action(_ value: QuickRecallHUDAction) { perform?(value) }

    fileprivate func update(_ snapshots: [SessionSnapshot], displays: [ConnectedDisplay]) {
        let screens = displays.sorted { ($0.frame.minX, $0.frame.minY, $0.id) < ($1.frame.minX, $1.frame.minY, $1.id) }
        let managed = snapshots.filter { $0.visualState.hasEdgeHome }
        candidates = managed.map { item in
            .init(window: .init(sessionID: item.id, appName: item.appName, windowTitle: item.windowTitle,
                                documentName: item.documentName, sessionAlias: item.sessionAlias,
                                isPinned: item.visualState == .pinned, isSeam: item.presentation == .systemMinimize,
                                isOneOff: item.isTemporaryOneOff),
                  displayOrder: screens.firstIndex { $0.id == item.displayID } ?? screens.count, edge: item.edge)
        }
        let labels = Dictionary(uniqueKeysWithValues: WindowRosterPolicy.rows(candidates.map(\.window)).map { ($0.sessionID, $0) })
        byID.removeAll(keepingCapacity: true)
        for item in managed {
            guard let label = labels[item.id] else { continue }
            let screen = screens.first { $0.id == item.displayID }?.name ?? L10n.text("labs.recall.menuBarCenter.otherDisplay")
            let edge = item.edge.map { $0 == .left ? L10n.displayLeftEdge : L10n.displayRightEdge }
            byID[item.id] = Row(id: item.id, title: [label.primaryTitle, label.ordinalLabel].compactMap { $0 }.joined(separator: " "),
                                subtitle: label.subtitle, section: [screen, edge].compactMap { $0 }.joined(separator: " · "),
                                alias: item.sessionAlias, controllable: item.isControllable)
        }
        if let editingID, byID[editingID] == nil { self.editingID = nil }
        rank(queryChanged: false)
    }

    private func rank(queryChanged: Bool) {
        let oldID = selected.flatMap { rows.indices.contains($0) ? rows[$0].id : nil }
        let ids = QuickRecallPolicy.rankedIDs(candidates, query: query, recentID: recentID)
        rows = ids.compactMap { byID[$0] }
        if !queryChanged, let oldID, let index = rows.firstIndex(where: { $0.id == oldID }) { selected = index }
        else { selected = QuickRecallPolicy.selectedIndex(selected, count: rows.count, queryChanged: queryChanged) }
        layout?()
    }

    fileprivate func invalidate() {
        perform = nil
        layout = nil
        candidates = []
        byID = [:]
        rows = []
        selected = nil
        editingID = nil
        query = ""
        recentID = nil
        aliasEnabled = false
        slotsEnabled = false
        canStashFocused = false
    }
}

enum QuickRecallChord {
    static func read(_ key: String, in config: RawJSONObject) -> AppChord? {
        guard case let .object(fields) = config, case let .object(chord)? = fields[key],
              case let .integer(m)? = chord["mods"], let raw = UInt(exactly: m),
              case let .integer(k)? = chord["key"], let code = UInt16(exactly: k) else { return nil }
        let mods = AppShortcutPolicy.normalizedModifiers(raw)
        return mods == 0 ? nil : AppChord(mods: mods, key: code)
    }

    @MainActor static func save(_ chord: AppChord?, key: String, in context: EngineFeatureContext) {
        guard context.isCurrent, case var .object(fields) = context.featureConfig else { return }
        fields[key] = chord.map { .object(["mods": .integer(Int64($0.mods)), "key": .integer(Int64($0.key))]) }
        context.featureConfig = .object(fields)
    }
}

@MainActor
final class QuickRecallHUDFeature: EdgeStashFeature {
    struct Origin {
        let stashFocused: (() -> Void)?
        let restore: () -> Void
    }
    let spec: FeatureSpec
    private let snapshots: () -> [SessionSnapshot]
    private let displays: () -> [ConnectedDisplay]
    private let pointerScreen: () -> CGRect?
    private let toAppKit: (CGPoint) -> CGPoint
    private let captureOrigin: (EngineFeatureContext) -> Origin
    private let targeted: () -> TargetedPeekFeature?
    private let ownsKey: @MainActor (NSView) -> Bool
    private weak var context: EngineFeatureContext?
    private var shortcut: (AppChord, HotkeyToken)?
    private var click: InputSubscriptionToken?
    private var token: PresentationToken?
    private var origin: Origin?
    private var content: NSHostingView<QuickRecallHUDView>?
    private var screen = CGRect.zero
    private var frame = CGRect.zero
    private var recentID: String?
    private var betweenSpaces = false
    private(set) var model: QuickRecallHUDModel?

    init(spec: FeatureSpec, snapshots: @escaping () -> [SessionSnapshot], displays: @escaping () -> [ConnectedDisplay],
         pointerScreen: @escaping () -> CGRect?, toAppKit: @escaping (CGPoint) -> CGPoint,
         captureOrigin: @escaping (EngineFeatureContext) -> Origin, targeted: @escaping () -> TargetedPeekFeature?,
         ownsKey: @escaping @MainActor (NSView) -> Bool = { $0.window?.isKeyWindow == true }) {
        self.spec = spec
        self.snapshots = snapshots
        self.displays = displays
        self.pointerScreen = pointerScreen
        self.toAppKit = toAppKit
        self.captureOrigin = captureOrigin
        self.targeted = targeted
        self.ownsKey = ownsKey
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        betweenSpaces = false
        bindShortcut()
    }

    func deactivate() {
        close(restore: false)
        if let shortcut { context?.unregisterHotkey(shortcut.1) }
        shortcut = nil
        recentID = nil
        ChordRecorder.shared.end(ifTarget: spec.id + ".chord")
        context = nil
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case .focusChanged: break
        case .spaceWillChange:
            betweenSpaces = true
            close(restore: false)
        case .spaceDidSettle:
            betweenSpaces = false
            close(restore: false)
        case .screenSetSettled: close(restore: false)
        case .preferencesChanged(let domains):
            if domains.contains(.labs(spec.id)) { bindShortcut() }
            if let model { availability(model) }
        case let .presentationRequested(id, request):
            if !request.source.isPassive { recentID = id }
        case let .sessionEnded(id):
            if recentID == id { recentID = nil }
            reload()
        case .sessionChanged, .sessionCollapsed, .sessionExpanded: reload()
        case .reconcile:
            if let model { availability(model) }
        }
    }

    private func bindShortcut() {
        guard let context, context.isCurrent else { return }
        let chord = QuickRecallChord.read("chord", in: context.featureConfig)
        guard shortcut?.0 != chord else { return }
        if let old = shortcut { shortcut = nil; context.unregisterHotkey(old.1) }
        guard let chord, let token = context.registerHotkey(chord, action: { [weak self] in self?.toggle() }) else { return }
        shortcut = (chord, token)
    }

    func toggle() {
        if model != nil { close(restore: true); return }
        guard let context, context.isCurrent, !betweenSpaces, let available = pointerScreen(), !available.isEmpty else { return }
        let next = QuickRecallHUDModel()
        model = next
        let captured = captureOrigin(context)
        guard model === next, context.isCurrent else { return }
        origin = captured
        screen = available
        next.canStashFocused = captured.stashFocused != nil
        next.perform = { [weak self, weak next] value in
            guard let self, let next, self.model === next, self.context?.isCurrent == true else { return }
            self.perform(value, on: next)
        }
        next.layout = { [weak self, weak next] in
            guard let self, let next, self.model === next else { return }
            self.resize(next)
        }
        reload()
        guard model === next, context.isCurrent else { return }
        let view = NSHostingView(rootView: QuickRecallHUDView(model: next))
        content = view
        let intent = PresentationIntent(surfaceID: .quickRecallHud, frame: frame, content: view, acceptsKeyInput: true)
        let presented = context.present(intent)
        guard model === next, context.isCurrent else { if let presented { context.dismiss(presented) }; return }
        guard let presented else { close(restore: false); return }
        token = presented
        click = context.subscribeInput { [weak self, weak next] event in
            guard let self, let next, self.model === next else { return }
            switch event {
            case .leftDown(let point, _), .otherDown(let point, _, _):
                if !self.frame.contains(self.toAppKit(point)) { self.close(restore: false) }
            default: break
            }
        }
    }

    private func availability(_ model: QuickRecallHUDModel) {
        model.aliasEnabled = context?.isFeatureActive("labs.recall.sessionAlias") == true
        model.slotsEnabled = context?.isFeatureActive("labs.recall.targetedPeek") == true
        if !model.aliasEnabled { model.editingID = nil }
    }

    private func reload() {
        guard let current = model, let context, context.isCurrent else { return }
        let items = snapshots()
        let screens = displays()
        guard model === current, context.isCurrent else { return }
        current.recentID = recentID
        availability(current)
        current.update(items, displays: screens)
    }

    private func resize(_ current: QuickRecallHUDModel) {
        let w = min(520, screen.width)
        let rowHeight = current.rows.isEmpty ? CGFloat(85) : CGFloat(current.rows.count) * 45
        var previous: String?
        var groups = 0
        for row in current.rows where row.section != previous { groups += 1; previous = row.section }
        let h = min(screen.height, min(420, 88 + rowHeight + CGFloat(groups) * 23))
        let y = min(screen.maxY - h, max(screen.minY, screen.minY + screen.height * 2 / 3 - h / 2))
        let next = CGRect(x: screen.midX - w / 2, y: y, width: w, height: h).integral
        guard frame != next else { return }
        frame = next
        content?.window?.setFrame(frame, display: true)
    }

    private func perform(_ action: QuickRecallHUDAction, on current: QuickRecallHUDModel) {
        switch action {
        case .dismiss: close(restore: true); return
        case .stashFocused:
            guard !current.hasStashes, let stash = origin?.stashFocused else { return }
            close(restore: false); stash(); return
        case .move(let delta):
            current.selected = QuickRecallPolicy.moveSelection(from: current.selected, delta: delta, count: current.rows.count)
            return
        case .select(let id):
            current.selected = current.rows.firstIndex { $0.id == id }; return
        case .digit(let digit):
            guard let index = QuickRecallPolicy.directSelectIndex(forDigit: digit, count: current.rows.count) else { return }
            current.selected = index; perform(.open, on: current); return
        case let .bind(slot, id):
            if context?.isFeatureActive("labs.recall.targetedPeek") == true,
               current.rows.contains(where: { $0.id == id && $0.controllable }) {
                targeted()?.bind(slot: slot, to: id)
            }
            return
        case .cancelAlias: current.editingID = nil; return
        case .saveAlias(let text):
            guard context?.isFeatureActive("labs.recall.sessionAlias") == true,
                  let id = current.editingID, current.rows.contains(where: { $0.id == id }) else { return }
            current.editingID = nil
            context?.send(.setSessionAlias(id: id, alias: text))
            return
        default: break
        }
        guard let index = current.selected, current.rows.indices.contains(index) else { return }
        let row = current.rows[index]
        switch action {
        case .editAlias:
            if context?.isFeatureActive("labs.recall.sessionAlias") == true { current.editingID = row.id }
        case .open, .peek, .release:
            guard row.controllable else { return }
            recentID = row.id
            if case .open = action { close(restore: false); context?.send(.pin(id: row.id, source: .explicit)) }
            if case .peek = action { context?.send(.peek(id: row.id, source: .explicit)) }
            if case .release = action { context?.send(.release(id: row.id)) }
        default: break
        }
    }

    private func close(restore: Bool) {
        guard let previous = model else { return }
        let shouldRestore = restore && content.map(ownsKey) == true
        let captured = origin
        let oldToken = token, oldClick = click
        model = nil; origin = nil; token = nil; click = nil; content = nil; frame = .zero
        if let oldClick { context?.unsubscribe(oldClick) }
        if let oldToken { context?.dismiss(oldToken) }
        previous.invalidate()
        if shouldRestore, model == nil { captured?.restore() }
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(QuickRecallShortcutSettings(context: context, settings: settings.settings))
    }
}

@MainActor
private struct QuickRecallShortcutSettings: View {
    @Environment(\.featureHost) private var host
    let context: EngineFeatureContext
    let settings: SettingsRepository

    var body: some View {
        let title = L10n.text("labs.recall.quickHud.shortcut")
        let chord = QuickRecallChord.read("chord", in: context.featureConfig)
        ShortcutEditor(targetID: context.featureID + ".chord", targetName: title,
                       modifiers: chord?.mods, keyCode: chord?.key,
                       model: ShortcutsSettingsModel(settings: settings, host: host), apps: [],
                       save: { QuickRecallChord.save(AppChord(mods: $0, key: $1), key: "chord", in: context) },
                       clear: { QuickRecallChord.save(nil, key: "chord", in: context) }) {
            Label(title, systemImage: "magnifyingglass")
        }
    }
}
