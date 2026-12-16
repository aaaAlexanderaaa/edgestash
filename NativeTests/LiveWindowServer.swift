import AppKit
import ApplicationServices
import EdgeStashLogic

@_silgen_name("ESWindowSpaceMembership")
private func membership(_ window: UInt32, _ space: UInt64) -> Int32
@_silgen_name("ESMoveWindowToSpace")
private func move(_ window: UInt32, _ space: UInt64) -> Bool

/// The same test executable runs a second AppKit event loop. Only the helper's
/// disposable window can receive writes; no titles, user events or pixels.
@MainActor enum LiveWindowServer {
    static let helperArgument = "--edgestash-window-helper"

    /// Exercise both normal AppKit clamping and an app that permits parking.
    final class ProbeWindow: NSWindow {
        var allowOffscreen = false
        override func constrainFrameRect(_ rect: NSRect, to screen: NSScreen?) -> NSRect {
            allowOffscreen ? rect : super.constrainFrameRect(rect, to: screen)
        }
    }

    static func runHelper() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard let value = CommandLine.arguments.last, let display = UInt32(value),
              let screen = NSScreen.screens.first(where: { DisplayCatalog.displayID(for: $0) == display }) else { exit(2) }
        let window = ProbeWindow(contentRect: .init(x: 0, y: 0, width: 240, height: 140),
                                 styleMask: [.titled, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.animationBehavior = .none
        let y = floor(screen.visibleFrame.midY)
        let home = CGPoint(x: screen.visibleFrame.maxX - window.frame.width, y: y)
        window.setFrameOrigin(home)
        DispatchQueue.main.async {
            window.orderBack(nil)
            print(window.windowNumber)
            fflush(stdout)
            DispatchQueue.global().async {
                while let request = readLine() {
                    DispatchQueue.main.async {
                        switch request {
                        case "clamp", "park", "lip":
                            window.allowOffscreen = request != "clamp"
                            window.setFrameOrigin(.init(x: screen.frame.maxX - (request == "lip" ? 40 : 0), y: y))
                            print(NSStringFromRect(window.frame))
                            fflush(stdout)
                        case "home":
                            window.allowOffscreen = false
                            window.setFrameOrigin(home)
                            window.animationBehavior = .default
                        case "hide": window.miniaturize(nil)
                        case "restore": window.deminiaturize(nil)
                        case "state":
                            print(window.isMiniaturized ? "minimized" : window.isVisible ? "visible" : "changing")
                            fflush(stdout)
                        default: break
                        }
                    }
                }
                DispatchQueue.main.async { window.close(); exit(0) }
            }
        }
        app.run()
    }

    static func wait(seconds: TimeInterval = 2, until condition: () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if condition() { return true }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ProcessInfo.processInfo.systemUptime < deadline
        return condition()
    }

    @MainActor private final class Helper {
        let process = Process()
        private let commands = Pipe()
        private let replies = Pipe()

        func start(on display: CGDirectDisplayID) throws {
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = [helperArgument, String(display)]
            process.standardInput = commands
            process.standardOutput = replies
            try process.run()
        }

        func stop() -> Bool {
            try? commands.fileHandleForWriting.close()
            if !wait(until: { !process.isRunning }) {
                process.terminate()
                _ = wait { !process.isRunning }
                return false
            }
            return process.terminationReason == .exit && process.terminationStatus == 0
        }

        func send(_ command: String) {
            guard process.isRunning else { return }
            try? commands.fileHandleForWriting.write(contentsOf: Data("\(command)\n".utf8))
        }

        // One short flushed reply per request. A crashed or stalled helper
        // must fail this check instead of hanging the native test suite.
        func reply() -> String? {
            let file = replies.fileHandleForReading
            var descriptor = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard wait(until: { poll(&descriptor, 1, 0) > 0 }), descriptor.revents & Int16(POLLIN) != 0 else { return nil }
            return String(data: file.availableData, encoding: .utf8)?.trimmingCharacters(in: .newlines)
        }

        func reports(_ state: String) -> Bool {
            send("state")
            return reply() == state
        }
    }

    static func check(expect: @escaping (Bool, String) -> Void) throws {
        let screens = NSScreen.screens
        let displays = DisplayCatalog.adjacencyGeometries(screens: screens)
        let height = DisplayCatalog.primaryHeight(screens: screens)
        for (screen, display) in zip(screens, displays) {
            let full = StashGeometryPolicy.cgRect(fromAppKit: screen.frame, primaryHeight: height)
            let visible = StashGeometryPolicy.cgRect(fromAppKit: screen.visibleFrame, primaryHeight: height)
            expect(WindowRecoveryPolicy.framesMatch(display.frame, full)
                   && WindowRecoveryPolicy.framesMatch(display.visibleFrame, visible),
                   "live display and usable bounds agree across Quartz and AppKit")
        }
        print("WindowServer: \(screens.count) display(s); negative X/Y window bounds checked separately")
        if displays.count < 3 || !displays.contains(where: { $0.frame.minX < 0 })
            || !displays.contains(where: { $0.frame.minY < 0 }) {
            print("blocked: physical staggered three-display layout with negative X and Y not present")
        }

        guard let home = displays.max(by: { $0.frame.maxX < $1.frame.maxX }),
              let screen = DisplayCatalog.screen(withID: home.id),
              let display = DisplayCatalog.displayID(for: screen) else {
            expect(false, "resolve the helper's physical display")
            return
        }
        let helper = Helper()
        try helper.start(on: display)
        defer { expect(helper.stop(), "helper exits when its command pipe closes") }
        let pid = helper.process.processIdentifier
        guard let line = helper.reply(), let id = UInt32(line), id > 0, pid > 0, pid != getpid(),
              wait(until: { StashSurface.onScreenBounds(windowID: id, pid: pid) != nil
                  && StashSurface.belongsToProcess(windowID: id, pid: pid) }),
              let initial = StashSurface.recoverySurface(windowID: id, pid: pid)?.alpha else {
            expect(false, "resolve the live helper window by its own process and number")
            return
        }
        // The single-window query can still return a zero or pre-move frame
        // after ownership and the on-screen inventory are already readable.
        func place(_ request: String) -> CGRect? {
            helper.send(request)
            guard let reply = helper.reply() else { return nil }
            let expected = StashGeometryPolicy.cgRect(fromAppKit: NSRectFromString(reply), primaryHeight: height)
            guard wait(until: {
                guard let frame = StashSurface.windowBounds(windowID: id, pid: pid) else { return false }
                return WindowRecoveryPolicy.framesMatch(frame, expected)
            }) else { return nil }
            return StashSurface.windowBounds(windowID: id, pid: pid)
        }
        guard let constrained = place("clamp") else {
            expect(false, "read the standard AppKit placement on the far edge")
            return
        }
        let natural = WindowRecoveryPolicy.visibleOverlapWidth(of: constrained, on: home.frame)
        guard let frame = abs(natural - 40) <= 1 ? constrained : place("lip") else {
            expect(false, "the live helper reaches its 40pt lip")
            return
        }
        let overlap = WindowRecoveryPolicy.visibleOverlapWidth(of: frame, on: home.frame)
        func usableLanding(_ frame: CGRect) -> Bool {
            RescueMatching.hasUsablePlacement(frame, on: home.visibleFrame)
        }
        func onScreen() -> Bool? {
            StashSurface.onScreenWindows()?.contains { $0.windowID == id && $0.pid == pid }
        }
        expect(abs(overlap - 40) <= 1 && !usableLanding(frame) && initial >= 0.99
            && onScreen() == true
            && !StashSurface.belongsToProcess(windowID: id, pid: getpid())
            && StashSurface.windowBounds(windowID: id, pid: getpid()) == nil,
               "read the foreign 40pt lip, not a same-number window of this process")
        let wrote = StashSurface.setAlpha(windowID: id, alpha: 0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.08))
        guard let surface = StashSurface.recoverySurface(windowID: id, pid: pid),
              let observed = surface.alpha, let actual = surface.frame,
              WindowRecoveryPolicy.framesMatch(actual, frame) else {
            expect(false, "read foreign opacity and settled bounds together")
            return
        }
        let reason = OuterParkPolicy.classifyFailure(observedFrame: actual,
            expectedFrame: CGRect(x: home.frame.maxX, y: frame.minY, width: frame.width, height: frame.height),
            displayFrame: home.frame, otherDisplayFrames: displays.filter { $0.id != home.id }.map(\.frame),
            edge: .right, alphaSet: wrote, observedAlpha: observed)
        expect(reason == (!wrote ? .alphaWriteFailed : observed > 0.01 ? .alphaIneffective : nil),
               "a successful foreign alpha call cannot hide a still-opaque 40pt lip")
        print("Foreign window: AppKit clamp=\(natural), tested overlap=\(overlap), alpha(0) acknowledged=\(wrote), observed=\(observed)")
        _ = StashSurface.setAlpha(windowID: id, alpha: 1)
        expect(wait { (StashSurface.recoverySurface(windowID: id, pid: pid)?.alpha ?? 0) >= 0.99 },
               "foreign helper is opaque before minimizing")

        let spaces = DisplaySpaceTransport.shared
        let availability = spaces.availability(for: display)
        guard spaces.isAvailable, case let .ready(space) = availability else {
            if spaces.isAvailable { expect(availability == .disabledFullScreen, "resolve current display Space type") }
            print("blocked: no ordinary user Space with supported display transport on the helper display")
            return
        }
        expect(membership(UInt32(Int32.max), space) == -1, "empty SkyLight membership is unknown, not a migration target")
        func confirms(_ target: CGDirectDisplayID, _ destination: UInt64) -> Bool {
            spaces.confirmsDestination(windowID: id, displayID: target, targetSpaceID: destination)
        }
        guard let parked = place("park"), !usableLanding(parked),
              WindowRecoveryPolicy.visibleOverlapWidth(of: parked, on: home.frame) <= 0.5,
              wait(until: {
                  guard let listed = StashSurface.onScreenBounds(windowID: id, pid: pid) else { return false }
                  return WindowRecoveryPolicy.framesMatch(parked, listed) && confirms(display, space)
              }) else {
            expect(false, "zero-overlap parking retains a readable frame and current-Space marker identity")
            return
        }
        helper.send("home")
        guard wait(until: {
            guard let frame = StashSurface.windowBounds(windowID: id, pid: pid) else { return false }
            return usableLanding(frame) && confirms(display, space)
        }) else {
            expect(false, "return the same helper to its display before minimizing")
            return
        }
        helper.send("hide")
        guard wait(until: { helper.reports("minimized") && onScreen() == false }),
              StashSurface.belongsToProcess(windowID: id, pid: pid), confirms(display, space) else {
            expect(false, "actual NSWindow minimization preserves cross-process ownership and membership")
            return
        }
        let inventory = StashSurface.allWindows()?.first { $0.windowID == id && $0.pid == pid }
        let single = StashSurface.recoverySurface(windowID: id, pid: pid)
        expect(inventory?.alpha != nil && inventory?.alpha == single?.alpha,
               "the recovery inventory retains the minimized helper's owner and opacity for rebinding")
        print("Minimized window: on-screen=false, inventory alpha=\(inventory?.alpha ?? -1), single alpha=\(single?.alpha ?? -1)")

        func prepare(_ target: CGDirectDisplayID, _ destination: UInt64) -> Bool {
            guard helper.reports("minimized"), StashSurface.belongsToProcess(windowID: id, pid: pid),
                  spaces.availability(for: target) == .ready(spaceID: destination) else { return false }
            var result: Result<UInt64, DisplaySpacePreparationError>?
            spaces.prepareMinimizedWindow(windowID: id, for: target) { result = $0 }
            return wait { result != nil } && (try? result?.get()) == destination
                && confirms(target, destination) && helper.reports("minimized")
        }
        guard prepare(display, space) else {
            expect(false, "same-Space preparation confirms a real minimized helper without restoring it")
            return
        }
        let other = screens.compactMap { screen -> (CGDirectDisplayID, UInt64)? in
            guard let target = DisplayCatalog.displayID(for: screen), target != display,
                  case let .ready(destination) = spaces.availability(for: target), destination != space,
                  membership(id, destination) == 0 else { return nil }
            return (target, destination)
        }.first
        if let (target, destination) = other {
            guard prepare(target, destination), membership(id, space) == 0, prepare(display, space) else {
                expect(false, "a real minimized helper migrates out and back without switching display Spaces")
                return
            }
            print("SkyLight: minimized cross-display round trip confirmed")
        } else {
            guard StashSurface.belongsToProcess(windowID: id, pid: pid), confirms(display, space),
                  move(id, space), prepare(display, space) else {
                expect(false, "same-Space bridge operation and membership readback")
                return
            }
            print("SkyLight: minimized same-Space operation confirmed; blocked: no second distinct ordinary display Space")
        }
        guard confirms(display, space), helper.reports("minimized") else {
            expect(false, "confirm the original destination again immediately before restoring")
            return
        }
        helper.send("restore")
        guard wait(until: {
            guard helper.reports("visible"), onScreen() == true, confirms(display, space),
                  let surface = StashSurface.recoverySurface(windowID: id, pid: pid),
                  let frame = surface.frame else { return false }
            return usableLanding(frame) && (surface.alpha ?? 0) >= 0.99
        }) else {
            expect(false, "the restored helper has a usable opaque landing on its original Space")
            return
        }
        guard AccessibilityGrant.isTrusted(prompt: false) else {
            print("blocked: native test executable lacks Accessibility trust for cross-process AX")
            return
        }
        checkAX(pid: pid, id: id, expect: expect)
    }

