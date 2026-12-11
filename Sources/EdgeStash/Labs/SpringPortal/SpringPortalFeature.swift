import AppKit
import EdgeStashLogic
import SwiftUI

@MainActor
protocol SpringPortalRail: AnyObject {
    func setSpringDragHandler(_ handler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?)
    func showSpringCue(at point: CGPoint?)
}

@MainActor
final class SpringPortalFeature: EdgeStashFeature {
    private final class Hook {
        weak var rail: (any SpringPortalRail)?
        init(_ rail: any SpringPortalRail) { self.rail = rail }
    }

    let spec: FeatureSpec
    private let rails: () -> [any SpringPortalRail]
    private let target: (any SpringPortalRail, CGPoint) -> String?
    private let pointerInside: (String) -> Bool?
    private let interactionInside: (String, InputMonitorService.Event) -> Bool
    private let protect: (String?) -> Void
    private let haptic: () -> Void
    private let clock: ClockPort?
    private weak var context: EngineFeatureContext?
    private var policy = SpringPortalPolicy()
    private var hooks: [ObjectIdentifier: Hook] = [:]
    private var candidate: Hook?
    private var lastPoint: CGPoint?
    private var input: InputSubscriptionToken?
    private var cancelTimer: (() -> Void)?
    private var revision: UInt = 0
    private var betweenSpaces = false
    private var admittingPeek = false
    private(set) var protectedID: String?

    init(spec: FeatureSpec, rails: @escaping () -> [any SpringPortalRail],
         target: @escaping (any SpringPortalRail, CGPoint) -> String?,
         pointerInside: @escaping (String) -> Bool?,
         interactionInside: @escaping (String, InputMonitorService.Event) -> Bool,
         protect: @escaping (String?) -> Void, haptic: @escaping () -> Void, clock: ClockPort? = nil) {
        self.spec = spec
        self.rails = rails
        self.target = target
        self.pointerInside = pointerInside
        self.interactionInside = interactionInside
        self.protect = protect
        self.haptic = haptic
        self.clock = clock
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        betweenSpaces = false
        syncRails()
    }

