import AppKit
import ApplicationServices
import EdgeStashLogic

/// One foreground choice per engine. The identity of this object also
/// invalidates any delayed readback when the next command takes over.
final class RevealFocusClaim {
    let sessionID: String
    let binding: UInt
    let issuedAt: TimeInterval
    let front: NSRunningApplication?

    init(session: StashSession, front: NSRunningApplication?) {
        sessionID = session.mergeID
        binding = session.windowBindingGeneration
        issuedAt = session.services.clock.uptime
        self.front = front
    }
}

/// Each stash owns its return target. The workspace observation is shared so a
/// Dock activation that arrived before the reveal still has a previous app.
final class StashFocusReturn {
    private static var lastActive: NSRunningApplication?
    private static var previousActive: NSRunningApplication?
    private static weak var owner: StashFocusReturn?
    private let source: NSRunningApplication
    private let ownsWindow: (AXUIElement) -> Bool
    private var tickets = FocusReturnCoordinator()
    private var target: NSRunningApplication?

    init(source: NSRunningApplication, ownsWindow: @escaping (AXUIElement) -> Bool) {
        self.source = source
        self.ownsWindow = ownsWindow
    }

    func beginOperation() {
        if Self.owner !== self { Self.owner?.cancel(); Self.owner = self }
        tickets.beginOperation()
    }

    func cancel() {
        tickets.cancel()
        target = nil
        if Self.owner === self { Self.owner = nil }
    }

    func schedule(phase: StashSessionPhase) -> FocusReturnTicket? { tickets.schedule(phase: phase) }
    func consume(_ ticket: FocusReturnTicket, phase: StashSessionPhase, busy: Bool) -> Bool {
        tickets.consume(ticket, phase: phase, busy: busy)
    }

    static func noteFocusedWindow(_ window: AXUIElement, in app: NSRunningApplication) {
        guard let owner, owner.source.isEqual(app), !owner.ownsWindow(window) else { return }
        owner.cancel()
    }

    static func noteActivation(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, !app.isTerminated,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              lastActive?.isEqual(app) != true else { return }
        previousActive = lastActive
        lastActive = app
    }

    static func reset() { owner?.cancel(); lastActive = nil; previousActive = nil }

    func rememberPreviousApp() {
        target = [NSWorkspace.shared.frontmostApplication, Self.lastActive, Self.previousActive]
            .compactMap { $0 }.first {
                !$0.isEqual(source) && !$0.isTerminated && !$0.isHidden && $0.activationPolicy == .regular
                    && $0.bundleIdentifier != Bundle.main.bundleIdentifier
            }
    }

    func mayReturnFocus(frontmost: NSRunningApplication?, settingsIsKey: Bool) -> Bool {
        guard !source.isTerminated, let frontmost, !frontmost.isTerminated else { return false }
        return FocusReturnPolicy.shouldReturnFocus(settingsIsKey: settingsIsKey,
            sourceIsFrontmost: frontmost.processIdentifier == getpid() || frontmost.isEqual(source))
    }

    func release(settingsIsKey: Bool, collapsedManagedPIDs: Set<pid_t>) {
        guard Self.owner === self else { return }
        let preferred = target
        cancel()
        func canStillReturn() -> Bool {
            mayReturnFocus(frontmost: NSWorkspace.shared.frontmostApplication, settingsIsKey: settingsIsKey)
        }
        guard canStillReturn() else { return }

        func activate(_ app: NSRunningApplication) -> Bool {
            guard !app.isTerminated, !app.isHidden, app.activationPolicy == .regular,
                  FocusReturnPolicy.isEligibleTarget(candidateBundleID: app.bundleIdentifier,
                    selfBundleID: Bundle.main.bundleIdentifier, candidatePID: app.processIdentifier,
                    sourcePID: source.processIdentifier,
                    candidateIsCollapsedManaged: collapsedManagedPIDs.contains(app.processIdentifier)),
                  canStillReturn() else { return false }
            return app.activate()
        }

        if let preferred, !preferred.isTerminated,
           NSRunningApplication(processIdentifier: preferred.processIdentifier)?.isEqual(preferred) == true,
           activate(preferred) { return }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let sourceIndex = list.firstIndex { ($0[kCGWindowOwnerPID as String] as? pid_t) == source.processIdentifier }
        var tried: Set<pid_t> = [source.processIdentifier]
        for info in list.dropFirst((sourceIndex ?? -1) + 1) {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, tried.insert(pid).inserted,
                  let app = NSRunningApplication(processIdentifier: pid) else { continue }
            if activate(app) { return }
        }
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            _ = activate(finder)
        }
    }
}