    private static func checkAX(pid: pid_t, id: UInt32, expect: (Bool, String) -> Void) {
        let control = PlatformServices.live.control
        let app = AXUIElementCreateApplication(pid)
        guard let process = NSRunningApplication(processIdentifier: pid),
              let window = control.windowsResult(of: app).value?.first(where: { control.windowID(of: $0) == id }),
              StashSurface.belongsToProcess(windowID: id, pid: pid), control.isStandardWindow(window),
              control.isMinimized(window) == false, control.canSetMinimized(window) else {
            expect(false, "discover the helper's exact standard AX window")
            return
        }
        let session = StashSession(application: process, appElement: app, windowElement: window, windowID: id,
            bundleID: "test.edgestash.helper", interactsWithWorkspace: false)
        defer { if session.isManaged { session.releaseToDesktop() } }
        func hidden() -> Bool {
            guard let minimized = control.isMinimized(window),
                  let surface = StashSurface.recoverySurface(windowID: id, pid: pid) else { return false }
            if session.presentation == .systemMinimize { return minimized }
            guard !minimized, let frame = surface.frame, let alpha = surface.alpha else { return false }
            return DisplayCatalog.adjacencyGeometries().allSatisfy {
                WindowRecoveryPolicy.visibleOverlapWidth(of: frame, on: $0.frame) <= 0.5
                    || ($0.id == session.displayID && alpha <= 0.01)
            }
        }
        func settled(_ state: WindowVisualState) -> Bool {
            var next = ProcessInfo.processInfo.systemUptime + 0.5
            return wait(seconds: 3) {
                if ProcessInfo.processInfo.systemUptime >= next {
                    session.reconcileMinimized()
                    next += 0.5
                }
                return session.visualState == state && !session.busy && !session.hasPendingWriteConfirmation
            }
        }
        guard session.captureNearestAllowed() else { expect(false, "AX shortcut capture accepted"); return }
        for cycle in 1...2 {
            guard settled(.stashed), hidden(), session.marker.isVisible,
                  session.marker.contentView?.accessibilityPerformPress() == true else {
                expect(false, "AX capture retains a reachable rail in cycle \(cycle)")
                return
            }
            guard settled(.peeking),
                  let actual = control.frame(of: window), let expected = session.restoreFrame,
                  WindowRecoveryPolicy.framesMatch(actual, expected),
                  session.rescue.isVisiblyRestored(window, windowID: id, pid: pid,
                                                    on: DisplayCatalog.adjacencyGeometries()) else {
                expect(false, "marker reveal restores the same AX window in cycle \(cycle)")
                return
            }
            if cycle == 1 {
                expect(session.marker.contentView?.accessibilityPerformPress() == true, "recollapse through the same rail")
            }
        }
        session.releaseToDesktop()
        expect(session.isIdle && !RescueJournalStore.shared.records.contains {
            $0.subject.processID == pid && $0.subject.windowNumber == id
        }, "desktop release clears only the settled helper rescue")
    }
}
