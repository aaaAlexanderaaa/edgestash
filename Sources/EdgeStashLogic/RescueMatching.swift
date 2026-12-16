import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Reunites a persisted rescue record with a live AX window after a crash.
/// The recorded window number is authoritative when still present; otherwise
/// exactly one shape-plausible candidate may be adopted, never several.
public enum RescueMatching {
    public struct Candidate {
        public let windowID: UInt32?
        public let frame: CGRect

        public init(windowID: UInt32?, frame: CGRect) {
            self.windowID = windowID
            self.frame = frame
        }
    }

    public enum Verdict: Equatable {
        case matched(UInt32)
        case unresolved
    }

    /// Slack for shape-matching after an app relaunch. Everything is derived
    /// from the recorded frame rather than absolute pixels: sizes may snap to
    /// a preset (fractional slack), the top can shift by window chrome
    /// (menu bar, autohide Dock), and the edge test stays far tighter than
    /// the live capture threshold so a fallback match can never claim an
    /// unrelated window.
    public enum Tolerances {
        public static let widthFraction: CGFloat = 1.0 / 8.0
        public static let heightFraction: CGFloat = 1.0 / 5.0
        public static let verticalFraction: CGFloat = 1.0 / 4.0
        public static let minimumSize: CGFloat = 16
        public static let minimumVertical: CGFloat = 48
        public static let edgeFlush: CGFloat = 16
    }

    public static func identify(
        recordedNumber: UInt32,
        recordedEdge: Int,
        recordedFrame: CGRect,
        recordedDisplay: CGRect,
        among candidates: [Candidate],
        allowRecordedNumberMatch: Bool = true,
        inventoryIsComplete: Bool = true
    ) -> Verdict {
        if allowRecordedNumberMatch {
            let exact = candidates.filter { $0.windowID == recordedNumber }
            if !exact.isEmpty { return exact.count == 1 ? .matched(recordedNumber) : .unresolved }
        }

        guard inventoryIsComplete else { return .unresolved }
        let record = Record(
            windowID: recordedNumber,
            edge: recordedEdge,
            visibleFrame: recordedFrame,
            displayFrame: recordedDisplay
        )
        let plausible = candidates.filter { candidate in
            candidate.windowID != nil && resemblesRecordedWindow(frame: candidate.frame, record: record)
        }
        guard plausible.count == 1, let windowID = plausible[0].windowID,
              candidates.filter({ $0.windowID == windowID }).count == 1 else {
            return .unresolved
        }
        return .matched(windowID)
    }

    public enum ProcessIdentity { case original, gone, unknown }

    /// Only a confirmed departure admits a geometric search in a relaunched app.
    /// A missing launch date is not evidence that the original process left.
    public static func processIdentity(
        exists: Bool?, terminated: Bool, bundleMatches: Bool?, launchedAt: Date?, recordedAt: Date
    ) -> ProcessIdentity {
        if WindowRecoveryPolicy.processConfirmedGone(exists: exists, terminated: terminated,
            bundleMatches: bundleMatches, launchMatches: launchedAt.map { $0 <= recordedAt }) {
            return .gone
        }
        return bundleMatches == true && launchedAt != nil ? .original : .unknown
    }

    public static func recordedProcessIsStillSame(
        bundleMatches: Bool, launchedAt: Date?, recordedAt: Date
    ) -> Bool {
        processIdentity(exists: nil, terminated: false, bundleMatches: bundleMatches,
                        launchedAt: launchedAt, recordedAt: recordedAt) == .original
    }

    /// A size-only AX write is not a restore. Drop the record only when the
    /// window is visible, unminimized, and fully placed back on-screen.
    public static func recordIsSettled(
        moved: Bool,
        resized: Bool,
        alphaRestored: Bool,
        unminimized: Bool
    ) -> Bool {
        moved && resized && alphaRestored && unminimized
    }

    public static func resemblesRecordedWindow(frame: CGRect, record: Record) -> Bool {
        let visible = record.visibleFrame
        let display = record.displayFrame

        let widthSlack = max(Tolerances.minimumSize, visible.width * Tolerances.widthFraction)
        let heightSlack = max(Tolerances.minimumSize, visible.height * Tolerances.heightFraction)
        let topSlack = max(Tolerances.minimumVertical, visible.height * Tolerances.verticalFraction)

        let sizeFits = abs(frame.width - visible.width) <= widthSlack
            && abs(frame.height - visible.height) <= heightSlack
        let topFits = abs(frame.minY - visible.minY) <= topSlack
        guard sizeFits, topFits else { return false }

        guard let edge = DisplayEdge(rawValue: record.edge) else { return false }
        let flushOnOwningEdge: CGFloat
        let currentAnchor: CGFloat
        switch edge {
        case .left:
            flushOnOwningEdge = display.minX + StashGeometryPolicy.edgeLip
            currentAnchor = frame.maxX
        case .right:
            flushOnOwningEdge = display.maxX - StashGeometryPolicy.edgeLip
            currentAnchor = frame.minX
        }
        return abs(currentAnchor - flushOnOwningEdge) <= Tolerances.edgeFlush
    }

    /// Rescue records store a Quartz display rectangle, not a hardware identity.
    /// A shared border is not an overlap. An adjacent primary must not win just
    /// because AppKit enumerated it first.
    public static func display(for saved: CGRect?, in displays: [DisplayGeometry]) -> DisplayGeometry? {
        guard let saved else { return nil }
        return displays.compactMap { display -> (display: DisplayGeometry, area: CGFloat)? in
            let overlap = saved.intersection(display.frame)
            guard overlap.width > DisplayEdgePolicy.adjacencyTolerance,
                  overlap.height > DisplayEdgePolicy.adjacencyTolerance else { return nil }
            return (display, overlap.width * overlap.height)
        }.max { lhs, rhs in
            lhs.area == rhs.area ? lhs.display.id > rhs.display.id : lhs.area < rhs.area
        }?.display
    }

