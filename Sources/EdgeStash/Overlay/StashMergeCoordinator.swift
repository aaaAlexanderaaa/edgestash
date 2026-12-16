import AppKit
import EdgeStashLogic

protocol StashMergeStripPort: AnyObject {
    var onHoverSegment: ((ObjectIdentifier?) -> Void)? { get set }
    var onClickSegment: ((ObjectIdentifier) -> Void)? { get set }
    func orderOut(_ sender: Any?)
    func present(_ model: StashMergeStripModel)
    func updateHover(_ id: ObjectIdentifier?)
    func segmentAtPointer() -> ObjectIdentifier?
    func rearmHoverAfterMouseUp()
}

extension StashMergeStrip: StashMergeStripPort {}

final class StashMergeCoordinator {
    private let clock: ClockPort
    private let makeStrip: () -> StashMergeStripPort
    private let buttonPressed: () -> Bool
    private let primaryHeight: () -> CGFloat

    init(clock: ClockPort = LiveClock(), makeStrip: @escaping () -> StashMergeStripPort = { StashMergeStrip() },
         buttonPressed: @escaping () -> Bool = { NSEvent.pressedMouseButtons != 0 },
         primaryHeight: @escaping () -> CGFloat = { DisplayCatalog.primaryHeight(screens: NSScreen.screens) }) {
        self.clock = clock
        self.makeStrip = makeStrip
        self.buttonPressed = buttonPressed
        self.primaryHeight = primaryHeight
    }

