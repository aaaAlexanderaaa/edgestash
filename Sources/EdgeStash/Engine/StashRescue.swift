import AppKit
import ApplicationServices
import EdgeStashLogic

/// Log-friendly reasons a recovery pass ran.
enum RescueTrigger {
    static let appLaunch = "launch"
    static let trustRegained = "trust.regained"
}

struct StashRescue {
    var services: PlatformServices = .live
    var records: () -> [RescueDossier] = { Preferences.shared.rescueDossiers }
    var remove: (pid_t, UInt32) -> Void = { Preferences.shared.removeRescueDossier(processID: $0, windowNumber: $1) }
    var save: (RescueDossier) -> Bool = { dossier in
        guard Preferences.shared.upsertRescueDossier(dossier) else { return false }
        Preferences.shared.addGhostedWindowID(pid: dossier.subject.processID, windowID: dossier.subject.windowNumber)
        return true
    }
    var displays: () -> [DisplayGeometry] = { DisplayCatalog.adjacencyGeometries() }
    var isTrusted: () -> Bool = { AccessibilityGrant.isTrusted(prompt: false) }
    var runningApps: () -> [NSRunningApplication] = { NSWorkspace.shared.runningApplications }
    var application: (pid_t) -> NSRunningApplication? = { NSRunningApplication(processIdentifier: $0) }
    var axApplication: (pid_t) -> AXUIElement = AXUIElementCreateApplication

    struct Deferred {
        struct Match {
            let app: NSRunningApplication
            let windowID: UInt32
        }

        let dossier: RescueDossier
        var match: Match? = nil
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
        return save(
            RescueDossier(
                subject: RescuedSubject(
                    bundleID: session.bundleID,
                    processID: session.pid,
                    windowNumber: windowID
                ),
                placement: RescuedPlacement(
                    edge: edge.rawValue,
                    frame: StoredGeometry(visible),
                    display: StoredGeometry(display)
                ),
                landing: StoredGeometry(rest),
                recordedAt: services.clock.now
            )
        )
    }

    func clear(processID: pid_t, windowNumber: UInt32?) {
        guard let windowNumber else { return }
        remove(processID, windowNumber)
    }

