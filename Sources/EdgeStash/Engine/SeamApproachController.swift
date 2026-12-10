import AppKit
import EdgeStashLogic

final class SeamApproachController {
    private let inventory: WindowInventoryService
    private let input: InputMonitorService
    private let merged: StashMergeCoordinator
    private let displays: DisplayEnvironment
    private let environmentGate: EnvironmentGate
    private var approachTargetID: String?
    private var approachSuppressedIDs = Set<String>()
    private var moveSubscription: UUID?
    private var running = false

    init(inventory: WindowInventoryService, input: InputMonitorService, merged: StashMergeCoordinator,
         displays: DisplayEnvironment, environmentGate: EnvironmentGate) {
        self.inventory = inventory
        self.input = input
        self.merged = merged
        self.displays = displays
        self.environmentGate = environmentGate
    }

    func start() {
        running = true
        updateDemand()
    }

    func stop() {
        running = false
        track(false)
        resetTarget()
        approachSuppressedIDs.removeAll()
    }

    deinit { if let moveSubscription { input.unsubscribe(moveSubscription) } }

    func resetTarget() {
        if let id = approachTargetID { inventory.sessions.first { $0.mergeID == id }?.cancelHoverReveal() }
        approachTargetID = nil
    }

    // A collapse underneath a parked pointer is not a fresh approach.
    func suppress(_ id: String) { approachSuppressedIDs.insert(id) }
    func remove(_ id: String) { approachSuppressedIDs.remove(id) }

    private var segments: [SeamApproachSegment] {
        inventory.sessions.compactMap { session -> SeamApproachSegment? in
            guard session.needsSeamApproach, !session.markerSuppressed, session.canBeginSeamReveal,
                  let edge = session.edge, let frame = session.restoreFrame, let displayID = session.displayID else { return nil }
            return SeamApproachSegment(id: session.mergeID, displayID: displayID, edge: edge,
                minY: frame.minY - StashGeometryPolicy.panelBleed, maxY: frame.maxY + StashGeometryPolicy.panelBleed)
        } + merged.seamApproachSegments
    }

    func updateDemand() {
        track(running && !environmentGate.state.blocksUserGeometry && !segments.isEmpty)
    }

    private func track(_ needed: Bool) {
        if needed, moveSubscription == nil {
            moveSubscription = input.trackPointer { [weak self] point in self?.reevaluate(at: point) }
        } else if !needed, let moveSubscription {
            input.unsubscribe(moveSubscription)
            self.moveSubscription = nil
        }
    }

    func reevaluate(rearm: Bool = false) { reevaluate(at: nil, rearm: rearm) }

    func reevaluate(at pointer: CGPoint?, rearm: Bool = false) {
        guard running, !environmentGate.state.blocksUserGeometry else { track(false); return }
        let segments = self.segments
        track(!segments.isEmpty)
        guard !segments.isEmpty else {
            resetTarget()
            merged.updateSeamApproachTarget(nil)
            return
        }
        if displays.geometries.isEmpty { displays.refreshCache() }
        let position = pointer ?? {
            let mouse = NSEvent.mouseLocation
            return CGPoint(x: mouse.x, y: StashGeometryPolicy.quartzOriginY(appKitY: mouse.y, height: 0, primaryHeight: displays.primaryHeight))
        }()
        for segment in segments where approachSuppressedIDs.contains(segment.id) {
            if !SeamApproachPolicy.contains(pointer: position, segment: segment, displays: displays.geometries) {
                approachSuppressedIDs.remove(segment.id)
            }
        }
        let candidates = segments.filter { !approachSuppressedIDs.contains($0.id) }
        let nextID = SeamApproachPolicy.target(pointer: position, segments: candidates, displays: displays.geometries)
        merged.updateSeamApproachTarget(nextID)
        if nextID != approachTargetID {
            resetTarget()
            approachTargetID = nextID
        } else if !rearm { return }
        if let nextID { inventory.sessions.first { $0.mergeID == nextID }?.beginHoverReveal() }
    }
}
