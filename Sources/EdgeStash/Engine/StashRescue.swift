import AppKit
import ApplicationServices
import Darwin
import EdgeStashLogic

/// Log-friendly reasons a recovery pass ran.
enum RescueTrigger {
    static let appLaunch = "launch"
    static let trustRegained = "trust.regained"
}

struct StashRescue {
    var services: PlatformServices = .live
    var records: () -> [RescueDossier] = { RescueJournalStore.shared.records }
    var remove: (RescueDossier) -> Bool = { RescueJournalStore.shared.remove($0) }
    var save: (RescueDossier, RescueDossier?) -> Bool = { RescueJournalStore.shared.upsert($0, replacing: $1) }
    var displays: () -> [DisplayGeometry] = { DisplayCatalog.adjacencyGeometries() }
    var isTrusted: () -> Bool = { AccessibilityGrant.isTrusted(prompt: false) }
    var runningApps: () -> [NSRunningApplication] = { NSWorkspace.shared.runningApplications }
    var application: (pid_t) -> NSRunningApplication? = { NSRunningApplication(processIdentifier: $0) }
    var axApplication: (pid_t) -> AXUIElement = AXUIElementCreateApplication
    var processExists: (pid_t) -> Bool? = { pid in
        guard pid > 0 else { return nil }
        if kill(pid, 0) == 0 || errno == EPERM { return true }
        return errno == ESRCH ? false : nil
    }

    struct Deferred {
        struct Match {
            let app: NSRunningApplication
            let windowID: UInt32
        }

        // No desktop: wait for enumeration. An accepted write instead keeps
        // a bounded readback ticket and the exact AX element that received it.
        struct Readback {
            let element: AXUIElement
            var display: DisplayGeometry
            var scatter: Bool
            let alphaRestored: Bool
            var placement: CGRect?
            var confirmation: WindowWriteConfirmation
        }

        let dossier: RescueDossier
        var match: Match? = nil
        var readback: Readback? = nil
    }

    @discardableResult
    func persist(session: StashSession) -> Bool {
        guard let windowID = session.windowID,
              let visible = session.rescueVisibleFrame,
              let display = session.rescueDisplayFrame,
              let edge = session.edge else {
            return false
        }
        let rest = StashGeometryPolicy.expandedOrigin(
            edge: edge,
            frame: visible,
            display: display,
            lockedWidth: visible.width
        )
        let dossier = RescueDossier(
            subject: RescuedSubject(bundleID: session.bundleID, processID: session.pid, windowNumber: windowID),
            placement: RescuedPlacement(edge: edge.rawValue, frame: StoredGeometry(visible), display: StoredGeometry(display)),
            landing: StoredGeometry(rest),
            recordedAt: services.clock.now
        )
        guard save(dossier, session.savedRescue ?? recordedMatch(for: session)) else { return false }
        session.savedRescue = dossier
        return true
    }

    private func recordedMatch(for session: StashSession) -> RescueDossier? {
        records().first { record in
            let subject = record.subject
            return subject.processID == session.pid && subject.windowNumber == session.windowID
                && RescueMatching.recordedProcessIsStillSame(bundleMatches: subject.bundleID == session.bundleID,
                    launchedAt: session.processLaunchDate, recordedAt: record.recordedAt)
        }
    }

    func clear(session: StashSession, confirmedGone: Bool = false) -> Bool {
        guard let record = session.savedRescue ?? (confirmedGone ? recordedMatch(for: session) : nil),
              remove(record) else { return false }
        session.savedRescue = nil
        return true
    }

    /// Before the engine starts without trust only opacity can be restored.
    @discardableResult
    static func recoverPending(
        reason: String,
        subjectBundleID: String? = nil,
        liveHolds: [SessionLifecyclePolicy.LiveRescueHold] = [],
        resuming deferred: [Deferred]? = nil
    ) -> [Deferred] {
        StashRescue().recoverPending(reason: reason, subjectBundleID: subjectBundleID,
                                     liveHolds: liveHolds, resuming: deferred)
    }