    func deactivate() {
        betweenSpaces = true
        reset()
        detach(except: [])
        context = nil
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case let .presentationRequested(id, request) where id == protectedID && !request.source.isPassive:
            if admittingPeek && request.expanded && request.source == .explicit { admittingPeek = false }
            else { reset() }
        case .spaceWillChange: betweenSpaces = true; reset(); detach(except: [])
        case .spaceDidSettle: betweenSpaces = false; syncRails()
        case .screenSetSettled: reset(); syncRails()
        case .sessionEnded(let id), .sessionCollapsed(let id):
            if protectedID == id || hoverID == id { reset() }
            syncRails()
        case .sessionChanged, .sessionExpanded, .reconcile:
            if let id = protectedID, let window = snapshot(id),
               window.visualState == .pinned || window.visualState == .idle || !window.isControllable { reset() }
            syncRails()
        case .preferencesChanged(let domains) where domains.contains(.labs(spec.id)):
            reset(); syncRails()
        default: break
        }
    }

    private var hoverID: String? {
        if case let .hoveringDrag(id, _) = policy.state { return id }
        return nil
    }
    private var now: TimeInterval { clock?.uptime ?? ProcessInfo.processInfo.systemUptime }
    private func snapshot(_ id: String) -> SessionSnapshot? { context?.snapshots().first { $0.id == id } }

    private func syncRails() {
        guard let context, context.isCurrent, !betweenSpaces else { return }
        let visible = rails()
        detach(except: Set(visible.map(ObjectIdentifier.init)))
        for rail in visible {
            let id = ObjectIdentifier(rail)
            guard hooks[id] == nil, context.isCurrent, !betweenSpaces else { continue }
            let hook = Hook(rail)
            hooks[id] = hook
            rail.setSpringDragHandler { [weak self, weak hook] point, payload in
                guard let self, let hook, self.hooks[id] === hook, self.context?.isCurrent == true,
                      !self.betweenSpaces else { return }
                self.hover(hook, at: point, payload: payload)
            }
        }
    }

    private func detach(except live: Set<ObjectIdentifier>) {
        for id in Array(hooks.keys) where !live.contains(id) {
            guard let hook = hooks.removeValue(forKey: id) else { continue }
            if candidate === hook { reset() }
            hook.rail?.setSpringDragHandler(nil)
        }
    }

    private func hover(_ hook: Hook, at point: CGPoint?, payload: SpringPortalPolicy.Payload) {
        guard let rail = hook.rail else { return }
        guard let point, payload != .window, payload != .unsupported,
              let id = target(rail, point) else {
            if candidate === hook { reset() }
            return
        }
        if case .sprungOpen = policy.state { return }
        guard let row = snapshot(id), row.visualState == .stashed, row.isControllable else {
            if candidate === hook { reset() }
            return
        }
        if candidate === hook, hoverID == id {
            lastPoint = point
            rail.showSpringCue(at: point)
            return
        }
        reset()
        guard context?.isCurrent == true, !betweenSpaces else { return }
        candidate = hook
        lastPoint = point
        policy.hover(sessionID: id, payload: payload, now: now)
        listen()
        rail.showSpringCue(at: point)
        let delay = Options(context?.featureConfig).dwell
        after(delay) { [weak self] in self?.spring(id, delay: delay) }
    }

    private func spring(_ id: String, delay: TimeInterval) {
        guard let context, context.isCurrent, let rail = candidate?.rail, let lastPoint,
              target(rail, lastPoint) == id, let row = snapshot(id), row.visualState == .stashed,
              row.isControllable, case .peek? = policy.springIfDue(sessionID: id, now: now + 1e-9, delay: delay)
        else { reset(); return }
        clearCue()
        setProtected(id)
        guard context.isCurrent, protectedID == id else { return }
        admittingPeek = true
        context.send(.peek(id: id, source: .explicit))
        admittingPeek = false
        if context.isCurrent, protectedID == id { haptic() }
    }

    private func listen() {
        guard input == nil else { return }
        input = context?.subscribeInput { [weak self] event in
            guard let self else { return }
            switch event {
            case .leftUp: self.released()
            case .keyDown(53, _, _), .resync: self.reset()
            case .keyDown, .leftDown, .otherDown:
                if let id = self.protectedID, self.interactionInside(id, event) { self.reset() }
            default: break
            }
        }
    }

    private func released() {
        if hoverID != nil { reset(); return }
        guard case let .sprungOpen(id) = policy.state else { return }
        let options = Options(context?.featureConfig)
        policy.release(now: now, autoReturn: options.autoReturn)
        guard options.autoReturn else { reset(); return }
        after(options.grace) { [weak self] in self?.finish(id, delay: options.grace) }
    }

    private func finish(_ id: String, delay: TimeInterval) {
        guard let context, context.isCurrent else { reset(); return }
        let row = snapshot(id)
        let action = policy.returnIfDue(sessionID: id, now: now + 1e-9, delay: delay,
            pointerOutside: pointerInside(id) == false,
            canCollapse: row?.visualState == .peeking && row?.isControllable == true)
        reset()
        if case .collapse? = action, context.isCurrent { context.send(.collapse(id: id, source: .automatic)) }
    }

    private func after(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        invalidateTimer()
        let current = revision
        let fire = { [weak self] in
            guard let self, self.revision == current, self.context?.isCurrent == true else { return }
            self.cancelTimer = nil
            action()
        }
        if let clock {
            let work = DispatchWorkItem(block: fire)
            let scheduled = clock.scheduleMain(after: delay) { work.perform() }
            cancelTimer = { work.cancel(); (scheduled as? DispatchWorkItem)?.cancel() }
        } else if let context, let token = context.schedule(after: delay, fire) {
            cancelTimer = { [weak context] in context?.cancel(token) }
        }
    }

    private func invalidateTimer() {
        revision &+= 1
        cancelTimer?()
        cancelTimer = nil
    }

    private func clearCue() {
        let rail = candidate?.rail
        candidate = nil
        lastPoint = nil
        rail?.showSpringCue(at: nil)
    }

    private func setProtected(_ id: String?) {
        guard protectedID != id else { return }
        protectedID = id
        protect(id)
    }

    private func reset() {
        invalidateTimer()
        policy.cancel()
        clearCue()
        if let input { context?.unsubscribe(input); self.input = nil }
        setProtected(nil)
    }

    private struct Options {
        let dwell: TimeInterval
        let autoReturn: Bool
        let grace: TimeInterval

        init(_ config: RawJSONObject?) {
            let values: [String: RawJSONObject]
            if case let .object(fields)? = config { values = fields } else { values = [:] }
            func seconds(_ key: String, _ fallback: Double) -> Double {
                if case let .integer(ms)? = values[key] { return Double(ms) / 1000 }
                return fallback
            }
            dwell = SpringPortalPolicy.springDelay(seconds("springDelayMS", 0.45))
            grace = SpringPortalPolicy.returnDelay(seconds("returnDelayMS", 1.6))
            if case let .bool(enabled)? = values["autoReturn"] { autoReturn = enabled } else { autoReturn = true }
        }
    }

    func makeSettingsView(context settings: FeatureSettingsContext) -> AnyView? {
        guard let context, context.isCurrent else { return nil }
        return AnyView(Controls(context: context, settings: settings.settings))
    }

    private struct Controls: View {
        let context: EngineFeatureContext
        @ObservedObject var settings: SettingsRepository

        private var options: Options { Options(settings.document.labConfigs[context.featureID]) }
        private func write(_ key: String, _ value: RawJSONObject) {
            guard case var .object(fields) = context.featureConfig else { return }
            fields[key] = value
            context.featureConfig = .object(fields)
        }

        var body: some View {
            let spring = L10n.text("labs.interactions.springPortal.springDelay")
            let auto = L10n.text("labs.interactions.springPortal.autoReturn")
            let grace = L10n.text("labs.interactions.springPortal.returnDelay")
            VStack(alignment: .leading) {
                Stepper(String(format: L10n.text("spring.delayValue"), spring, Int((options.dwell * 1000).rounded())),
                    value: Binding(get: { Int((options.dwell * 1000).rounded()) },
                                   set: { write("springDelayMS", .integer(Int64($0))) }),
                    in: 300...800, step: 50)
                Toggle(auto, isOn: Binding(get: { options.autoReturn }, set: { write("autoReturn", .bool($0)) }))
                if options.autoReturn {
                    Stepper(String(format: L10n.text("spring.returnValue"), grace, options.grace.formatted(.number.precision(.fractionLength(1)))),
                        value: Binding(get: { Int((options.grace * 1000).rounded()) },
                                       set: { write("returnDelayMS", .integer(Int64($0))) }),
                        in: 1000...3000, step: 100)
                }
            }
        }
    }
}
