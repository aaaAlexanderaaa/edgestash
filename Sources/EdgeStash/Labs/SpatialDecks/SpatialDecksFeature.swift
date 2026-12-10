import AppKit
import EdgeStashLogic
import SwiftUI

@MainActor
final class SpatialDecksFeature: NSObject, EdgeStashFeature {
    typealias Deck = SpatialDecksPolicy.Deck
    let spec: FeatureSpec
    private let topology: (EngineFeatureContext) -> String?
    private let bannerScreen: () -> CGRect?
    private let clock: ClockPort?
    private weak var context: EngineFeatureContext?
    private var suggestions = SpatialDecksPolicy.Suggestions(currentKey: nil)
    private var currentKey: String?
    private var betweenSpaces = false
    private var suggested: Deck?
    private var bannerID: UUID?
    private var panel: PresentationToken?
    private var topologyObserver: NSObjectProtocol?
    private var pointer: InputSubscriptionToken?
    private var cancelTimeout: (() -> Void)?
    private var shortcuts: [String: (AppChord, HotkeyToken)] = [:]

    init(spec: FeatureSpec, topology: @escaping (EngineFeatureContext) -> String?,
         bannerScreen: @escaping () -> CGRect?, clock: ClockPort? = nil) {
        self.spec = spec
        self.topology = topology
        self.bannerScreen = bannerScreen
        self.clock = clock
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        currentKey = topology(context)
        suggestions = .init(currentKey: currentKey)
        betweenSpaces = false
        updateShortcuts()
    }

    func deactivate() {
        closeBanner()
        for entry in shortcuts.values { context?.unregisterHotkey(entry.1) }
        if let target = ChordRecorder.shared.activeTarget, target.hasPrefix(spec.id + ".") {
            ChordRecorder.shared.end(ifTarget: target)
        }
        shortcuts.removeAll()
        context = nil
    }

    private var fields: [String: RawJSONObject] {
        guard case let .object(values)? = context?.featureConfig else { return [:] }
        return values
    }

    var storedDecks: [Deck] {
        guard case let .array(items)? = fields["decks"] else { return [] }
        var seen = Set<String>()
        return items.compactMap { item in
            guard case let .object(d) = item, case let .string(id)? = d["id"], !id.isEmpty,
                  case let .string(name)? = d["name"], !name.isEmpty, seen.insert(id).inserted else { return nil }
            func strings(_ key: String) -> [String] {
                guard case let .array(values)? = d[key] else { return [] }
                return values.compactMap { if case let .string(s) = $0 { return s }; return nil }
            }
            let key: String? = { if case let .string(k)? = d["preferredScreenSetKey"] { return k }; return nil }()
            return Deck(id: id, name: name, bundleIDs: strings("bundleIDs"), sessionIDs: strings("sessionIDs"),
                        preferredScreenSetKey: key)
        }
    }

    private func write(_ decks: [Deck], removingChord removed: String? = nil) {
        guard let context, context.isCurrent else { return }
        var values = fields
        values["decks"] = .array(decks.map { deck in
            var d: [String: RawJSONObject] = ["id": .string(deck.id), "name": .string(deck.name),
                "bundleIDs": .array(deck.bundleIDs.map(RawJSONObject.string)), "sessionIDs": .array(deck.sessionIDs.map(RawJSONObject.string))]
            d["preferredScreenSetKey"] = deck.preferredScreenSetKey.map(RawJSONObject.string)
            return .object(d)
        })
        if let removed, case var .object(chords)? = values["chords"] {
            chords[removed] = nil
            values["chords"] = .object(chords)
        }
        context.featureConfig = .object(values)
        configChanged()
    }