    /// Capsule labels size to their text: 12pt semibold measure, 8pt of pad
    /// per side, clamped to a 64–144pt band so short names stay tappable and
    /// long ones truncate instead of stretching the strip.
    static func measuredLabelWidth(for title: String) -> CGFloat {
        let size = (title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold)
        ])
        return min(max(ceil(size.width) + 16, 64), 144)
    }

    private var overlays: [String: (strip: StashMergeStripPort, registration: UUID)] = [:]
    private var hoverTimers: [String: DispatchWorkItem] = [:]
    private var interactions: [String: HoverRevealCoordinator] = [:]
    private var selections: [String: MergeRevealSelection] = [:]
    private var approachSegments: [String: [SeamApproachSegment]] = [:]
    private var approachGroups = Set<String>()
    private var groupSessions: [String: [String: StashSession]] = [:]
    private var diagnosticSelections: [String: String] = [:]
    var onPointerActivity: (() -> Void)?
    var seamApproachSegments: [SeamApproachSegment] { approachSegments.values.flatMap { $0 } }

    func reconcile(sessions: [StashSession]) {
        guard Preferences.shared.mergesStrips else {
            sessions.forEach { $0.setMarkerSuppressed(false) }
            tearDown()
            return
        }

        let members = sessions.compactMap(\.mergeMember)
        let groups = MergeGroupPolicy.groups(from: members)
        let suppressed = MergeGroupPolicy.suppressedIDs(in: groups)
        for session in sessions {
            session.setMarkerSuppressed(suppressed.contains(session.mergeID))
        }

        let desiredKeys = Set(groups.map(groupKey))
        for stale in Set(overlays.keys).subtracting(desiredKeys) {
            let strip = overlays.removeValue(forKey: stale)?.strip
            hoverTimers.removeValue(forKey: stale)?.cancel()
            interactions.removeValue(forKey: stale)
            selections.removeValue(forKey: stale)
            approachSegments.removeValue(forKey: stale)
            approachGroups.remove(stale)
            groupSessions.removeValue(forKey: stale)
            diagnosticSelections.removeValue(forKey: stale)
            strip?.onHoverSegment = nil
            strip?.onClickSegment = nil
            strip?.orderOut(nil)
        }

        let lookup = Dictionary(uniqueKeysWithValues: sessions.map { ($0.mergeID, $0) })
        for group in groups {
            let key = groupKey(group)
            let (overlay, registration) = overlays[key] ?? (makeStrip(), UUID())
            overlays[key] = (overlay, registration)
            let widths = group.members.map { member -> CGFloat in
                StashMergeCoordinator.measuredLabelWidth(for: member.title)
            }
            guard let layout = MergeGroupPolicy.layout(group: group, labelWidths: widths) else { continue }
            let expanded = Set(group.members.compactMap { member -> String? in
                lookup[member.id]?.isExpanded == true ? member.id : nil
            })
            let pinned = expanded.contains(where: { lookup[$0]?.isPinned == true })
                ? group.members.first { lookup[$0.id]?.isPinned == true }?.id
                : nil
            let activeID = (selections[key] ?? MergeRevealSelection()).active(
                expandedIDs: expanded, hoveredID: interactions[key]?.hoveredID, pinnedID: pinned
            )
            // A rail projects window state; it never invents a close command.
            // Batch and independently named reveals may have several open members.
            if StashDiagnostics.isEnabled {
                let state = expanded.sorted().joined(separator: "|") + ":" + (activeID ?? "none")
                if diagnosticSelections[key] != state {
                    diagnosticSelections[key] = state
                    StashDiagnostics.record("merge.projection", ["group": key, "expanded": expanded.sorted(),
                                                                "highlighted": activeID ?? "none"])
                }
            }
            let hovered = interactions[key]?.hoveredID.flatMap { lookup[$0] }.map { ObjectIdentifier($0) }
            let presented = MergeGroupPolicy.presentation(layout: layout, showingLabels: false)
            let labelPresentation = MergeGroupPolicy.presentation(layout: layout, showingLabels: true)
            groupSessions[key] = Dictionary(uniqueKeysWithValues: group.members.compactMap { member in
                lookup[member.id].map { (member.id, $0) }
            })
            if group.members.contains(where: { $0.railKind == .seamBeacon }) {
                approachGroups.insert(key)
            } else {
                approachGroups.remove(key)
            }
            let primaryHeight = primaryHeight()
            approachSegments[key] = presented.segments.enumerated().compactMap { index, slot in
                // Cache geometry, not momentary button/busy admission. Mouse-up
                // must not need a five-second reconcile to recover this band.
                guard let session = lookup[slot.id], session.isCollapsed,
                      session.railKind == .seamBeacon, session.canBeginSeamReveal,
                      let displayID = session.displayID else { return nil }
                let desktop = slot.slotRect.offsetBy(dx: presented.windowFrame.minX, dy: presented.windowFrame.minY)
                let top = index == presented.segments.count - 1 ? presented.windowFrame.maxY : desktop.maxY
                let bottom = index == 0 ? presented.windowFrame.minY : desktop.minY
                // AppKit slots include their bottom, not their top. Keep
                // that same owner at a divider after reversing the Y axis.
                return SeamApproachSegment(
                    id: slot.id, displayID: displayID, edge: group.edge,
                    minY: (primaryHeight - top).nextUp, maxY: primaryHeight - bottom
                )
            }
            func segments(_ slots: [MergeSegmentLayout]) -> [StashMergeSegmentModel] {
                slots.compactMap { slot in
                    guard let session = lookup[slot.id],
                          let member = group.members.first(where: { $0.id == slot.id }) else { return nil }
                    return StashMergeSegmentModel(
                        id: ObjectIdentifier(session), color: Preferences.shared.stripColor(for: session.bundleID),
                        material: Preferences.shared.appearance(for: session.bundleID).resolvedMaterial,
                        title: member.title, icon: session.applicationIcon,
                        slotRect: slot.slotRect,
                        kind: member.railKind
                    )
                }
            }
            let model = StashMergeStripModel(
                windowFrame: presented.windowFrame,
                edge: group.edge,
                trackRect: presented.trackRect,
                hitRect: presented.hitRect,
                segments: segments(presented.segments),
                labelWindowFrame: labelPresentation.windowFrame,
                labelSegments: segments(labelPresentation.segments),
                activeID: activeID.flatMap { lookup[$0] }.map { ObjectIdentifier($0) },
                hoveredID: hovered,
                showsLabels: hovered != nil
            )
            overlay.onHoverSegment = { [weak self] id in
                guard let self, self.overlays[key]?.registration == registration,
                      let lookup = self.groupSessions[key] else { return }
                if self.approachGroups.contains(key), let onPointerActivity = self.onPointerActivity {
                    onPointerActivity()
                } else {
                    self.handleHover(id, key: key, lookup: lookup)
                }
            }
            overlay.onClickSegment = { [weak self] id in
                guard let self, self.overlays[key]?.registration == registration,
                      let lookup = self.groupSessions[key] else { return }
                self.handleClick(id, key: key, lookup: lookup)
            }
            overlay.present(model)
        }
    }

    func tearDown() {
        hoverTimers.values.forEach { $0.cancel() }
        hoverTimers.removeAll()
        let retired = overlays.values
        overlays.removeAll()
        interactions.removeAll()
        selections.removeAll()
        approachSegments.removeAll()
        approachGroups.removeAll()
        groupSessions.removeAll()
        diagnosticSelections.removeAll()
        for (strip, _) in retired {
            strip.onHoverSegment = nil
            strip.onClickSegment = nil
            strip.orderOut(nil)
        }
    }

    /// Uses the engine's one combined seam target selection, so a fused rail
    /// cannot independently open a second stash in an overlapping band.
    func updateSeamApproachTarget(_ targetID: String?) {
        for key in Array(approachGroups) {
            guard let lookup = groupSessions[key] else { continue }
            let target = targetID.flatMap { lookup[$0] }.map { ObjectIdentifier($0) }
            let panelTarget = overlays[key]?.strip.segmentAtPointer()
            let selected: ObjectIdentifier?
            if let panelTarget, let session = session(panelTarget, in: lookup),
               !(session.isCollapsed && session.railKind == .seamBeacon) {
                selected = panelTarget
            } else {
                selected = target
            }
            handleHover(selected, key: key, lookup: lookup)
        }
    }

    func rearmHoverAfterMouseUp() {
        Array(overlays.values).forEach { $0.strip.rearmHoverAfterMouseUp() }
    }

    /// Called for accepted requests from all native reveal paths, including
    /// Dock unminimize and shortcuts, before completion can reconcile the group.
    func notePresentationRequest(_ session: StashSession, request: StashPresentationRequest) {
        let id = session.mergeID
        for key in Array(groupSessions.keys) where groupSessions[key]?[id] != nil {
            if request.expanded { selections[key, default: MergeRevealSelection()].request(id) }
            if !request.source.isPassive {
                interactions[key]?.invalidateVisit()
                hoverTimers.removeValue(forKey: key)?.cancel()
            }
        }
    }

    /// Space transitions dismiss the fused strip, but must also release
    /// individual-marker suppression. `tearDown()` alone leaves
    /// `markerSuppressed` set, so `showMarker` no-ops and a merged collapsed
    /// seam beacon stays blank for `SpaceChangePolicy.rebuildDelay`.
    func resetForSpaceChange(sessions: [StashSession]) {
        tearDown()
        sessions.forEach { $0.setMarkerSuppressed(false) }
    }

    private func handleHover(
        _ id: ObjectIdentifier?,
        key: String,
        lookup: [String: StashSession]
    ) {
        var interaction = interactions[key] ?? HoverRevealCoordinator()
        let previous = interaction.hoveredID
        let delay = TimeInterval(Preferences.shared.revealDelayMS) / 1000
        let targetSession = id.flatMap { session($0, in: lookup) }
        // Keep the hover highlight, but an owned transition cannot arm a dwell.
        if let targetSession, !targetSession.canBeginHoverReveal(merged: true) {
            _ = interaction.updateTarget(targetSession.mergeID, now: clock.now, delay: delay, buttonPressed: true)
            interactions[key] = interaction
            hoverTimers.removeValue(forKey: key)?.cancel()
            if interaction.hoveredID != previous { overlays[key]?.strip.updateHover(id) }
            return
        }
        let ticket = interaction.updateTarget(
            targetSession?.mergeID, now: clock.now, delay: delay, buttonPressed: buttonPressed()
        )
        interactions[key] = interaction
        if interaction.pending == nil {
            hoverTimers.removeValue(forKey: key)?.cancel()
        }
        if interaction.hoveredID != previous { overlays[key]?.strip.updateHover(id) }
        if let ticket, let id, let session = session(id, in: lookup) {
            armHover(ticket, key: key, session: session, revision: session.presentationRequests.revision)
        }
    }

    private func armHover(_ ticket: HoverRevealTicket, key: String, session: StashSession, revision: UInt) {
        hoverTimers.removeValue(forKey: key)?.cancel()
        let delay = ticket.deadline.timeIntervalSince(clock.now)
        if delay <= 0 {
            fireHover(ticket, key: key, session: session, revision: revision)
            return
        }
        let work = DispatchWorkItem { [weak self, weak session] in
            guard let session else { return }
            self?.fireHover(ticket, key: key, session: session, revision: revision)
        }
        hoverTimers[key] = work
        clock.scheduleMain(after: delay) { work.perform() }
    }

    private func fireHover(_ ticket: HoverRevealTicket, key: String, session: StashSession, revision: UInt) {
        guard var interaction = interactions[key], interaction.pending == ticket else { return }
        let now = clock.now
        if now < ticket.deadline {
            armHover(ticket, key: key, session: session, revision: revision)
            return
        }
        let target = interaction.consume(ticket, now: now, buttonPressed: buttonPressed())
        interactions[key] = interaction
        hoverTimers.removeValue(forKey: key)?.cancel()
        if target == session.mergeID {
            guard session.canBeginHoverReveal(merged: true), session.presentationRequests.revision == revision else {
                session.diagnose("session.hover-rejected", ["merged": true, "expectedRevision": revision,
                                                           "reason": "stale-or-unsettled"])
                return
            }
            session.mergeReveal(source: .hover, expectedRevision: revision)
        }
    }

    private func handleClick(
        _ id: ObjectIdentifier,
        key: String,
        lookup: [String: StashSession]
    ) {
        guard let session = session(id, in: lookup) else { return }
        hoverTimers.removeValue(forKey: key)?.cancel()
        var interaction = interactions[key] ?? HoverRevealCoordinator()
        let collapsing = session.desiredPresentationIsExpanded
        interaction.click(targetID: session.mergeID, collapsing: collapsing)
        interactions[key] = interaction
        overlays[key]?.strip.updateHover(id)
        if collapsing {
            session.mergeHide()
        } else {
            session.mergeReveal()
        }
    }

    private func session(_ id: ObjectIdentifier, in lookup: [String: StashSession]) -> StashSession? {
        lookup.values.first { ObjectIdentifier($0) == id }
    }

    private func groupKey(_ group: MergeGroup) -> String {
        let ids = group.members.map(\.id).sorted().joined(separator: "|")
        return "\(group.edge.rawValue)-\(Int(group.screenFrame.minX))-\(ids)"
    }
}
