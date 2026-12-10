import Foundation

/// One drag, locked to its original display. All geometry uses the caller's screen coordinates.
public struct InsetPocketPolicy {
    public static let approachThreshold: CGFloat = 72
    public static let pocketWidth: CGFloat = 32
    public static let commitBandWidth: CGFloat = 44
    private static let bezelClearance: CGFloat = 8

    public struct Target: Equatable {
        public let displayID: String
        public let edge: DisplayEdge
        public let frame: CGRect
        public let insideCommitBand: Bool
    }

    private let display: DisplayGeometry
    private let enabledEdges: DisplayEdgeSelection
    private let dockEdge: DisplayEdge?
    private var target: Target?
    private var cancelled = false

    public init(display: DisplayGeometry, enabledEdges: DisplayEdgeSelection, dockEdge: DisplayEdge? = nil) {
        self.display = display
        self.enabledEdges = enabledEdges
        self.dockEdge = dockEdge
    }

    public mutating func update(pointer: CGPoint, windowFrame: CGRect,
                                isDraggingWindow: Bool, shiftHeld: Bool) -> Target? {
        guard !cancelled, isDraggingWindow, shiftHeld else {
            cancel()
            return nil
        }
        let next = candidate(pointer: pointer, windowFrame: windowFrame)
        if target != nil && next?.edge != target?.edge {
            cancel()
            return nil
        }
        target = next
        return next
    }

    public mutating func mouseUp(pointer: CGPoint, windowFrame: CGRect,
                                 isDraggingWindow: Bool, shiftHeld: Bool) -> DisplayEdge? {
        defer { cancel() }
        guard !cancelled, isDraggingWindow, shiftHeld,
              let release = candidate(pointer: pointer, windowFrame: windowFrame),
              (target == nil || target?.edge == release.edge), release.insideCommitBand else { return nil }
        return release.edge
    }

    public mutating func cancel() {
        target = nil
        cancelled = true
    }

    /// A recognized shake can show the same pocket from farther away, without advancing Shift state.
    public func shakeTarget(pointer: CGPoint, windowFrame: CGRect, edge: DisplayEdge? = nil) -> Target? {
        candidate(pointer: pointer, windowFrame: windowFrame, fixedEdge: edge, nearbyOnly: false)
    }

    private func candidate(pointer: CGPoint, windowFrame: CGRect, fixedEdge: DisplayEdge? = nil,
                           nearbyOnly: Bool = true) -> Target? {
        let usable = display.frame.intersection(display.visibleFrame)
        let top = max(usable.minY, windowFrame.minY)
        let bottom = min(usable.maxY, windowFrame.maxY)
        guard !usable.isEmpty, !windowFrame.isEmpty, bottom > top,
              top...bottom ~= pointer.y, usable.minX...usable.maxX ~= pointer.x else { return nil }
        var result: Target?
        var nearest = CGFloat.infinity
        for edge in DisplayEdge.allCases where enabledEdges.isEnabled(edge) && edge != dockEdge && (fixedEdge == nil || fixedEdge == edge) {
            let left = edge == .left
            let bezel = left ? display.frame.minX : display.frame.maxX
            let sideInset = left ? usable.minX - bezel : bezel - usable.maxX
            let distance = left ? pointer.x - bezel : bezel - pointer.x
            guard sideInset <= 1, (!nearbyOnly || distance <= Self.approachThreshold), distance < nearest else { continue }
            let x = left ? bezel + Self.bezelClearance : bezel - Self.bezelClearance - Self.pocketWidth
            let frame = CGRect(x: x, y: top, width: Self.pocketWidth, height: bottom - top)
            guard frame.minX >= usable.minX, frame.maxX <= usable.maxX else { continue }
            nearest = distance
            result = Target(displayID: display.id, edge: edge, frame: frame,
                            insideCommitBand: (Self.bezelClearance...(Self.bezelClearance + Self.commitBandWidth)).contains(distance))
        }
        return result
    }
}