    func create(name: String, preferCurrentTopology: Bool, sessionIDs: Set<String>? = nil) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, let context, context.isCurrent else { return }
        let members = context.snapshots().filter { $0.visualState.hasEdgeHome && (sessionIDs?.contains($0.id) ?? true) }
        guard !members.isEmpty, context.isCurrent else { return }
        let deck = Deck(id: UUID().uuidString, name: clean, sessionIDs: members.map(\.id).sorted(),
                        preferredScreenSetKey: preferCurrentTopology ? topology(context) : nil)
        write(storedDecks + [deck])
    }

    func rename(id: String, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var decks = storedDecks
        guard !clean.isEmpty, let i = decks.firstIndex(where: { $0.id == id }), decks[i].name != clean else { return }
        decks[i].name = clean
        write(decks)
    }

    func delete(id: String) {
        guard storedDecks.contains(where: { $0.id == id }) else { return }
        ChordRecorder.shared.end(ifTarget: spec.id + "." + id)
        write(storedDecks.filter { $0.id != id }, removingChord: id)
    }

    func setPreference(id: String, enabled: Bool) {
        guard let context, context.isCurrent else { return }
        var decks = storedDecks
        guard let i = decks.firstIndex(where: { $0.id == id }) else { return }
        decks[i].preferredScreenSetKey = enabled ? topology(context) : nil
        write(decks)
    }

    private func windows(_ context: EngineFeatureContext) -> [SpatialDecksPolicy.Window] {
        context.snapshots().map { .init(id: $0.id, bundleID: $0.bundleID, state: $0.visualState, isControllable: $0.isControllable) }
    }

    func toggle(id: String) {
        guard let context, context.isCurrent, !betweenSpaces, let deck = storedDecks.first(where: { $0.id == id }),
              let batch = SpatialDecksPolicy.batch(for: deck, windows: windows(context)), context.isCurrent else { return }
        switch batch {
        case .pin(let ids):
            for id in ids {
                guard !betweenSpaces, context.isCurrent else { break }
                context.send(.pin(id: id, source: .explicit))
            }
        case .collapse(let ids): context.send(.collapseAll(ids: ids))
        }
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case .spaceWillChange: betweenSpaces = true; closeBanner()
        case .spaceDidSettle: betweenSpaces = false
        case .screenSetSettled:
            guard let context, context.isCurrent, !betweenSpaces, let key = topology(context),
                  currentKey != key else { return }
            currentKey = key
            closeBanner()
            let decks = storedDecks
            let members = decks.contains { $0.preferredScreenSetKey == key } ? windows(context) : []
            guard let id = suggestions.observe(settledKey: key, decks: decks, windows: members),
                  let deck = decks.first(where: { $0.id == id }), context.isCurrent else { return }
            show(deck, key: key, in: context)
        case let .preferencesChanged(domains) where domains.contains(where: { if case .labs = $0 { return true }; return false }):
            configChanged()
        default: break
        }
    }

    private func configChanged() {
        if let suggested, !storedDecks.contains(suggested) { closeBanner() }
        updateShortcuts()
    }

    private func show(_ deck: Deck, key: String, in context: EngineFeatureContext) {
        guard let screen = bannerScreen(), screen.width > 140, screen.height >= 80 else { return }
        let width = min(430, screen.width - 24), height: CGFloat = 52
        let frame = CGRect(x: screen.midX - width / 2, y: screen.maxY - height - 12, width: width, height: height)
        let id = UUID()
        bannerID = id
        suggested = deck
        let view = DeckSuggestionBannerView(frame: CGRect(origin: .zero, size: frame.size), name: deck.name,
            apply: { [weak self, weak context] in
                guard let self, self.bannerID == id, let context, context.isCurrent else { return }
                self.closeBanner()
                guard self.topology(context) == key, self.storedDecks.contains(deck) else { return }
                self.toggle(id: deck.id)
            }, dismiss: { [weak self] in
                if self?.bannerID == id { self?.closeBanner() }
            })
        guard let token = context.present(PresentationIntent(surfaceID: .deckSuggestion, frame: frame, content: view)) else {
            if bannerID == id { closeBanner() }
            return
        }
        guard bannerID == id, context.isCurrent else { context.dismiss(token); return }
        panel = token
        topologyObserver = NotificationCenter.default.addObserver(forName: DisplayEnvironment.willChangeTopology,
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if self?.bannerID == id { self?.closeBanner() } }
            }
        pointer = context.trackPointer { [weak view] _ in view?.updateMousePassThrough() }
        let expire = { [weak self] in if self?.bannerID == id { self?.closeBanner() } }
        if let clock {
            let work = DispatchWorkItem(block: expire)
            clock.scheduleMain(after: 8) { work.perform() }
            cancelTimeout = { work.cancel() }
        } else if let timer = context.schedule(after: 8, expire) {
            cancelTimeout = { [weak context] in context?.cancel(timer) }
        }
    }

    private func closeBanner() {
        bannerID = nil
        suggested = nil
        if let topologyObserver { NotificationCenter.default.removeObserver(topologyObserver); self.topologyObserver = nil }
        cancelTimeout?()
        cancelTimeout = nil
        if let pointer { context?.unsubscribe(pointer) }
        self.pointer = nil
        if let panel { context?.dismiss(panel) }
        self.panel = nil
    }

    private func chord(_ id: String) -> AppChord? {
        guard let chords = fields["chords"] else { return nil }
        return QuickRecallChord.read(id, in: chords)
    }

    private func setChord(_ chord: AppChord?, id: String) {
        guard let context, context.isCurrent, storedDecks.contains(where: { $0.id == id }) else { return }
        var values = fields
        var chords: [String: RawJSONObject] = { if case let .object(c)? = values["chords"] { return c }; return [:] }()
        chords[id] = chord.map { .object(["mods": .integer(Int64($0.mods)), "key": .integer(Int64($0.key))]) }
        values["chords"] = .object(chords)
        context.featureConfig = .object(values)
        updateShortcuts()
    }

    private func updateShortcuts() {
        guard let context, context.isCurrent else { return }
        let decks = storedDecks
        for (id, item) in shortcuts where !decks.contains(where: { $0.id == id }) || chord(id) != item.0 {
            shortcuts.removeValue(forKey: id)
            context.unregisterHotkey(item.1)
        }
        for deck in decks where shortcuts[deck.id] == nil {
            let id = deck.id
            guard let chord = chord(id), let token = context.registerHotkey(chord, action: { [weak self] in self?.toggle(id: id) }) else { continue }
            shortcuts[id] = (chord, token)
        }
    }

    func menuBarItems() -> [NSMenuItem] {
        guard context?.isCurrent == true, !storedDecks.isEmpty else { return [] }
        let item = NSMenuItem(title: L10n.text(spec.titleKey), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: item.title)
        let live = context.map(windows) ?? []
        menu.autoenablesItems = false
        for deck in storedDecks {
            let child = NSMenuItem(title: deck.name, action: #selector(menuToggle(_:)), keyEquivalent: "")
            child.target = self
            child.representedObject = deck.id
            child.isEnabled = SpatialDecksPolicy.batch(for: deck, windows: live) != nil
            menu.addItem(child)
        }
        item.submenu = menu
        return [item]
    }

    @objc private func menuToggle(_ sender: NSMenuItem) {
        guard sender.isEnabled, sender.menu?.supermenu != nil, let id = sender.representedObject as? String else { return }
        toggle(id: id)
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(DeckSettings(feature: self, context: context, settings: settings.settings))
    }

    private struct DeckSettings: View {
        @Environment(\.featureHost) private var host
        let feature: SpatialDecksFeature
        let context: EngineFeatureContext
        let settings: SettingsRepository
        var body: some View {
            Editor(feature: feature, context: context, shortcuts: ShortcutsSettingsModel(settings: settings, host: host))
        }
    }

    private struct Editor: View {
        let feature: SpatialDecksFeature
        let context: EngineFeatureContext
        @StateObject var shortcuts: ShortcutsSettingsModel
        @State private var draft = ""
        @State private var prefer = false
        @State private var omitted = Set<String>()
        var body: some View {
            let windows = context.snapshots().filter { $0.visualState.hasEdgeHome }.sorted { ($0.appName, $0.id) < ($1.appName, $1.id) }
            VStack(alignment: .leading, spacing: 8) {
                TextField(L10n.text("labs.workspaces.spatialDecks.name"), text: $draft)
                if windows.isEmpty { Text(L10n.text("labs.workspaces.spatialDecks.noWindows")).foregroundStyle(.secondary) }
                ForEach(Array(windows.enumerated()), id: \.element.id) { index, window in
                    Toggle(isOn: Binding(get: { !omitted.contains(window.id) }, set: { on in
                        if on { omitted.remove(window.id) } else { omitted.insert(window.id) }
                    })) { Text(verbatim: "\(window.appName) · \(index + 1)") }
                }
                Toggle(L10n.text("labs.workspaces.spatialDecks.prefer"), isOn: $prefer)
                Button(L10n.text("labs.workspaces.spatialDecks.create")) {
                    feature.create(name: draft, preferCurrentTopology: prefer, sessionIDs: Set(windows.map(\.id)).subtracting(omitted))
                    draft = ""; omitted.removeAll(); prefer = false
                }.disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !windows.contains(where: { !omitted.contains($0.id) }))
                ForEach(feature.storedDecks) { deck in
                    DeckRow(deck: deck, feature: feature, context: context, shortcuts: shortcuts)
                }
            }
        }
    }

    private struct DeckRow: View {
        let deck: Deck
        let feature: SpatialDecksFeature
        let context: EngineFeatureContext
        @ObservedObject var shortcuts: ShortcutsSettingsModel
        @State private var rename = ""
        var body: some View {
            let chord = feature.chord(deck.id)
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                HStack {
                    Text(deck.name).font(.headline)
                    Spacer()
                    Button(L10n.text("labs.workspaces.spatialDecks.toggle")) { feature.toggle(id: deck.id) }
                    Button(L10n.text("labs.workspaces.spatialDecks.delete")) { feature.delete(id: deck.id) }
                }
                HStack {
                    TextField(deck.name, text: $rename)
                    Button(L10n.text("labs.workspaces.spatialDecks.rename")) { feature.rename(id: deck.id, to: rename); rename = "" }
                        .disabled(rename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Toggle(L10n.text("labs.workspaces.spatialDecks.prefer"), isOn: Binding(get: {
                    guard let key = feature.topology(context) else { return false }
                    return deck.preferredScreenSetKey == key
                }, set: { feature.setPreference(id: deck.id, enabled: $0) }))
                ShortcutEditor(targetID: feature.spec.id + "." + deck.id, targetName: deck.name, modifiers: chord?.mods,
                    keyCode: chord?.key, model: shortcuts, apps: [],
                    save: { feature.setChord(AppChord(mods: $0, key: $1), id: deck.id) },
                    clear: { feature.setChord(nil, id: deck.id) }) {
                    Text(L10n.text("labs.workspaces.spatialDecks.shortcut"))
                }
            }
        }
    }
}