    @discardableResult
    func recoverPending(
        reason: String,
        subjectBundleID: String? = nil,
        liveHolds: [SessionLifecyclePolicy.LiveRescueHold] = [],
        resuming deferred: [Deferred]? = nil
    ) -> [Deferred] {
        let records = records()
        func includes(_ record: RescueDossier) -> Bool {
            (subjectBundleID == nil || record.subject.bundleID == subjectBundleID)
                && (deferred?.contains { $0.dossier == record } ?? true)
        }
        guard records.contains(where: includes) else { return [] }

        if !isTrusted() {
            guard deferred == nil else { return [] }
            let eligible = records.filter(includes)
            for dossier in eligible {
                guard SessionLifecyclePolicy.shouldRestoreRescueRecord(
                    processID: dossier.subject.processID,
                    windowNumber: dossier.subject.windowNumber,
                    liveHolds: liveHolds
                ) else {
                    continue
                }
                if recordedProcessIsStillSame(dossier), services.surface.belongsToProcess(
                    windowID: dossier.subject.windowNumber, pid: dossier.subject.processID
                ) {
                    _ = services.surface.setAlpha(windowID: dossier.subject.windowNumber, alpha: 1)
                }
            }
            NSLog("[EdgeStash] rescue \(reason): AX untrusted, alpha-only for \(eligible.count) dossier(s)")
            return []
        }

        // Keep every pending slot in the layout. Only the requested app is
        // touched on relaunch; its windows retain their original scatter slots.
        let queue = records.sorted { $0.recordedAt < $1.recordedAt }
        let desktop = RescueDesktop(displays())
        lazy var apps = runningApps()
        var pending: [Deferred] = []
        for dossier in queue {
            let home = RescueMatching.display(for: dossier.placement.display.rect, in: desktop.displays)
            // Reserve even another app's slot. A scoped relaunch must not shift
            // the remaining windows, and a small first window cannot size the rest.
            let key = ScreenSetWindowKey(windowNumber: dossier.subject.windowNumber, bundleID: dossier.subject.bundleID)
            let slot = home == nil ? dossier.placement.frame.rect.flatMap { desktop.fallback(for: key, size: $0.size) } : nil
            guard includes(dossier) else { continue }
            let prior = deferred?.first { $0.dossier == dossier }
            if let prior, var readback = prior.readback, let match = prior.match {
                let pid = match.app.processIdentifier
                guard !match.app.isTerminated, !match.app.isHidden, application(pid)?.isEqual(match.app) == true,
                      SessionLifecyclePolicy.shouldRestoreRescueRecord(processID: dossier.subject.processID,
                          windowNumber: dossier.subject.windowNumber, liveHolds: liveHolds),
                      SessionLifecyclePolicy.shouldRestoreRescueRecord(processID: pid, windowNumber: match.windowID,
                          liveHolds: liveHolds),
                      !hasNewOwner(of: match, excluding: dossier, records: records) else { continue }
                if !desktop.displays.contains(readback.display) {
                    // Only an unsubmitted landing can move to a new display.
                    // Never replay a frame write just because the topology changed.
                    guard let display = home ?? slot?.display else {
                        if desktop.displays.isEmpty { pending.append(Deferred(dossier: dossier, match: match)) }
                        continue
                    }
                    if isVisiblyRestored(readback.element, windowID: match.windowID, pid: pid, on: desktop.displays) {
                        _ = remove(dossier)
                        continue
                    }
                    guard let previous = readback.placement else { continue }
                    readback.display = display
                    readback.scatter = slot != nil
                    readback.placement = landing(dossier, fallback: previous.size, on: display, origin: slot?.origin)
                }
                if let next = advance(dossier, match: match, readback: readback) { pending.append(next) }
                continue
            }
            guard let window = target(for: dossier, desktop: desktop, liveHolds: liveHolds, records: records, apps: apps,
                                      verifiedMatch: prior?.match) else {
                if desktop.displays.isEmpty { pending.append(prior ?? Deferred(dossier: dossier)) }
                continue
            }
            if let next = recover(dossier, window: window, on: home ?? slot?.display, scatterOrigin: slot?.origin,
                                  returningDesktop: prior?.match == nil ? [] : desktop.displays) {
                pending.append(next)
            }
        }
        return pending
    }

