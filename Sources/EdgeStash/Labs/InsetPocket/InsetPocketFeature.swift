import AppKit
import EdgeStashLogic

@MainActor
final class InsetPocketFeature: EdgeStashFeature {
    struct Drag {
        let display: DisplayGeometry
        let enabledEdges: DisplayEdgeSelection
        let dockEdge: DisplayEdge?
        let initialFrame: CGRect
        let isAlive: () -> Bool
        let currentFrame: () -> CGRect?
        let readiness: () -> WindowInventoryService.CaptureReadiness
        let resolveScreen: (CGPoint) -> InsetPocketPolicy.ScreenContext?
        let panelFrame: (CGRect) -> CGRect
        let commit: (DisplayEdge, String, EngineFeatureContext) -> Void

        init(
            display: DisplayGeometry,
            enabledEdges: DisplayEdgeSelection,
            dockEdge: DisplayEdge? = nil,
            initialFrame: CGRect,
            isAlive: @escaping () -> Bool = { true },
            currentFrame: @escaping () -> CGRect?,
            resolveScreen: ((CGPoint) -> InsetPocketPolicy.ScreenContext?)? = nil,
            panelFrame: @escaping (CGRect) -> CGRect,
            commit: @escaping (DisplayEdge, EngineFeatureContext) -> Void
        ) {
            self.display = display
            self.enabledEdges = enabledEdges
            self.dockEdge = dockEdge
            self.initialFrame = initialFrame
            self.isAlive = isAlive
            self.currentFrame = currentFrame
            self.readiness = { .ready }
            let fallback = InsetPocketPolicy.ScreenContext(display: display, enabledEdges: enabledEdges, dockEdge: dockEdge)
            self.resolveScreen = resolveScreen ?? { _ in fallback }
            self.panelFrame = panelFrame
            self.commit = { edge, _, context in commit(edge, context) }
        }

        init(
            display: DisplayGeometry,
            enabledEdges: DisplayEdgeSelection,
            dockEdge: DisplayEdge? = nil,
            initialFrame: CGRect,
            isAlive: @escaping () -> Bool = { true },
            currentFrame: @escaping () -> CGRect?,
            readiness: @escaping () -> WindowInventoryService.CaptureReadiness = { .ready },
            resolveScreen: @escaping (CGPoint) -> InsetPocketPolicy.ScreenContext?,
            panelFrame: @escaping (CGRect) -> CGRect,
            commitOnDisplay: @escaping (DisplayEdge, String, EngineFeatureContext) -> Void
        ) {
            self.display = display
            self.enabledEdges = enabledEdges
            self.dockEdge = dockEdge
            self.initialFrame = initialFrame
            self.isAlive = isAlive
            self.currentFrame = currentFrame
            self.readiness = readiness
            self.resolveScreen = resolveScreen
            self.panelFrame = panelFrame
            self.commit = commitOnDisplay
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
        var shiftDrag = false
        var verifiedMotion = false
        var motionCheck: FeatureTimerToken?
        var pendingLock: FeatureTimerToken?
        var hasFreshFrame = false
        var shakeEdge: DisplayEdge?
        var lastPointer: CGPoint
        var lastWindowFrame: CGRect

        init(_ drag: Drag, down: CGPoint) {
            self.drag = drag
            self.down = down
            self.lastPointer = down
            self.lastWindowFrame = drag.initialFrame
            policy = InsetPocketPolicy(display: drag.display, enabledEdges: drag.enabledEdges, dockEdge: drag.dockEdge)
        }

        func sampleFrame() -> CGRect {
            // A new WindowServer entry can briefly report CGRect.zero.
            // A missing sample neither proves motion nor erases a good frame.
            if let frame = drag.currentFrame(), WindowRecoveryPolicy.isUsableFrame(frame) {
                lastWindowFrame = frame
                hasFreshFrame = true
            } else {
                hasFreshFrame = false
            }
            return lastWindowFrame
        }
    }

    let spec: FeatureSpec
    private let modifierFlags: (EngineFeatureContext) -> UInt
    private let currentPointer: () -> CGPoint?
    private let lockDrag: (CGPoint) -> Drag?
    private weak var context: EngineFeatureContext?
    private var buttons: InputSubscriptionToken?
    private var gesture: Gesture?
    weak var shake: ShakePocketFeature?

    func detachShake(_ feature: ShakePocketFeature) {
        guard shake === feature else { return }
        if gesture?.shiftDrag == false { cancel() }
        shake = nil
    }

