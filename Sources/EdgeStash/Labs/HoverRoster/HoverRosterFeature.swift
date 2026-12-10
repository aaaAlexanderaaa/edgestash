import AppKit
import EdgeStashLogic
import SwiftUI

struct HoverRosterTarget: Equatable {
    let ids: [String]
    let rail: CGRect
    let edge: DisplayEdge
    let visibleFrame: CGRect
}

@MainActor
final class HoverRosterFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let targets: () -> [HoverRosterTarget]
    private let rosterFirst: () -> Bool
    private let configureHover: (Bool) -> Void
    private let toAppKit: (CGPoint) -> CGPoint
    private let pointer: () -> CGPoint
    private let metadata: ([String]) -> [SessionSnapshot]
    private let clock: ClockPort?
    var momentarySpace: ((String) -> Bool)?
    private let allowsHover: () -> Bool
    private var leftDown = false
    private weak var context: EngineFeatureContext?
    private var buttons: InputSubscriptionToken?
    private var movement: InputSubscriptionToken?
    private var rails: [HoverRosterTarget] = []
    private var passive = false
    private var betweenSpaces = false
    private var aliasEnabled = false
    private var candidate: HoverRosterTarget?
    private var cancelTimer: (() -> Void)?
    private var timerRevision: UInt = 0
    private var card: Card?

    var highlightedMomentaryID: String? {
        guard let card, card.editing == nil, card.frame.contains(pointer()) else { return nil }
        return card.hovering
    }

    private final class Card {
        var target: HoverRosterTarget
        var frame = CGRect.zero
        var hovering: String?
        var editing: String?
        var rows: [SessionSnapshot] = []
        var token: PresentationToken?
        var content: NSHostingView<HoverRosterView>?
        var presentedForEditing = false
        var revision: UInt = 0
        init(_ target: HoverRosterTarget) { self.target = target }
    }

    init(spec: FeatureSpec, targets: @escaping () -> [HoverRosterTarget],
         rosterFirst: @escaping () -> Bool, configureHover: @escaping (Bool) -> Void,
         toAppKit: @escaping (CGPoint) -> CGPoint, pointer: @escaping () -> CGPoint,
         metadata: @escaping ([String]) -> [SessionSnapshot], clock: ClockPort? = nil,
         allowsHover: @escaping () -> Bool = { true }) {
        self.spec = spec
        self.targets = targets
        self.rosterFirst = rosterFirst
        self.configureHover = configureHover
        self.toAppKit = toAppKit
        self.pointer = pointer
        self.metadata = metadata
        self.clock = clock
        self.allowsHover = allowsHover
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        passive = rosterFirst()
        synchronize()
    }

    func deactivate() {
        betweenSpaces = true
        rails = []
        close()
        listen(false)
        configureHover(false)
        context = nil
        betweenSpaces = false
        aliasEnabled = false
        leftDown = false
    }

    func setAliasEnabled(_ enabled: Bool) {
        guard enabled != aliasEnabled else { return }
        aliasEnabled = enabled
        if let card {
            if !enabled { card.editing = nil }
            render(card)
        }
    }

    func handle(_ event: EngineEvent) {
        guard context?.isCurrent == true else { return }
        switch event {
        case .spaceWillChange:
            betweenSpaces = true
            configureHover(false)
            leftDown = false
            close()
            rails = []
            listen(false)
        case .spaceDidSettle:
            betweenSpaces = false
            close()
            synchronize()
        case .screenSetSettled:
            close()
            synchronize()
        case .preferencesChanged(let domains) where domains.contains(.general) || domains.contains(.displays):
            let next = rosterFirst()
            if passive != next { passive = next; close() }
            synchronize()
        case .sessionChanged(let id), .sessionCollapsed(let id), .sessionExpanded(let id), .sessionEnded(let id):
            synchronize(changedID: id)
        case .reconcile: synchronize()
        default: break
        }
    }

    private func synchronize(changedID: String? = nil) {
        guard !betweenSpaces, context?.isCurrent == true else { return }
        configureHover(passive)
        rails = targets()
        listen(!rails.isEmpty)
        if let candidate, target(at: pointer()) != candidate { cancelPending() }
        if let card {
            let center = CGPoint(x: card.target.rail.midX, y: card.target.rail.midY)
            guard let target = target(at: center), target.edge == card.target.edge,
                  target.visibleFrame == card.target.visibleFrame,
                  target.ids.contains(where: card.target.ids.contains) else { close(); return }
            if card.target != target || changedID.map(target.ids.contains) == true {
                card.target = target
                load(card)
            }
        }
    }

    private func listen(_ needed: Bool) {
        guard let context else { return }
        if !needed {
            if let movement { context.unsubscribe(movement) }
            if let buttons { context.unsubscribe(buttons) }
            movement = nil
            buttons = nil
            leftDown = false
        } else {
            if buttons == nil { buttons = context.subscribeInput { [weak self] in self?.receive($0) } }
            if movement == nil {
                movement = context.trackPointer { [weak self] point in
                    guard let self else { return }
                    self.moved(to: self.toAppKit(point))
                }
            }
        }
    }

    private func target(at point: CGPoint) -> HoverRosterTarget? {
        guard let first = rails.first(where: { $0.visibleFrame.contains(point) && $0.rail.contains(point) }) else { return nil }
        let hits = rails.filter { $0.edge == first.edge && $0.visibleFrame == first.visibleFrame && $0.rail.contains(point) }
        guard hits.count > 1 else { return first }
        return HoverRosterTarget(ids: Set(hits.flatMap(\.ids)).sorted(),
            rail: hits.reduce(first.rail) { $0.intersection($1.rail) }, edge: first.edge, visibleFrame: first.visibleFrame)
    }

    private func moved(to point: CGPoint) {
        guard !leftDown else { return }
        guard allowsHover() else { close(); return }
        if let hit = target(at: point) {
            if hit == card?.target { cancelPending(); return }
            if passive {
                if candidate != hit {
                    close()
                    candidate = hit
                    after(WindowRosterPolicy.hoverDwell) { [weak self] in
                        guard let self, self.candidate == hit, !self.leftDown, self.allowsHover(),
                              self.target(at: self.pointer()) == hit else { self?.cancelPending(); return }
                        self.open(hit)
                    }
                }
                return
            }
        }
        guard let card else { cancelPending(); return }
        if card.editing != nil || WindowRosterPolicy.contains(pointer: point, rail: card.target.rail, card: card.frame) {
            cancelPending()
        } else if cancelTimer == nil {
            after(WindowRosterPolicy.dismissalGrace) { [weak self, weak card] in
                guard let self, let card, self.card === card else { return }
                let inside = WindowRosterPolicy.contains(pointer: self.pointer(), rail: card.target.rail, card: card.frame)
                if !inside && card.editing == nil { self.close() }
            }
        }
    }

    private func receive(_ event: InputMonitorService.Event) {
        switch event {
        case .leftUp:
            leftDown = false
        case .resync where !allowsHover(): close()
        case .leftDown(let raw, _):
            leftDown = true
            let point = toAppKit(raw)
            if let card, !card.frame.contains(point) { close() }
            else if card == nil { cancelPending() }
        case .otherDown(let raw, let right, _):
            let point = toAppKit(raw)
            if right, let hit = target(at: point) { open(hit) }
            else if card?.frame.contains(point) != true { close() }
        case .keyDown(53, _, _):
            if let card, card.editing != nil { card.editing = nil; render(card) }
            else { close() }
        case .keyDown(49, let flags, _):
            guard flags & NSEvent.ModifierFlags([.command, .option, .control, .shift]).rawValue == 0,
                  let card, card.editing == nil, let id = card.hovering, card.frame.contains(pointer()),
                  card.rows.contains(where: { $0.id == id && $0.isControllable }) else { return }
            if context?.isFeatureActive(FeatureCatalog.momentaryPeek.id) == true, momentarySpace?(id) == true { return }
            context?.send(.peek(id: id, source: .explicit))
        default: break
        }
    }

    private func after(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        invalidateTimer()
        let revision = timerRevision
        let fire = { [weak self] in
            guard let self, self.timerRevision == revision, self.context?.isCurrent == true else { return }
            self.cancelTimer = nil
            action()
        }
        if let clock {
            let work = DispatchWorkItem(block: fire)
            clock.scheduleMain(after: delay) { work.perform() }
            cancelTimer = { work.cancel() }
        } else if let context, let token = context.schedule(after: delay, fire) {
            cancelTimer = { [weak context] in context?.cancel(token) }
        }
    }

    private func invalidateTimer() {
        timerRevision &+= 1
        cancelTimer?()
        cancelTimer = nil
    }

    private func cancelPending() {
        invalidateTimer()
        candidate = nil
    }

    private func open(_ target: HoverRosterTarget) {
        if let card, card.target == target { cancelPending(); return }
        close()
        guard context?.isCurrent == true, !betweenSpaces, !leftDown, allowsHover() else { return }
        let next = Card(target)
        card = next
        load(next)
    }

    private func load(_ current: Card) {
        let rows = metadata(current.target.ids).filter { current.target.ids.contains($0.id) && $0.visualState.hasEdgeHome }
        guard card === current, context?.isCurrent == true else { return }
        guard !rows.isEmpty else { close(); return }
        current.rows = rows
        if !rows.contains(where: { $0.id == current.editing }) { current.editing = nil }
        if !rows.contains(where: { $0.id == current.hovering }) { current.hovering = nil }
        render(current)
    }

    private func render(_ current: Card) {
        guard let context, context.isCurrent, card === current else { return }
        let windows = current.rows.map { row in
            WindowRosterPolicy.Window(sessionID: row.id, appName: row.appName, windowTitle: row.windowTitle,
                documentName: row.documentName, sessionAlias: row.sessionAlias, isPinned: row.visualState == .pinned,
                isSeam: row.presentation == .systemMinimize, isOneOff: row.isTemporaryOneOff)
        }
        let rows = WindowRosterPolicy.rows(windows).compactMap { model in
            current.rows.first(where: { $0.id == model.sessionID }).map { HoverRosterView.Row(model: model, snapshot: $0) }
        }
        let frame = WindowRosterPolicy.cardFrame(rail: current.target.rail, edge: current.target.edge,
            visibleFrame: current.target.visibleFrame, height: min(390, 16 + CGFloat(rows.count) * 52))
        current.revision &+= 1
        let revision = current.revision
        let valid = { [weak self, weak current] in
            guard let self, let current else { return false }
            return self.card === current && current.revision == revision && self.context?.isCurrent == true
        }
        let editable = aliasEnabled && context.isFeatureActive("labs.recall.sessionAlias")
        let view = HoverRosterView(rows: rows, aliasEnabled: editable, editingID: current.editing,
            onHover: { [weak current] id in if valid() { current?.hovering = id } },
            onPin: { [weak current, weak context] id in
                guard valid(), let row = current?.rows.first(where: { $0.id == id }), row.isControllable else { return }
                context?.send(row.visualState == .pinned ? .unpin(id: id) : .pin(id: id, source: .explicit))
            }, onRelease: { [weak current, weak context] id in
                guard valid(), current?.rows.contains(where: { $0.id == id && $0.isControllable }) == true else { return }
                context?.send(.release(id: id))
            }, onEdit: { [weak self, weak current] id in
                guard valid(), let self, let current, self.aliasEnabled,
                      self.context?.isFeatureActive("labs.recall.sessionAlias") == true,
                      current.rows.contains(where: { $0.id == id }) else { return }
                self.cancelPending()
                current.editing = id
                self.render(current)
            }, onRename: { [weak self, weak current, weak context] id, value in
                guard valid(), let self, let current, current.editing == id, self.aliasEnabled,
                      context?.isFeatureActive("labs.recall.sessionAlias") == true else { return }
                current.editing = nil
                context?.send(.setSessionAlias(id: id, alias: value))
                if self.card === current { self.load(current) }
            }, onCancelEdit: { [weak self, weak current] in
                guard valid(), let self, let current else { return }
                current.editing = nil
                self.render(current)
            })
        let editing = current.editing != nil
        if let content = current.content, current.frame == frame, current.presentedForEditing == editing {
            content.rootView = view
            return
        }
        if let token = current.token { context.dismiss(token) }
        guard valid() else { return }
        let content = NSHostingView(rootView: view)
        current.frame = frame
        current.content = content
        current.presentedForEditing = editing
        let intent = PresentationIntent(surfaceID: .hoverRoster, frame: frame, content: content, acceptsKeyInput: editing)
        let token = context.present(intent)
        if valid() { current.token = token; if token == nil { close() } }
        else if let token { context.dismiss(token) }
    }

    private func close() {
        cancelPending()
        guard let previous = card else { return }
        card = nil
        if let token = previous.token { context?.dismiss(token) }
        previous.content = nil
        previous.rows = []
    }
}