    private func recover(_ dossier: RescueDossier, window: Window, on display: DisplayGeometry?,
                         scatterOrigin: CGPoint?, returningDesktop: [DisplayGeometry]) -> Deferred? {
        let (app, element, windowID, frame) = window
        let match = Deferred.Match(app: app, windowID: windowID)
        // A user may already have placed the window while the desktop was returning.
        if isVisiblyRestored(element, windowID: windowID, pid: app.processIdentifier, on: returningDesktop) {
            _ = remove(dossier)
            return nil
        }
        guard !app.isTerminated, services.surface.belongsToProcess(windowID: windowID, pid: app.processIdentifier) else {
            return nil
        }
        let alphaRestored = services.surface.setAlpha(windowID: windowID, alpha: 1)
        let unminimized = services.control.isMinimized(element) == false
            || services.control.requestMinimized(element, false)
            || services.control.isMinimized(element) == false
        guard let display else { return Deferred(dossier: dossier, match: match) }
        guard unminimized else { return nil }
        let placement = landing(dossier, fallback: frame.size, on: display, origin: scatterOrigin)
        let readback = Deferred.Readback(element: element, display: display, scatter: scatterOrigin != nil,
            alphaRestored: alphaRestored, placement: placement, confirmation: WindowWriteConfirmation(now: services.clock.uptime))
        return advance(dossier, match: match, readback: readback)
    }

    private func landing(_ dossier: RescueDossier, fallback: CGSize, on display: DisplayGeometry, origin: CGPoint?) -> CGRect {
        let saved = dossier.placement.frame.rect?.size ?? fallback
        return RescueMatching.landingFrame(
            size: CGSize(width: saved.width > 1 ? saved.width : fallback.width,
                         height: saved.height > 1 ? saved.height : fallback.height),
            edge: DisplayEdge(rawValue: dossier.placement.edge) ?? .right,
            y: dossier.landing.point.y, on: display.visibleFrame, scatterOrigin: origin
        )
    }

    /// Never position from minimized bounds. Submit the landing once, then
    /// wait for its physical result without replaying the AX or opacity writes.
    private func advance(_ dossier: RescueDossier, match: Deferred.Match, readback: Deferred.Readback) -> Deferred? {
        var state = readback
        let pid = match.app.processIdentifier
        let id = match.windowID
        let element = state.element
        func wait() -> Deferred? {
            guard !state.confirmation.hasSettled(now: services.clock.uptime) else {
                StashDiagnostics.recordFailure(category: .recoveryFailed, event: "rescue.confirmation-expired",
                    reason: state.placement == nil ? "visibility" : "deminimize", appBundleID: dossier.subject.bundleID)
                return nil
            }
            return Deferred(dossier: dossier, match: match, readback: state)
        }
        guard services.surface.belongsToProcess(windowID: id, pid: pid),
              services.control.windowID(of: element) == id else { return wait() }
        if let placement = state.placement {
            guard services.control.isMinimized(element) == false,
                  let observed = services.control.frame(of: element) else { return wait() }
            if state.scatter || !RescueMatching.hasUsablePlacement(observed, on: state.display.visibleFrame) {
                guard services.clock.uptime - state.confirmation.startedAt <= SeamSessionDurabilityPolicy.ownedMinimizeSettle
                    else { return wait() }
                let applied = services.control.applyFrame(element, placement)
                guard applied.moved && applied.sized else { return nil }
                state.confirmation = WindowWriteConfirmation(now: services.clock.uptime)
            }
            state.placement = nil
        }
        guard state.alphaRestored else { return nil }
        guard isVisiblyRestored(element, windowID: id, pid: pid, on: [state.display]) else { return wait() }
        _ = remove(dossier)
        return nil
    }

    func isVisiblyRestored(
        _ element: AXUIElement, windowID: UInt32, pid: pid_t, on displays: [DisplayGeometry]
    ) -> Bool {
        guard !displays.isEmpty, services.control.isMinimized(element) == false else { return false }
        return hasOpaqueLanding(element, windowID: windowID, pid: pid, on: displays)
    }

