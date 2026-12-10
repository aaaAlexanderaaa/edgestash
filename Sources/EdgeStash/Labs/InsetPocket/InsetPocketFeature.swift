import AppKit
import EdgeStashLogic

@MainActor
final class InsetPocketFeature: EdgeStashFeature {
    struct Drag {
        let display: DisplayGeometry
        let enabledEdges: DisplayEdgeSelection
        let dockEdge: DisplayEdge?
        let initialFrame: CGRect
        let currentFrame: () -> CGRect?
        let panelFrame: (CGRect) -> CGRect
        let commit: (DisplayEdge, EngineFeatureContext) -> Void

        init(display: DisplayGeometry, enabledEdges: DisplayEdgeSelection, dockEdge: DisplayEdge? = nil,
             initialFrame: CGRect, currentFrame: @escaping () -> CGRect?,
             panelFrame: @escaping (CGRect) -> CGRect,
             commit: @escaping (DisplayEdge, EngineFeatureContext) -> Void) {
            self.display = display
            self.enabledEdges = enabledEdges
            self.dockEdge = dockEdge
            self.initialFrame = initialFrame
            self.currentFrame = currentFrame
            self.panelFrame = panelFrame
            self.commit = commit
        }
    }

    @MainActor private final class Gesture {
        let drag: Drag
        let down: CGPoint
        var policy: InsetPocketPolicy
        var pointer: InputSubscriptionToken?
        var topology: NSObjectProtocol?
        var token: PresentationToken?
        var view: InsetPocketView?
        var panel = CGRect.zero

        init(_ drag: Drag, down: CGPoint) {
            self.drag = drag
            self.down = down
            policy = InsetPocketPolicy(display: drag.display, enabledEdges: drag.enabledEdges, dockEdge: drag.dockEdge)
        }
    }

    let spec: FeatureSpec
    private let modifierFlags: (EngineFeatureContext) -> UInt
    private let lockDrag: (CGPoint) -> Drag?
    private weak var context: EngineFeatureContext?
    private var buttons: InputSubscriptionToken?
    private var gesture: Gesture?

    init(spec: FeatureSpec, modifierFlags: @escaping (EngineFeatureContext) -> UInt,
         lockDrag: @escaping (CGPoint) -> Drag?) {
        self.spec = spec
        self.modifierFlags = modifierFlags
        self.lockDrag = lockDrag
    }

    func activate(in context: EngineFeatureContext) {
        self.context = context
        buttons = context.subscribeInput { [weak self] event in self?.receive(event) }
    }

    func deactivate() {
        cancel()
        if let buttons { context?.unsubscribe(buttons) }
        buttons = nil
        context = nil
    }

    func handle(_ event: EngineEvent) {
        switch event {
        case .spaceWillChange, .screenSetSettled: cancel()
        case .preferencesChanged(let domains) where domains.contains(.displays) || domains.contains(.apps) || domains.contains(.general): cancel()
        default: break
        }
    }

    private func receive(_ event: InputMonitorService.Event) {
        guard let context, context.isCurrent else { return }
        switch event {
        case .leftDown(let point, _):
            cancel()
            guard let drag = lockDrag(point), context.isCurrent else { return }
            let next = Gesture(drag, down: point)
            gesture = next
            next.topology = NotificationCenter.default.addObserver(forName: DisplayEnvironment.willChangeTopology,
                object: nil, queue: .main) { [weak self, weak next] _ in
                    MainActor.assumeIsolated { if let next, self?.gesture === next { self?.cancel() } }
                }
            if shift(in: modifierFlags(context)) { track(next, context) }
        case .flagsChanged(_, let flags, _), .resync(let flags, _):
            guard let current = gesture else { return }
            if shift(in: flags) { track(current, context) }
            else if current.pointer != nil { cancel() }
        case .leftUp(let point, _):
            guard let current = gesture else { return }
            let held = shift(in: modifierFlags(context))
            let frame = held && current.pointer != nil ? current.drag.currentFrame() : nil
            guard gesture === current else { return }
            let edge = frame.flatMap {
                current.policy.mouseUp(pointer: point, windowFrame: $0,
                    isDraggingWindow: moved(current, frame: $0, pointer: point), shiftHeld: held)
            }
            cancel()
            if let edge, context.isCurrent { current.drag.commit(edge, context) }
        case .keyDown(53, _, _), .otherDown: cancel()
        default: break
        }
    }

    private func shift(in flags: UInt) -> Bool { flags & NSEvent.ModifierFlags.shift.rawValue != 0 }

    private func moved(_ current: Gesture, frame: CGRect, pointer: CGPoint) -> Bool {
        StashSessionPolicy.hasDragTranslation(from: current.down, to: pointer) &&
            StashSessionPolicy.isWindowDrag(from: current.drag.initialFrame, to: frame)
    }

    private func track(_ current: Gesture, _ context: EngineFeatureContext) {
        guard current.pointer == nil else { return }
        let token = context.trackPointer { [weak self, weak current] point in
            guard let self, let current, self.gesture === current else { return }
            self.move(current, point: point)
        }
        if gesture === current { current.pointer = token } else if let token { context.unsubscribe(token) }
    }

