#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Each window tracks its own continuous departure from its protected area.
public enum LeaveCollapsePolicy {
    public static let outsideDwell: TimeInterval = 0.22

    /// Collapse only once the pointer has stayed outside for the whole dwell.
    /// `outsideSince` is the first outside sample; nil means the pointer has
    /// not left yet.
    public static func shouldCollapse(
        outsideSince: Date?,
        now: Date
    ) -> Bool {
        guard let outsideSince else { return false }
        return now.timeIntervalSince(outsideSince) >= outsideDwell
    }
}
