import AppKit
import EdgeStashLogic

@MainActor
final class SmartRestashFeature: EdgeStashFeature {
    let spec: FeatureSpec
    private let focus: (SessionSnapshot) -> Bool?
    private let hasBlockingPanel: (SessionSnapshot) -> Bool?
    private let mouseButtonPressed: () -> Bool
    private let heldSessionID: () -> String?
    private let clock: ClockPort?
    private weak var context: EngineFeatureContext?
    private var spaceChanging = false
    private var seenFocused = Set<String>()
    private var pending: [String: (id: UInt, cancel: () -> Void)] = [:]
    private var sequence: UInt = 0
    private var buttons: InputSubscriptionToken?

    init(spec: FeatureSpec, focus: @escaping (SessionSnapshot) -> Bool?,
         hasBlockingPanel: @escaping (SessionSnapshot) -> Bool?, mouseButtonPressed: @escaping () -> Bool,
         heldSessionID: @escaping () -> String? = { nil }, clock: ClockPort? = nil) {
        self.spec = spec
        self.focus = focus
        self.hasBlockingPanel = hasBlockingPanel
        self.mouseButtonPressed = mouseButtonPressed
        self.heldSessionID = heldSessionID
        self.clock = clock
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        refresh()
    }

    func deactivate() {
        clear()
        spaceChanging = false
        context = nil
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case .focusChanged: refresh()
        case .sessionChanged(let id), .sessionExpanded(let id): refresh(only: id)
        case .sessionCollapsed(let id), .sessionEnded(let id): forget(id); updateButtons()
        case .spaceWillChange: spaceChanging = true; clear()
        case .spaceDidSettle: spaceChanging = false; refresh()
        case .screenSetSettled: refresh()
        default: break
        }
    }

    private func refresh(only id: String? = nil) {
        guard let context, context.isCurrent, !spaceChanging else { return }
        let windows = context.snapshots().filter {
            (id == nil || id == $0.id) && $0.isControllable && $0.visualState == .peeking
        }
        let live = Set(windows.map(\.id))
        for old in seenFocused where (id == nil || id == old) && !live.contains(old) { forget(old) }
        for window in windows {
            guard self.context === context, context.isCurrent, !spaceChanging else { return }
            switch focus(window) {
            case true?:
                cancel(window.id)
                seenFocused.insert(window.id)
            case false?:
                guard seenFocused.contains(window.id) else { continue }
                if heldSessionID() != window.id, !mouseButtonPressed(), hasBlockingPanel(window) == false {
                    if pending[window.id] == nil { arm(window.id, in: context) }
                } else { cancel(window.id) }
            case nil: cancel(window.id)
            }
        }
        updateButtons()
    }

    // A click or drag invalidates the entire calm interval, even if no app activation follows.
    private func updateButtons() {
        if seenFocused.isEmpty || spaceChanging {
            if let buttons { context?.unsubscribe(buttons); self.buttons = nil }
        } else if buttons == nil {
            buttons = context?.subscribeInput { [weak self] event in
                guard let self else { return }
                switch event {
                case .leftDown, .otherDown, .resync: self.cancelTimers()
                case .leftUp: self.refresh()
                default: break
                }
            }
        }
    }

    private var now: TimeInterval { clock?.uptime ?? ProcessInfo.processInfo.systemUptime }

    private func arm(_ id: String, in context: EngineFeatureContext) {
        guard context.isCurrent, !spaceChanging, seenFocused.contains(id) else { return }
        sequence &+= 1
        let revision = sequence, start = now, delay = SmartRestashPolicy.focusLossDelay
        let fire = { [weak self, weak context] in
            guard let self, let context, context.isCurrent, self.context === context,
                  !self.spaceChanging, self.pending[id]?.id == revision else { return }
            guard let window = context.snapshots().first(where: { $0.id == id }), window.isControllable,
                  window.visualState == .peeking, self.heldSessionID() != id,
                  let blocked = self.hasBlockingPanel(window), !blocked, self.focus(window) == false,
                  SmartRestashPolicy.shouldAutoRestashOnFocusLoss(visualState: window.visualState,
                      mouseButtonPressed: self.mouseButtonPressed(), hasBlockingPanel: blocked,
                      focusLostFor: self.now - start + 1e-9),
                  self.pending[id]?.id == revision else {
                if self.pending[id]?.id == revision { self.cancel(id) }
                return
            }
            self.forget(id)
            self.updateButtons()
            context.send(.collapse(id: id, source: .automatic))
        }
        if let clock {
            let work = DispatchWorkItem(block: fire)
            pending[id] = (revision, { work.cancel() })
            clock.scheduleMain(after: delay) { work.perform() }
        } else if let token = context.schedule(after: delay, fire) {
            pending[id] = (revision, { [weak context] in context?.cancel(token) })
        }
    }

    private func cancel(_ id: String) { pending.removeValue(forKey: id)?.cancel() }
    private func forget(_ id: String) { seenFocused.remove(id); cancel(id) }
    private func cancelTimers() {
        for id in Array(pending.keys) { cancel(id) }
    }
    private func clear() {
        seenFocused.removeAll()
        cancelTimers()
        updateButtons()
    }
}
