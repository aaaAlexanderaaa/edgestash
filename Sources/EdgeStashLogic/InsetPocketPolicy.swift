import Foundation

/// Policy for the Shift-drag / Shake inset pocket. All geometry uses the
/// caller's Quartz screen coordinates. The drawn pocket (`bezelClearance` to
/// `bezelClearance + pocketWidth`, i.e. 8–52pt) matches the exact commit band
/// so the user always sees the exact drop target while dragging.
public struct InsetPocketPolicy {
    public static let approachThreshold: CGFloat = 72
    public static let pocketWidth: CGFloat = 44
    public static let commitBandWidth: CGFloat = 44
    public static let bezelClearance: CGFloat = 8
    private static let minimumPocketHeight: CGFloat = 120

    public struct ScreenContext: Equatable {
        public let display: DisplayGeometry
        public let enabledEdges: DisplayEdgeSelection
        public let dockEdge: DisplayEdge?

        public init(display: DisplayGeometry, enabledEdges: DisplayEdgeSelection, dockEdge: DisplayEdge? = nil) {
            self.display = display
            self.enabledEdges = enabledEdges
            self.dockEdge = dockEdge
        }
    }

    public struct Target: Equatable {
        public let displayID: String
        public let edge: DisplayEdge
        public let frame: CGRect
        public let insideCommitBand: Bool
    }

    private let defaultScreen: ScreenContext
    private var cancelled = false

    public init(display: DisplayGeometry, enabledEdges: DisplayEdgeSelection, dockEdge: DisplayEdge? = nil) {
        self.defaultScreen = ScreenContext(display: display, enabledEdges: enabledEdges, dockEdge: dockEdge)
    }

    public mutating func update(
        pointer: CGPoint,
        windowFrame: CGRect,
        isDraggingWindow: Bool,
        shiftHeld: Bool,
        screen: ScreenContext? = nil
    ) -> Target? {
        guard !cancelled else { return nil }
        guard shiftHeld else {
            cancel()
            return nil
        }
        guard isDraggingWindow else {
            return nil
        }
        let activeScreen = screen ?? defaultScreen
        // Leaving the pocket, crossing a seam, or crossing onto a display with
        // no enabled edges only updates or hides the preview; never permanently
        // kill the drag until mouse-up, Shift release, or explicit cancel.
        return candidate(pointer: pointer, windowFrame: windowFrame, screen: activeScreen)
    }

    public mutating func mouseUp(
        pointer: CGPoint,
        windowFrame: CGRect,
        isDraggingWindow: Bool,
        shiftHeld: Bool,
        screen: ScreenContext? = nil
    ) -> DisplayEdge? {
        mouseUpTarget(
            pointer: pointer,
            windowFrame: windowFrame,
            isDraggingWindow: isDraggingWindow,
            shiftHeld: shiftHeld,
            screen: screen
        )?.edge
    }

    public mutating func mouseUpTarget(
        pointer: CGPoint,
        windowFrame: CGRect,
        isDraggingWindow: Bool,
        shiftHeld: Bool,
        screen: ScreenContext? = nil
    ) -> Target? {
        defer { cancel() }
        let activeScreen = screen ?? defaultScreen
        guard !cancelled, isDraggingWindow, shiftHeld,
              let release = candidate(pointer: pointer, windowFrame: windowFrame, screen: activeScreen),
              release.insideCommitBand else { return nil }
        return release
    }

    public mutating func cancel() {
        cancelled = true
    }

    /// A recognized shake can show the same pocket from farther away, without advancing Shift state.
    public func shakeTarget(
        pointer: CGPoint,
        windowFrame: CGRect,
        edge: DisplayEdge? = nil,
        screen: ScreenContext? = nil
    ) -> Target? {
        guard !cancelled else { return nil }
        return candidate(pointer: pointer, windowFrame: windowFrame, screen: screen ?? defaultScreen, fixedEdge: edge)
    }

    private func candidate(
        pointer: CGPoint,
        windowFrame: CGRect,
        screen: ScreenContext,
        fixedEdge: DisplayEdge? = nil
    ) -> Target? {
        let display = screen.display
        let usable = display.frame.intersection(display.visibleFrame)
        guard !usable.isEmpty, WindowRecoveryPolicy.isUsableFrame(windowFrame),
              display.frame.minX...display.frame.maxX ~= pointer.x,
              display.frame.minY...display.frame.maxY ~= pointer.y else { return nil }

        // Align pocket vertically with the dragged window clamped to usable
        // bounds, while guaranteeing a minimum height that spans the clamped
        // pointer Y so 1-frame CGWindowList lag or brushing the menu bar never
        // causes the pocket preview to flicker or vanish.
        let anchorY = min(max(pointer.y, usable.minY), usable.maxY)
        var top = max(usable.minY, windowFrame.minY)
        var bottom = min(usable.maxY, windowFrame.maxY)
        if bottom <= top {
            let half = min(Self.minimumPocketHeight, usable.height) / 2
            top = max(usable.minY, anchorY - half)
            bottom = min(usable.maxY, top + min(Self.minimumPocketHeight, usable.height))
            top = max(usable.minY, bottom - min(Self.minimumPocketHeight, usable.height))
        } else {
            if anchorY < top { top = max(usable.minY, anchorY - 16) }
            if anchorY > bottom { bottom = min(usable.maxY, anchorY + 16) }
            let minHeight = min(Self.minimumPocketHeight, usable.height)
            if bottom - top < minHeight {
                let extra = minHeight - (bottom - top)
                top = max(usable.minY, top - extra / 2)
                bottom = min(usable.maxY, top + minHeight)
                top = max(usable.minY, bottom - minHeight)
            }
        }
        guard bottom > top else { return nil }

        var result: Target?
        var nearest = CGFloat.infinity
        for edge in DisplayEdge.allCases where screen.enabledEdges.isEnabled(edge) && edge != screen.dockEdge && (fixedEdge == nil || fixedEdge == edge) {
            let left = edge == .left
            let bezel = left ? display.frame.minX : display.frame.maxX
            let sideInset = left ? usable.minX - bezel : bezel - usable.maxX
            let distance = left ? pointer.x - bezel : bezel - pointer.x
            guard sideInset <= 1, distance < nearest else { continue }
            let x = left ? bezel + Self.bezelClearance : bezel - Self.bezelClearance - Self.pocketWidth
            let frame = CGRect(x: x, y: top, width: Self.pocketWidth, height: bottom - top)
            guard frame.minX >= usable.minX, frame.maxX <= usable.maxX else { continue }
            nearest = distance
            let commitRange = Self.bezelClearance...(Self.bezelClearance + Self.commitBandWidth)
            result = Target(
                displayID: display.id,
                edge: edge,
                frame: frame,
                insideCommitBand: commitRange.contains(distance) && (top...bottom ~= pointer.y)
            )
        }
        return result
    }
}