    /// The yellow button may keep a user-minimized slide in the Dock. It
    /// still needs an opaque, usable landing for its eventual system restore.
    func hasOpaqueLanding(
        _ element: AXUIElement, windowID: UInt32, pid: pid_t, on displays: [DisplayGeometry]
    ) -> Bool {
        guard !displays.isEmpty, services.control.windowID(of: element) == windowID,
              let observed = services.control.frame(of: element),
              let surface = services.surface.recoverySurface(windowID: windowID, pid: pid) else { return false }
        return RescueMatching.hasOpaqueLanding(axFrame: observed, surfaceFrame: surface.frame,
                                               alpha: surface.alpha, displays: displays)
    }

    private typealias Window = (app: NSRunningApplication, element: AXUIElement, id: UInt32, frame: CGRect)

    private func target(
        for dossier: RescueDossier, desktop: RescueDesktop, liveHolds: [SessionLifecyclePolicy.LiveRescueHold],
        records: [RescueDossier], apps: [NSRunningApplication], verifiedMatch: Deferred.Match?
    ) -> Window? {
        let subject = dossier.subject
        func available(_ pid: pid_t, _ id: UInt32) -> Bool {
            SessionLifecyclePolicy.shouldRestoreRescueRecord(processID: pid, windowNumber: id, liveHolds: liveHolds)
        }
        guard subject.windowNumber > 0, subject.processID > 0, available(subject.processID, subject.windowNumber) else { return nil }
        if let verifiedMatch {
            let app = verifiedMatch.app
            let pid = app.processIdentifier
            let id = verifiedMatch.windowID
            guard available(pid, id), !app.isTerminated, !app.isHidden,
                  application(pid)?.isEqual(app) == true,
                  services.surface.belongsToProcess(windowID: id, pid: pid),
                  !hasNewOwner(of: verifiedMatch, excluding: dossier, records: records) else { return nil }
            return exactWindow(app, id: id, savedFrame: dossier.placement.frame.rect)
        }

        let pid = subject.processID
        let app = application(pid) ?? apps.first { $0.processIdentifier == pid }
        switch processIdentity(dossier, app: app) {
        case .unknown:
            return nil
        case .original:
            // A different window in the original app is a sibling, not a
            // relaunch candidate. Failed lookups alone cannot prove death.
            guard let app else { return nil }
            let id = subject.windowNumber
            guard services.surface.belongsToProcess(windowID: id, pid: pid) else {
                if services.surface.allWindows()?.contains(where: { $0.windowID == id && $0.pid != pid }) == true {
                    _ = remove(dossier)
                }
                return nil
            }
            if app.isHidden, !app.unhide() { return nil }
            guard !app.isTerminated, services.surface.belongsToProcess(windowID: id, pid: pid) else { return nil }
            guard let exact = exactWindow(app, id: id, savedFrame: dossier.placement.frame.rect) else {
                // A hidden original may not yet export its windows after unhide.
                if !app.isTerminated, services.surface.belongsToProcess(windowID: id, pid: pid) {
                    _ = services.surface.setAlpha(windowID: id, alpha: 1)
                }
                return nil
            }
            return exact
        case .gone:
            let kin = apps.filter { !$0.isTerminated && $0.bundleIdentifier == subject.bundleID }
            guard kin.allSatisfy({ $0.launchDate != nil }) else { return nil }
            let candidates = kin.filter { $0.launchDate.map { $0 > dossier.recordedAt } == true }
            guard let match = locateRelaunch(dossier, in: candidates) else { return nil }
            let owner = match.app.processIdentifier
            guard available(owner, match.id), !match.app.isTerminated, application(owner)?.isEqual(match.app) == true,
                  services.surface.belongsToProcess(windowID: match.id, pid: owner),
                  !records.contains(where: { $0 != dossier && $0.subject.bundleID == subject.bundleID && couldOwn(match, dossier: $0) }),
                  needsRescue(match, on: desktop) else { return nil }
            guard match.app.isHidden else { return match }
            guard match.app.unhide(), !match.app.isTerminated,
                  services.surface.belongsToProcess(windowID: match.id, pid: owner) else { return nil }
            return exactWindow(match.app, id: match.id, savedFrame: match.frame)
        }
    }