    init(spec: FeatureSpec, modifierFlags: @escaping (EngineFeatureContext) -> UInt,
         currentPointer: @escaping () -> CGPoint? = { nil },
         lockDrag: @escaping (CGPoint) -> Drag?) {
        self.spec = spec
        self.modifierFlags = modifierFlags
        self.currentPointer = currentPointer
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
        if gesture?.pendingLock != nil {
            switch event {
            case .leftDown: break // Starts a fresh drag below.
            case .flagsChanged(let code, let flags, _) where gesture?.shiftDrag == true &&
                (code == 56 || code == 60) && !shift(in: flags): return // Left/right Shift-up after mouse-up.
            default: cancel(); return
            }
        }
        switch event {
        case .leftDown(let point, _):
            cancel()
            guard let drag = lockDrag(point), WindowRecoveryPolicy.isUsableFrame(drag.initialFrame),
                  context.isCurrent else { return }
            let next = Gesture(drag, down: point)
            gesture = next
            next.topology = NotificationCenter.default.addObserver(forName: DisplayEnvironment.willChangeTopology,
                object: nil, queue: .main) { [weak self, weak next] _ in
                    MainActor.assumeIsolated { if let next, self?.gesture === next { self?.cancel() } }
                }
            next.shiftDrag = shift(in: modifierFlags(context))
            if !next.shiftDrag { shake?.begin(at: point) }
            if next.shiftDrag || shake != nil { track(next, context) }
            if next.shiftDrag, let location = currentPointer(), location != point, gesture === next {
                move(next, point: location)
            }
        case .resync(let flags, _) where gesture?.shiftDrag == false && shake != nil && !shift(in: flags):
            cancel()
        case .flagsChanged(_, let flags, _), .resync(let flags, _):
            guard let current = gesture else { return }
            if shift(in: flags) {
                guard current.shakeEdge == nil else { cancel(); return }
                current.shiftDrag = true
                shake?.end()
                track(current, context)
                // If the user started dragging the window first and pressed
                // Shift mid-drag, evaluate immediately so the pocket appears
                // without waiting for another pointer movement sample.
                let point = currentPointer() ?? current.lastPointer
                move(current, point: point)
            } else if current.shiftDrag { cancel() }
        case .leftUp(let point, _):
            guard let current = gesture else { return }
            let held = shift(in: modifierFlags(context))
            let frame: CGRect?
            if current.pointer != nil && (held || current.shakeEdge != nil) && current.drag.isAlive() {
                frame = current.sampleFrame()
            } else {
                frame = nil
            }
            guard gesture === current else { return }
            let matchedTarget: InsetPocketPolicy.Target? = frame.flatMap { frame in
                if let fixed = current.shakeEdge {
                    guard shake?.acceptsRelease == true, current.verifiedMotion,
                          let target = current.policy.shakeTarget(pointer: point, windowFrame: frame, edge: fixed),
                          target.insideCommitBand else { return nil }
                    return target
                }
                guard let activeScreen = current.drag.resolveScreen(point) else { return nil }
                let dragged = current.verifiedMotion || moved(current, frame: frame, pointer: point)
                return current.policy.mouseUpTarget(
                    pointer: point,
                    windowFrame: frame,
                    isDraggingWindow: dragged,
                    shiftHeld: held,
                    screen: activeScreen
                )
            }
            guard let matchedTarget, context.isCurrent else { cancel(); return }
            let started = ProcessInfo.processInfo.systemUptime
            submitDrop(current, target: matchedTarget, release: point, started: started)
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

    private func hidePocket(_ current: Gesture, in context: EngineFeatureContext) {
        if let token = current.token { context.dismiss(token) }
        current.token = nil
        current.view = nil
        current.panel = .zero
    }

    private func move(_ current: Gesture, point: CGPoint, recheck: Int = 0, started: TimeInterval? = nil) {
        current.lastPointer = point
        guard let context, current.drag.isAlive() else { cancel(); return }
        let frame = current.sampleFrame()
        guard gesture === current else { return }
        let moving = moved(current, frame: frame, pointer: point)
        if moving { current.verifiedMotion = true }
        let target: InsetPocketPolicy.Target
        let activeDisplay: DisplayGeometry
        if current.shiftDrag {
            guard shift(in: modifierFlags(context)) else { cancel(); return }
            guard current.verifiedMotion else {
                // The final movement event can arrive before WindowServer
                // publishes the moved frame. Re-read only this drag, briefly,
                // without requiring another physical pointer movement.
                let now = ProcessInfo.processInfo.systemUptime, origin = started ?? now
                guard current.motionCheck == nil,
                      StashSessionPolicy.hasDragTranslation(from: current.down, to: point),
                      let next = StashSessionPolicy.nextCaptureRecheck(after: recheck, elapsed: now - origin) else { return }
                current.motionCheck = context.schedule(after: next.delay) { [weak self, weak current] in
                    guard let self, let current, self.gesture === current else { return }
                    current.motionCheck = nil
                    self.move(current, point: current.lastPointer, recheck: next.attempt, started: origin)
                }
                return
            }
            if let check = current.motionCheck {
                context.cancel(check)
                current.motionCheck = nil
            }
            let screen = current.drag.resolveScreen(point)
            guard let screen,
                  let next = current.policy.update(
                      pointer: point,
                      windowFrame: frame,
                      isDraggingWindow: true,
                      shiftHeld: true,
                      screen: screen
                  ) else {
                // Temporarily hide the preview (e.g. while crossing a display
                // with no enabled edges) without killing the active Shift-drag.
                hidePocket(current, in: context)
                return
            }
            target = next
            activeDisplay = screen.display
        } else {
            guard let shake else { cancel(); return }
            activeDisplay = current.drag.display
            if let edge = current.shakeEdge {
                guard let next = current.policy.shakeTarget(pointer: point, windowFrame: frame, edge: edge),
                      shake.advance(point, toward: next.frame) else { cancel(); return }
                target = next
            } else {
                guard shake.recognizes(point, windowMoved: current.verifiedMotion),
                      let next = current.policy.shakeTarget(pointer: point, windowFrame: frame) else { return }
                current.shakeEdge = next.edge
                shake.didArm(at: point, target: next.frame) { [weak self, weak current] in
                    guard let self, let current, self.gesture === current else { return }
                    self.cancel()
                }
                guard gesture === current, context.isCurrent else { return }
                target = next
            }
        }
        let strip = current.drag.panelFrame(target.frame)
        let visible = current.drag.panelFrame(activeDisplay.visibleFrame)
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
        guard let token else { hidePocket(current, in: context); return }
        current.panel = panel
        current.view = view
        current.token = token
    }

    private func releaseTracking(_ current: Gesture) {
        current.policy.cancel()
        if let check = current.motionCheck { context?.cancel(check); current.motionCheck = nil }
        if let pointer = current.pointer { context?.unsubscribe(pointer); current.pointer = nil }
        if let context { hidePocket(current, in: context) }
        shake?.end()
    }

    private func submitDrop(_ current: Gesture, target: InsetPocketPolicy.Target, release: CGPoint,
                            started: TimeInterval, attempt: Int = 0) {
        guard gesture === current else { return }
        guard let context, context.isCurrent, current.drag.isAlive() else { cancel(); return }
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        switch current.drag.readiness() {
        case .invalidated:
            cancel()
        case .busy:
            // This PID's AX lane is occupied. Only recheck that condition;
            // never retry an AX timeout, an ambiguous lock, or a write.
            guard current.hasFreshFrame, let next = StashSessionPolicy.nextCaptureRecheck(
                after: attempt, elapsed: elapsed
            ) else {
                StashDiagnostics.recordFailure(category: .captureRejected, event: "capture.pocket-rejected",
                                               reason: "windowLockUnavailable")
                cancel()
                return
            }
            if attempt == 0 {
                releaseTracking(current)
                guard gesture === current, context.isCurrent else { return }
            }
            current.pendingLock = context.schedule(after: next.delay) { [weak self, weak current] in
                guard let self, let current, self.gesture === current else { return }
                self.submitDrop(current, target: target, release: release, started: started, attempt: next.attempt)
            }
            if current.pendingLock == nil { cancel() }
        case .ready:
            if attempt > 0 {
                guard StashSessionPolicy.captureRecheckIsFresh(elapsed: elapsed),
                      let frame = current.drag.currentFrame(),
                      WindowRecoveryPolicy.framesMatch(frame, current.lastWindowFrame),
                      let screen = current.drag.resolveScreen(release), screen.display.id == target.displayID,
                      screen.enabledEdges.isEnabled(target.edge), screen.dockEdge != target.edge else {
                    cancel()
                    return
                }
            }
            guard gesture === current else { return }
            cancel()
            if context.isCurrent { current.drag.commit(target.edge, target.displayID, context) }
        }
    }

    private func cancel() {
        guard let current = gesture else { return }
        gesture = nil
        if let observer = current.topology { NotificationCenter.default.removeObserver(observer) }
        if let check = current.pendingLock { context?.cancel(check) }
        else { releaseTracking(current) }
    }

    private static func currentQuartzPointer() -> CGPoint? {
        if let location = CGEvent(source: nil)?.location {
            return location
        }
        let mouse = NSEvent.mouseLocation
        let primaryHeight = DisplayCatalog.primaryHeight(screens: NSScreen.screens)
        return CGPoint(
            x: mouse.x,
            y: StashGeometryPolicy.quartzOriginY(appKitY: mouse.y, height: 0, primaryHeight: primaryHeight)
        )
    }
}

extension InsetPocketFeature {
    static func live(spec: FeatureSpec, inventory: WindowInventoryService) -> InsetPocketFeature {
        InsetPocketFeature(spec: spec, modifierFlags: { $0.modifierFlags },
                           currentPointer: { Self.currentQuartzPointer() }) { [weak inventory] point in
            guard let inventory,
                  let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: StashSurface.onScreenWindows() ?? []),
                  hit.pid > 0, hit.pid != getpid(),
                  !inventory.sessions.contains(where: { $0.windowID == hit.windowID && !$0.isIdle }),
                  let app = NSRunningApplication(processIdentifier: hit.pid),
                  let bundleID = app.bundleIdentifier, !app.isTerminated else { return nil }
            let prefs = Preferences.shared
            let side = prefs.snapPreference(for: bundleID)

            func screenContext(at pointer: CGPoint) -> InsetPocketPolicy.ScreenContext? {
                let screens = NSScreen.screens
                let geometries = DisplayCatalog.cgGeometries(screens: screens)
                guard let display = geometries.first(where: { $0.frame.contains(pointer) })
                    ?? geometries.first(where: {
                        $0.frame.minX...$0.frame.maxX ~= pointer.x && $0.frame.minY...$0.frame.maxY ~= pointer.y
                    })
                else { return nil }
                var enabled = DisplayEdgePolicy.explicitPocketSelection(
                    for: display,
                    in: geometries,
                    preferences: prefs.displayEdgePreferences,
                    sharedSeamAvailable: DisplaySpaceTransport.shared.isAvailable
                )
                for edge in DisplayEdge.allCases where !StashSessionPolicy.snapSideAllows(edge: edge, snapSide: side) {
                    enabled.setEnabled(false, for: edge)
                }
                let blockedDock = DisplayEdgePolicy.blockedDockSide(
                    for: display,
                    in: geometries,
                    dockSide: prefs.resolvedDockSide()
                )
                let dockEdge: DisplayEdge? = blockedDock == "left" ? .left : blockedDock == "right" ? .right : nil
                return InsetPocketPolicy.ScreenContext(display: display, enabledEdges: enabled, dockEdge: dockEdge)
            }

            guard let initialScreen = screenContext(at: point) else { return nil }
            return Drag(
                display: initialScreen.display,
                enabledEdges: initialScreen.enabledEdges,
                dockEdge: initialScreen.dockEdge,
                initialFrame: hit.frame,
                isAlive: { !app.isTerminated },
                currentFrame: {
                    // Track the clicked window purely via CGWindowID during
                    // the drag so slow AX or dragging an unfocused window
                    // never stalls rendering or aborts the Shift gesture.
                    guard !app.isTerminated else { return nil }
                    return windowBounds(hit)
                },
                readiness: inventory.captureReadiness(in: app, windowID: hit.windowID),
                resolveScreen: screenContext,
                panelFrame: {
                    StashGeometryPolicy.appKitRect(
                        fromQuartz: $0,
                        primaryHeight: DisplayCatalog.primaryHeight(screens: NSScreen.screens)
                    )
                },
                commitOnDisplay: { edge, targetDisplayID, context in
                    guard context.isCurrent, !app.isTerminated else { return }
                    guard let lock = inventory.lockWindow(in: app, windowID: hit.windowID) else {
                        StashDiagnostics.recordFailure(
                            category: .captureRejected,
                            event: "capture.pocket-rejected",
                            reason: "windowLockUnavailable",
                            appBundleID: bundleID,
                            details: ["display": targetDisplayID]
                        )
                        return
                    }
                    let once = !prefs.stashActive(bundleID: bundleID)
                    guard let session = inventory.session(for: lock, oneOff: once) else {
                        StashDiagnostics.recordFailure(
                            category: .captureRejected,
                            event: "capture.pocket-rejected",
                            reason: "windowIneligibleOrUnreadable",
                            appBundleID: bundleID,
                            details: ["display": targetDisplayID]
                        )
                        return
                    }
                    guard context.isCurrent, session.isIdle else {
                        inventory.discardUncapturedOneOff(session)
                        return
                    }
                    context.send(.stashSession(
                        id: session.mergeID,
                        edge: edge,
                        displayID: targetDisplayID,
                        oneOff: once,
                        allowDefaultSharedSeam: true
                    ))
                    if !session.isIdle {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    inventory.discardUncapturedOneOff(session)
                }
            )
        }
    }

    private static func windowBounds(_ hit: WindowSurfaceHit) -> CGRect? {
        StashSurface.windowBounds(windowID: hit.windowID, pid: hit.pid)
    }
}