    /// An empty desktop leaves these records for one retry after screen enumeration settles.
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
        var pending: [Deferred] = []
        for dossier in queue {
            let home = RescueMatching.display(for: dossier.placement.display.rect, in: desktop.displays)
            // Reserve even another app's slot. A scoped relaunch must not shift
            // the remaining windows, and a small first window cannot size the rest.
            let key = ScreenSetWindowKey(windowNumber: dossier.subject.windowNumber, bundleID: dossier.subject.bundleID)
            let slot = home == nil ? dossier.placement.frame.rect.flatMap { desktop.fallback(for: key, size: $0.size) } : nil
            guard includes(dossier) else { continue }
            let prior = deferred?.first { $0.dossier == dossier }
            let match = recover(dossier, on: home ?? slot?.display, desktop: desktop, liveHolds: liveHolds,
                                records: records, resuming: prior, scatterOrigin: slot?.origin)
            if desktop.displays.isEmpty {
                pending.append(Deferred(dossier: dossier, match: match ?? prior?.match))
            }
        }
        return pending
    }

    private func recover(
        _ dossier: RescueDossier, on display: DisplayGeometry?, desktop: RescueDesktop,
        liveHolds: [SessionLifecyclePolicy.LiveRescueHold], records: [RescueDossier],
        resuming prior: Deferred?, scatterOrigin: CGPoint?
    ) -> Deferred.Match? {
        guard let target = target(for: dossier, desktop: desktop, liveHolds: liveHolds, records: records,
                                  verifiedMatch: prior?.match) else { return nil }
        let (app, element, windowID, frame) = target
        let pid = app.processIdentifier
        // A user may have already placed the window while the desktop was returning.
        if prior != nil, desktop.contains(frame),
           isVisiblyRestored(element, windowID: windowID, pid: pid, on: desktop.displays) {
            remove(dossier.subject.processID, dossier.subject.windowNumber)
            return nil
        }
        let alphaRestored = services.surface.setAlpha(windowID: windowID, alpha: 1)
        let unminimized: Bool
        if services.control.isMinimized(element) == false {
            unminimized = true
        } else {
            unminimized = services.control.setMinimized(element, false)
        }
        // WindowServer may be reconfiguring displays. Undo the hide above,
        // but keep the dossier until there is a usable landing to confirm.
        guard let display else { return Deferred.Match(app: app, windowID: windowID) }
        // Minimized seam windows keep their on-desktop frame and alpha can fail
        // to restore, so check both before clearing the rescue record.
        let alreadyPlaced = scatterOrigin == nil && RescueMatching.hasUsablePlacement(frame, on: display.visibleFrame)
        let savedSize = dossier.placement.frame.rect?.size ?? frame.size
        let placement = RescueMatching.landingFrame(
            size: CGSize(width: savedSize.width > 1 ? savedSize.width : frame.width,
                         height: savedSize.height > 1 ? savedSize.height : frame.height),
            edge: DisplayEdge(rawValue: dossier.placement.edge) ?? .right,
            y: dossier.landing.point.y, on: display.visibleFrame, scatterOrigin: scatterOrigin
        )
        let applied = alreadyPlaced ? (sized: true, moved: true) : services.control.applyFrame(element, placement)
        guard RescueMatching.recordIsSettled(moved: applied.moved, resized: applied.sized,
                alphaRestored: alphaRestored, unminimized: unminimized),
              isVisiblyRestored(element, windowID: windowID, pid: pid, on: [display]) else {
            return nil
        }
        remove(dossier.subject.processID, dossier.subject.windowNumber)
        return nil
    }

    func isVisiblyRestored(
        _ element: AXUIElement, windowID: UInt32, pid: pid_t, on displays: [DisplayGeometry]
    ) -> Bool {
        guard !displays.isEmpty, services.control.isMinimized(element) == false,
              let observed = services.control.frame(of: element),
              displays.contains(where: { RescueMatching.hasUsablePlacement(observed, on: $0.visibleFrame) }),
              let alpha = services.surface.recoverySurface(windowID: windowID, pid: pid)?.alpha else { return false }
        return alpha >= 0.99
    }

    private typealias Window = (app: NSRunningApplication, element: AXUIElement, id: UInt32, frame: CGRect)

    private func target(
        for dossier: RescueDossier, desktop: RescueDesktop, liveHolds: [SessionLifecyclePolicy.LiveRescueHold],
        records: [RescueDossier], verifiedMatch: Deferred.Match?
    ) -> Window? {
        let subject = dossier.subject
        func available(_ pid: pid_t, _ id: UInt32) -> Bool {
            SessionLifecyclePolicy.shouldRestoreRescueRecord(processID: pid, windowNumber: id, liveHolds: liveHolds)
        }
        guard available(subject.processID, subject.windowNumber) else { return nil }
        if let verifiedMatch {
            // The first pass may already have made this window visible. Recheck
            // its identity and live ownership without asking it to look hidden.
            let app = verifiedMatch.app
            let pid = app.processIdentifier
            let id = verifiedMatch.windowID
            guard available(pid, id), !app.isTerminated, !app.isHidden,
                  application(pid)?.isEqual(app) == true,
                  services.surface.belongsToProcess(windowID: id, pid: pid) else { return nil }
            guard !records.contains(where: { other in
                other != dossier && other.subject.processID == pid && other.subject.windowNumber == id
                    && recordedProcessIsStillSame(other)
            }) else { return nil }
            let windows = (services.control.windowsResult(of: axApplication(pid)).value ?? []).filter { services.control.windowID(of: $0) == id }
            guard windows.count == 1, let element = windows.first, services.control.isStandardWindow(element),
                  let frame = services.control.frame(of: element) else { return nil }
            return (app, element, id, frame)
        }
        let kin = runningApps().filter {
            !$0.isTerminated && $0.bundleIdentifier == subject.bundleID
        }
        let original = kin.first { $0.processIdentifier == subject.processID && recordedProcessIsStillSame(dossier) }
        let candidates = original.map { [$0] } ?? kin.filter {
            $0.launchDate.map { $0 > dossier.recordedAt } == true
        }
        var match = locate(dossier, in: candidates, original: original)
        var unhidden = false
        if let original, match?.id != subject.windowNumber,
           services.surface.belongsToProcess(windowID: subject.windowNumber, pid: subject.processID) {
            // A hidden application may omit its windows from AX. Only the
            // original, positively owned number permits unhiding before a match.
            let wasHidden = original.isHidden
            if wasHidden, original.unhide() {
                guard !original.isTerminated else { return nil }
                unhidden = true
                match = locate(dossier, in: [original], original: original)
            }
            guard match?.id == subject.windowNumber else {
                if wasHidden {
                    guard !original.isTerminated,
                          services.surface.belongsToProcess(windowID: subject.windowNumber, pid: subject.processID) else { return nil }
                }
                _ = services.surface.setAlpha(windowID: subject.windowNumber, alpha: 1)
                return nil
            }
        }
        guard let match else { return nil }
        let pid = match.app.processIdentifier
        guard available(pid, match.id), services.surface.belongsToProcess(windowID: match.id, pid: pid) else { return nil }
        let exactOriginal = original?.processIdentifier == pid && match.id == subject.windowNumber
        if !exactOriginal && records.contains(where: { other in
            let owner = other.subject
            guard owner.bundleID == subject.bundleID,
                  owner.processID != subject.processID || owner.windowNumber != subject.windowNumber,
                  available(owner.processID, owner.windowNumber) else { return false }
            return couldOwn(match, dossier: other)
        }) { return nil }
        guard exactOriginal || needsRescue(match, on: desktop) else { return nil }
        if !unhidden, match.app.isHidden {
            // Showing an app can replace or reposition its windows.
            guard match.app.unhide(), !match.app.isTerminated,
                  services.control.windowID(of: match.element) == match.id,
                  let frame = services.control.frame(of: match.element),
                  services.surface.belongsToProcess(windowID: match.id, pid: pid) else { return nil }
            return (match.app, match.element, match.id, frame)
        }
        return match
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
            guard window.app.processIdentifier == owner.processID else { return false }
            if window.id == owner.windowNumber { return true }
            if services.surface.belongsToProcess(windowID: owner.windowNumber, pid: owner.processID) { return false }
        } else {
            guard let launched = window.app.launchDate, launched > dossier.recordedAt else { return false }
        }
        guard let frame = dossier.placement.frame.rect, let display = dossier.placement.display.rect else { return false }
        return RescueMatching.resemblesRecordedWindow(frame: window.frame,
            record: .init(windowID: owner.windowNumber, edge: dossier.placement.edge,
                          visibleFrame: frame, displayFrame: display))
    }

    private func recordedProcessIsStillSame(_ dossier: RescueDossier) -> Bool {
        let app = application(dossier.subject.processID)
        return RescueMatching.recordedProcessIsStillSame(
            bundleMatches: app?.bundleIdentifier == dossier.subject.bundleID,
            launchedAt: app?.launchDate, recordedAt: dossier.recordedAt
        )
    }

    /// A verified original ID wins even with unreadable siblings. A geometric
    /// fallback needs one unambiguous window across the entire candidate set.
    private func locate(
        _ dossier: RescueDossier, in apps: [NSRunningApplication], original: NSRunningApplication?
    ) -> Window? {
        guard let savedFrame = dossier.placement.frame.rect, let savedDisplay = dossier.placement.display.rect else {
            return nil
        }
        var sightings: [Window] = []
        var complete = true
        for app in apps {
            let appElement = axApplication(app.processIdentifier)
            guard let windows = services.control.windowsResult(of: appElement).value else { complete = false; continue }
            if app.processIdentifier == original?.processIdentifier,
               let exact = windows.first(where: { services.control.windowID(of: $0) == dossier.subject.windowNumber }) {
                guard services.control.isStandardWindow(exact), let frame = services.control.frame(of: exact) else { return nil }
                return (app, exact, dossier.subject.windowNumber, frame)
            }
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