    private func hasNewOwner(of match: Deferred.Match, excluding dossier: RescueDossier,
                             records: [RescueDossier]) -> Bool {
        records.contains {
            $0 != dossier && $0.subject.processID == match.app.processIdentifier
                && $0.subject.windowNumber == match.windowID && recordedProcessIsStillSame($0)
        }
    }

    private func exactWindow(_ app: NSRunningApplication, id: UInt32, savedFrame: CGRect?) -> Window? {
        let windows = services.control.windowsResult(of: axApplication(app.processIdentifier)).value ?? []
        let matches = windows.filter { services.control.windowID(of: $0) == id }
        guard matches.count == 1, let element = matches.first,
              services.control.isStandardWindow(element), !app.isTerminated else { return nil }
        if let frame = services.control.frame(of: element) { return (app, element, id, frame) }
        // A minimized window may not publish bounds. Saved geometry is only
        // a landing input; advance() requires a fresh non-minimized AX frame.
        guard let savedFrame, services.control.isMinimized(element) == true else { return nil }
        return (app, element, id, savedFrame)
    }

    // A new display can make the old stashing position usable. Don't adopt
    // an ordinary window there unless it still shows evidence of a hide.
    private func needsRescue(_ window: Window, on desktop: RescueDesktop) -> Bool {
        if window.app.isHidden { return true }
        if desktop.isOffscreenForShapeMatch(window.frame) { return true }
        if services.control.isMinimized(window.element) == true { return true }
        let surface = services.surface.recoverySurface(windowID: window.id, pid: window.app.processIdentifier)
        guard let alpha = surface?.alpha else { return false }
        return alpha < 0.99
    }

    /// A shape match must be unique in both directions: one window for the
    /// dossier, and no other pending dossier that could own that window.
    private func couldOwn(_ window: Window, dossier: RescueDossier) -> Bool {
        let owner = dossier.subject
        if recordedProcessIsStillSame(dossier) {
            return window.app.processIdentifier == owner.processID && window.id == owner.windowNumber
        }
        guard let launched = window.app.launchDate, launched > dossier.recordedAt else { return false }
        guard let frame = dossier.placement.frame.rect, let display = dossier.placement.display.rect else { return false }
        return RescueMatching.resemblesRecordedWindow(frame: window.frame,
            record: .init(windowID: owner.windowNumber, edge: dossier.placement.edge,
                          visibleFrame: frame, displayFrame: display))
    }

    private func processIdentity(_ dossier: RescueDossier, app: NSRunningApplication?) -> RescueMatching.ProcessIdentity {
        RescueMatching.processIdentity(exists: app == nil ? processExists(dossier.subject.processID) : true,
            terminated: app?.isTerminated == true, bundleMatches: app?.bundleIdentifier.map { $0 == dossier.subject.bundleID },
            launchedAt: app?.launchDate, recordedAt: dossier.recordedAt)
    }

    private func recordedProcessIsStillSame(_ dossier: RescueDossier) -> Bool {
        processIdentity(dossier, app: application(dossier.subject.processID)) == .original
    }

    private func locateRelaunch(_ dossier: RescueDossier, in apps: [NSRunningApplication]) -> Window? {
        guard let savedFrame = dossier.placement.frame.rect, let savedDisplay = dossier.placement.display.rect else {
            return nil
        }
        var sightings: [Window] = []
        var complete = true
        for app in apps {
            let appElement = axApplication(app.processIdentifier)
            guard let windows = services.control.windowsResult(of: appElement).value else { complete = false; continue }

            for window in windows {
                guard let subrole = services.control.subrole(of: window) else { complete = false; continue }
                guard subrole == kAXStandardWindowSubrole else { continue }
                guard let id = services.control.windowID(of: window), let frame = services.control.frame(of: window) else {
                    complete = false
                    continue
                }
                sightings.append((app, window, id, frame))
            }
        }
        let verdict = RescueMatching.identify(
            recordedNumber: dossier.subject.windowNumber, recordedEdge: dossier.placement.edge,
            recordedFrame: savedFrame, recordedDisplay: savedDisplay,
            among: sightings.map { .init(windowID: $0.id, frame: $0.frame) },
            allowRecordedNumberMatch: false, inventoryIsComplete: complete
        )
        guard case let .matched(id) = verdict else { return nil }
        return sightings.first { $0.id == id }
    }
}