    public static func landingFrame(
        size: CGSize, edge: DisplayEdge, y: CGFloat, on usable: CGRect, scatterOrigin: CGPoint? = nil
    ) -> CGRect {
        let width = min(size.width, usable.width), height = min(size.height, usable.height)
        let inset = min(120, max(24, usable.width / 16))
        let edgeX = edge == .left ? usable.minX + inset : usable.maxX - width - inset
        return CGRect(x: min(max(scatterOrigin?.x ?? edgeX, usable.minX), usable.maxX - width),
                      y: min(max(scatterOrigin?.y ?? y, usable.minY), usable.maxY - height),
                      width: width, height: height)
    }

    /// A fixed minimum-size window may exceed the display, but its title bar
    /// must remain reachable. Small edge rounding is not a failed recovery.
    public static func hasUsablePlacement(_ frame: CGRect, on display: CGRect) -> Bool {
        guard WindowRecoveryPolicy.isUsableFrame(frame), WindowRecoveryPolicy.isUsableFrame(display),
              frame.minY >= display.minY - 8 else { return false }
        let visible = frame.intersection(display)
        return visible.width > 1 && visible.height > 1
            && visible.width >= min(frame.width, display.width) - 8
            && visible.height >= min(frame.height, display.height) - 8
    }

    /// A usable AX frame cannot overrule a WindowServer frame still parked
    /// off screen. If both are published they must agree on a usable display.
    public static func hasOpaqueLanding(
        axFrame: CGRect?, surfaceFrame: CGRect?, alpha: Float?, displays: [DisplayGeometry]
    ) -> Bool {
        guard let axFrame, let alpha, (0.99...1).contains(alpha) else { return false }
        return displays.contains { display in
            hasUsablePlacement(axFrame, on: display.visibleFrame)
                && (surfaceFrame.map { hasUsablePlacement($0, on: display.visibleFrame) } ?? true)
        }
    }

    /// Kept as the value type threading recorded facts through the match.
    public struct Record {
        public let windowID: UInt32
        public let edge: Int
        public let visibleFrame: CGRect
        public let displayFrame: CGRect

        public init(windowID: UInt32, edge: Int, visibleFrame: CGRect, displayFrame: CGRect) {
            self.windowID = windowID
            self.edge = edge
            self.visibleFrame = visibleFrame
            self.displayFrame = displayFrame
        }
    }
}

/// One desktop observation and one set of fallback slots per batch of releases.
public final class RescueDesktop {
    public let displays: [DisplayGeometry]
    private let host: DisplayGeometry?
    private var layout = ScreenSetFallbackLayout()

    public init(_ displays: [DisplayGeometry]) {
        self.displays = displays
        host = displays.max { lhs, rhs in
            let a = lhs.frame.width * lhs.frame.height, b = rhs.frame.width * rhs.frame.height
            return a == b ? lhs.id > rhs.id : a < b
        }
    }

    public func contains(_ frame: CGRect) -> Bool {
        displays.contains { RescueMatching.hasUsablePlacement(frame, on: $0.visibleFrame) }
    }

    /// A shape match cannot claim an ordinary window just because it straddles screens.
    public func isOffscreenForShapeMatch(_ frame: CGRect) -> Bool {
        guard !displays.isEmpty, !contains(frame) else { return false }
        guard displays.count > 1 else { return true }
        let usable = displays.map(\.visibleFrame)
        let bounds = usable.reduce(CGRect.null) { $0.union($1) }
        guard RescueMatching.hasUsablePlacement(frame, on: bounds) else { return true }

        // Use the usual outer-edge tolerance, but don't count mirrors twice or fill desktop gaps.
        let target = frame.intersection(bounds)
        let clips = usable.map { $0.intersection(target) }.filter { !$0.isEmpty }.sorted { $0.minY < $1.minY }
        let cuts = Set([target.minX, target.maxX] + clips.flatMap { [$0.minX, $0.maxX] }).sorted()
        return zip(cuts, cuts.dropFirst()).contains { left, right in
            var coveredY = target.minY
            for clip in clips where clip.minX <= left && clip.maxX >= right {
                if clip.minY > coveredY { break }
                coveredY = max(coveredY, clip.maxY)
            }
            return coveredY < target.maxY
        }
    }

    public func fallback(for key: ScreenSetWindowKey, size: CGSize) -> (display: DisplayGeometry, origin: CGPoint)? {
        guard let host, let origin = layout.origin(for: key, size: size, on: [host]) else { return nil }
        return (host, origin)
    }

    public func exitFrame(_ frame: CGRect, key: ScreenSetWindowKey?, displayID: String?, edge: DisplayEdge?) -> CGRect? {
        if contains(frame) { return frame }
        let side = edge ?? .left
        if let home = displays.first(where: { $0.id == displayID }) {
            return RescueMatching.landingFrame(size: frame.size, edge: side, y: frame.minY, on: home.visibleFrame)
        }
        guard let key, let slot = fallback(for: key, size: frame.size) else { return nil }
        return RescueMatching.landingFrame(size: frame.size, edge: side, y: frame.minY,
                                          on: slot.display.visibleFrame, scatterOrigin: slot.origin)
    }
}