    private func move(_ current: Gesture, point: CGPoint) {
        guard let context, shift(in: modifierFlags(context)),
              let frame = current.drag.currentFrame() else { cancel(); return }
        guard gesture === current, moved(current, frame: frame, pointer: point) else { return }
        guard let target = current.policy.update(pointer: point, windowFrame: frame,
            isDraggingWindow: true, shiftHeld: true) else {
            if current.token != nil { cancel() }
            return
        }
        let strip = current.drag.panelFrame(target.frame)
        let visible = current.drag.panelFrame(current.drag.display.visibleFrame)
        // Keep one narrow click-through surface while the window moves vertically.
        let panel = CGRect(x: strip.minX, y: visible.minY, width: strip.width, height: visible.height)
        let local = strip.offsetBy(dx: -panel.minX, dy: -panel.minY)
        if let view = current.view, current.panel == panel {
            view.update(strip: local, edge: target.edge, ready: target.insideCommitBand)
            return
        }
        if let token = current.token { context.dismiss(token) }
        guard gesture === current, context.isCurrent else { return }
        let view = InsetPocketView(frame: CGRect(origin: .zero, size: panel.size))
        view.update(strip: local, edge: target.edge, ready: target.insideCommitBand)
        let intent = PresentationIntent(surfaceID: .insetPocket, frame: panel, content: view, ignoresMouseEvents: true)
        let token = context.present(intent)
        guard gesture === current else { if let token { context.dismiss(token) }; return }
        current.panel = panel
        current.view = view
        current.token = token
    }

    private func cancel() {
        guard let current = gesture else { return }
        gesture = nil
        current.policy.cancel()
        if let observer = current.topology { NotificationCenter.default.removeObserver(observer) }
        if let pointer = current.pointer { context?.unsubscribe(pointer) }
        if let token = current.token { context?.dismiss(token) }
    }
}

extension InsetPocketFeature {
    static func live(spec: FeatureSpec, inventory: WindowInventoryService) -> InsetPocketFeature {
        InsetPocketFeature(spec: spec, modifierFlags: { $0.modifierFlags }) { [weak inventory] point in
            guard let inventory,
                  let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: StashSurface.onScreenWindows() ?? []),
                  hit.pid > 0, hit.pid != getpid(), let app = NSRunningApplication(processIdentifier: hit.pid),
                  let bundleID = app.bundleIdentifier, !app.isTerminated else { return nil }
            let screens = NSScreen.screens
            guard let display = DisplayCatalog.cgGeometries(screens: screens).first(where: { $0.frame.contains(point) }),
                  let connected = DisplayCatalog.connectedDisplays(screens: screens).first(where: { $0.id == display.id })
            else { return nil }
            let height = DisplayCatalog.primaryHeight(screens: screens)
            let prefs = Preferences.shared
            let side = prefs.snapPreference(for: bundleID)
            var enabled = prefs.displayEdgeSelection(for: connected, screens: screens)
            for edge in DisplayEdge.allCases where !StashSessionPolicy.snapSideAllows(edge: edge, snapSide: side) {
                enabled.setEnabled(false, for: edge)
            }
            let dock = prefs.resolvedDockSide()
            let dockEdge: DisplayEdge? = dock == "left" ? .left : dock == "right" ? .right : nil
            var lock: WindowInventoryService.LockedWindow?
            return Drag(display: display, enabledEdges: enabled, dockEdge: dockEdge, initialFrame: hit.frame,
                currentFrame: {
                    // Only the clicked window is sampled while Shift movement is leased.
                    guard !app.isTerminated, let frame = windowBounds(hit) else { return nil }
                    if lock == nil, StashSessionPolicy.isWindowDrag(from: hit.frame, to: frame) {
                        let control = PlatformServices.live.control
                        guard let candidate = inventory.lockFocusedWindow(in: app), candidate.windowID == hit.windowID,
                              CaptureScopePolicy.admitsExplicitOneOff(isStandard: control.isStandardWindow(candidate.windowElement),
                                  minimized: control.isMinimized(candidate.windowElement), fullScreen: control.isFullScreen(candidate.windowElement),
                                  hasWindowNumber: true, frame: frame) else { return nil }
                        lock = candidate
                    }
                    return frame
                }, panelFrame: { StashGeometryPolicy.appKitRect(fromQuartz: $0, primaryHeight: height) },
                commit: { edge, context in
                    guard context.isCurrent, let lock else { return }
                    let once = prefs.appProfiles[bundleID]?.stashOn != true || !prefs.stashActive(bundleID: bundleID)
                    guard let session = inventory.session(for: lock, oneOff: once) else { return }
                    guard context.isCurrent, session.isIdle else { inventory.discardUncapturedOneOff(session); return }
                    context.send(.stashSession(id: session.mergeID, edge: edge, displayID: display.id, oneOff: once))
                    inventory.discardUncapturedOneOff(session)
                })
        }
    }

    private static func windowBounds(_ hit: WindowSurfaceHit) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, hit.windowID) as? [[String: Any]],
              let info = list.first(where: { ($0[kCGWindowNumber as String] as? UInt32) == hit.windowID &&
                  ($0[kCGWindowOwnerPID as String] as? pid_t) == hit.pid }),
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        return rect
    }
}
