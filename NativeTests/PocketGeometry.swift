import AppKit
import EdgeStashLogic

/// Inject button and motion samples, but use the production input broker,
/// feature lifecycle, presentation host and WindowServer's actual panel frame.
@MainActor
func checkPocketGeometry(at url: URL, expect: @escaping (Bool, String) -> Void) {
    let screens = NSScreen.screens
    guard let screen = screens.first else {
        print("Pocket panel: blocked (no WindowServer display)")
        return
    }
    let height = DisplayCatalog.primaryHeight(screens: screens)
    let displays = DisplayCatalog.cgGeometries(screens: screens)
    for (screen, display) in zip(screens, displays) {
        expect(DisplayCatalog.primaryHeight(screens: [screen]) == height &&
            StashGeometryPolicy.appKitRect(fromQuartz: display.visibleFrame, primaryHeight: height) == screen.visibleFrame,
            "a secondary display keeps its usable AppKit frame and the desktop's global Y anchor")
    }

    let display = displays[0], visible = display.visibleFrame
    let left = visible.minX == display.frame.minX
    let edge: DisplayEdge = left ? .left : .right
    let sides = DisplayEdgeSelection(leftEnabled: left, rightEnabled: !left)
    func point(_ inset: CGFloat) -> CGPoint {
        CGPoint(x: left ? display.frame.minX + inset : display.frame.maxX - inset, y: visible.midY)
    }
    let down = point(200), drop = point(left ? 52 : 8)
    let initial = CGRect(x: down.x - 140, y: down.y - 36, width: 280, height: 172)
    let inset = FeatureCatalog.insetPocket, shake = FeatureCatalog.shakePocket
    let settings = SettingsRepository(at: url)
    settings.update { $0.enabledLabs[shake.id] = true }
    let shift = NSEvent.ModifierFlags.shift.rawValue
    var flags: UInt = 0, now: TimeInterval = 1, canResolve = true
    var signal: ((InputMonitorService.Signal) -> Void)?, move: ((CGPoint) -> Void)?
    var frame = initial, pointer = down, claims = 0, commits: [DisplayEdge] = []
    var readiness = WindowInventoryService.CaptureReadiness.ready, readinessChecks = 0
    let input = InputMonitorService(sources: .init(tap: { sink in
        signal = sink; return .init(enable: {}, remove: { signal = nil })
    }, fallback: { _ in {} }, pointer: { sink in
        move = sink; return { move = nil }
    }, flags: { flags }, secure: { false }))
    weak var mounted: InsetPocketFeature?
    let surfaces = PresentationHost()
    let host = FeatureHost(specs: FeatureCatalog.allSpecs, factories: [
        inset.id: {
            let feature = InsetPocketFeature(spec: inset, modifierFlags: { $0.modifierFlags },
                currentPointer: { pointer }, lockDrag: { _ in
                    .init(display: display, enabledEdges: sides, initialFrame: initial, currentFrame: { frame },
                          readiness: { readinessChecks += 1; return readiness },
                          resolveScreen: { _ in canResolve ? .init(display: display, enabledEdges: sides) : nil },
                          panelFrame: { StashGeometryPolicy.appKitRect(fromQuartz: $0, primaryHeight: height) },
                          commitOnDisplay: { edge, id, _ in
                              expect(id == display.id, "release stays on its resolved display")
                              commits.append(edge)
                          })
                })
            mounted = feature
            return feature
        },
        shake.id: { ShakePocketFeature(spec: shake, inset: { mounted }, now: { now }, claimDrag: { claims += 1 }) }
    ], input: input, presentation: surfaces, snapshots: { _ in [] }, perform: { _ in }, settings: settings)
    input.start()
    defer { host.shutdown(); input.stop() }
    host.reconcile(desired: settings.document.enabledLabs)
    func waitFor(_ condition: () -> Bool) -> Bool {
        let timeout = ProcessInfo.processInfo.systemUptime + 0.8
        while !condition() && ProcessInfo.processInfo.systemUptime < timeout {
            _ = RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        return condition()
    }
    func drain() {
        var done = false
        DispatchQueue.main.async { done = true }
        expect(waitFor { done }, "queued movement drains on the main run loop")
    }
    func press(_ modifiers: UInt) {
        flags = modifiers; frame = initial; pointer = down; now += 2
        signal?(.input(.leftDown(down, now), flags))
    }
    func drag(_ to: CGPoint, reported: CGRect? = nil) {
        now += 0.05; pointer = to
        frame = reported ?? initial.offsetBy(dx: pointer.x - down.x, dy: 0)
        move?(to); drain()
    }
    func release() { signal?(.input(.leftUp(drop, now + 0.01), flags)) }

    var otherSamples = 0
    let other = input.trackPointer { _ in otherSamples += 1 }
    move?(drop)
    press(shift)
    frame = initial.offsetBy(dx: drop.x - down.x, dy: 0)
    drain()
    expect(otherSamples == 1 && surfaces.activeTokenCount == 0,
           "a pre-press point queued for another live subscriber cannot enter a new drag")
    signal?(.input(.keyDown(53, shift, now), shift))
    input.unsubscribe(other)

    press(shift)
    drag(drop, reported: .zero)
    expect(surfaces.activeTokenCount == 0 && host.resourceCount(for: .timer) == 1,
           "an empty WindowServer sample cannot be mistaken for window translation")
    frame = initial.offsetBy(dx: drop.x - down.x, dy: 0)
    expect(waitFor { surfaces.activeTokenCount == 1 },
           "the final motion can precede WindowServer: a held drag appears without another pointer event")
    if let panel = NSApplication.shared.windows.first(where: { $0.isVisible && $0.contentView is InsetPocketView }),
       let view = panel.contentView as? InsetPocketView, let id = UInt32(exactly: panel.windowNumber) {
        let x = left ? display.frame.minX + 8 : display.frame.maxX - 52
        let expected = CGRect(x: x, y: screen.visibleFrame.minY, width: 44, height: screen.visibleFrame.height)
        let expectedWS = StashGeometryPolicy.cgRect(fromAppKit: expected, primaryHeight: height)
        var observed: CGRect?
        _ = waitFor {
            if observed == nil { observed = StashSurface.windowBounds(windowID: id, pid: getpid()) }
            return observed != nil
        }
        expect(panel.frame == expected && observed == expectedWS && panel.animationBehavior == .none,
               "the first usable real panel frame has no AppKit zoom or global-Y offset")
        expect(panel.level == .mainMenu && panel.ignoresMouseEvents && !panel.canBecomeKey && !panel.isKeyWindow,
               "the live pocket surface is visible, nonactivating and click-through")
        let local = view.strip.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
        let strip = StashGeometryPolicy.cgRect(fromAppKit: local, primaryHeight: height)
        expect(strip == CGRect(x: x, y: frame.minY, width: 44, height: frame.height),
               "the view paints the actual target in panel-local coordinates")
    } else { expect(false, "the active token owns a real visible pocket panel") }
    frame = .zero
    release()
    expect(commits == [edge] && move == nil && host.resourceCount(for: .timer) == 0,
           "a missed final frame keeps verified movement and releases all leases")

    press(0)
    flags = shift; pointer = drop; frame = initial.offsetBy(dx: drop.x - down.x, dy: 0)
    signal?(.refresh)
    expect(surfaces.activeTokenCount == 1, "Shift recovered by resync outranks an unarmed shake")
    canResolve = false; release(); canResolve = true
    expect(commits == [edge] && surfaces.activeTokenCount == 0,
           "an unresolved release cannot silently fall back to the original display")

    press(0)
    drag(point(260), reported: .zero)
    for delta: CGFloat in [220, 260, 220] { drag(point(delta)) }
    expect(claims == 1 && surfaces.activeTokenCount == 1, "a real shake lease presents the same panel")
    drag(drop); release()
    expect(commits == [edge, edge] && surfaces.activeTokenCount == 0 && host.resourceCount(for: .timer) == 0,
           "Shake accepts the same inclusive 8–52pt boundaries as Shift instead of CGRect's half-open edge")

    func queueDrop() {
        press(shift); drag(drop)
        readiness = .busy
        release()
        expect(move == nil && surfaces.activeTokenCount == 0 && host.resourceCount(for: .timer) == 1,
               "a busy PID retires pointer and preview immediately, retaining one read-only timer")
    }

    queueDrop()
    flags = 0
    signal?(.input(.flagsChanged(56, 0, now), 0))
    readiness = .ready
    expect(waitFor { commits.count == 3 } && host.resourceCount(for: .timer) == 0,
           "an idle lane after release accepts exactly that drop, even if Shift has since gone up")
    release()
    expect(commits == [edge, edge, edge], "the lock recheck never repeats the write")

    for reason in ["movement", "generation", "topology", "next press", "escape", "other modifier", "busy"] {
        let before = readinessChecks
        queueDrop()
        switch reason {
        case "movement": frame.origin.x += 10; readiness = .ready
        case "generation": readiness = .invalidated
        case "topology": NotificationCenter.default.post(name: DisplayEnvironment.willChangeTopology, object: nil)
        case "next press": press(0); signal?(.input(.keyDown(53, 0, now), 0))
        case "escape": signal?(.input(.keyDown(53, flags, now), flags))
        case "other modifier": flags = 0; signal?(.input(.flagsChanged(58, 0, now), 0))
        default: break
        }
        expect(waitFor { host.resourceCount(for: .timer) == 0 } && commits.count == 3 && move == nil,
               "\(reason) does not permit a stale or unbounded delayed drop")
        if reason == "busy" {
            expect((2...4).contains(readinessChecks - before), "lane rechecks stop at the third absolute deadline")
        }
    }
    press(shift); drag(drop); frame = .zero; readiness = .busy
    release()
    expect(host.resourceCount(for: .timer) == 0 && commits.count == 3,
           "a delayed drop requires fresh exact-window geometry at release")
    readiness = .ready

    for cancel in ["topology", "escape", "shift-up", "shutdown"] {
        press(shift); drag(drop, reported: initial)
        expect(host.resourceCount(for: .timer) == 1, "an unchanged frame has one bounded motion recheck")
        switch cancel {
        case "topology": NotificationCenter.default.post(name: DisplayEnvironment.willChangeTopology, object: nil)
        case "escape": signal?(.input(.keyDown(53, shift, now), shift))
        case "shift-up": flags = 0; signal?(.input(.flagsChanged(56, 0, now), 0))
        default: host.shutdown()
        }
        frame = initial.offsetBy(dx: drop.x - down.x, dy: 0)
        release()
        expect(host.resourceCount(for: .timer) == 0 && move == nil && surfaces.activeTokenCount == 0 &&
               commits == [edge, edge, edge], "\(cancel) cannot revive a late geometry sample")
    }
}
