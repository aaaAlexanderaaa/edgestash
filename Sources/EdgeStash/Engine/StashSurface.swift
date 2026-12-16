import AppKit
import ApplicationServices
import EdgeStashLogic

@_silgen_name("CGSMainConnectionID")
func CGSMainConnectionID() -> CInt

@_silgen_name("CGSSetWindowAlpha")
func CGSSetWindowAlpha(_ cid: CInt, _ wid: CInt, _ alpha: Float) -> CGError

struct StashRecoverySurface {
    let windowID: UInt32
    let pid: pid_t
    let alpha: Float?
    var frame: CGRect? = nil
}

enum StashSurface {
    private static var batchedRecoveryWindows: [StashRecoverySurface]?
    private static var recoveryBatchDepth = 0

    /// Reuse one WindowServer window-list query across a synchronous
    /// screen-set reconciliation pass instead of issuing 2N full queries.
    static func withSharedRecoverySnapshot<T>(_ body: () -> T) -> T {
        if recoveryBatchDepth == 0 {
            batchedRecoveryWindows = allWindows()
        }
        recoveryBatchDepth += 1
        defer {
            recoveryBatchDepth -= 1
            if recoveryBatchDepth == 0 { batchedRecoveryWindows = nil }
        }
        return body()
    }

    static func invalidateRecoverySnapshot() {
        if recoveryBatchDepth > 0 { batchedRecoveryWindows = nil }
    }

    static func recoverySnapshot() -> [StashRecoverySurface]? {
        if recoveryBatchDepth > 0 {
            if batchedRecoveryWindows == nil { batchedRecoveryWindows = allWindows() }
            return batchedRecoveryWindows
        }
        return allWindows()
    }

    /// A nil inventory is unavailable, not a successful empty user session.
    static func allWindows() -> [StashRecoverySurface]? {
        guard let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        return recoveryWindows(from: list)
    }

    static func recoveryWindows(from list: [[String: Any]]) -> [StashRecoverySurface]? {
        var windows: [StashRecoverySurface] = []
        for info in list {
            guard let id = info[kCGWindowNumber as String] as? UInt32,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            // Ownership must not disappear just because a minimized window
            // cannot export bounds. Unknown alpha is not an observed value 1.
            let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.floatValue
            windows.append(StashRecoverySurface(windowID: id, pid: pid,
                alpha: alpha.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil },
                frame: usableBounds(from: info)))
        }
        return windows
    }

    /// `CGWindowListCreateDescriptionFromArray` expects a CFArray of raw
    /// `CGWindowID` values cast to `void *` (nil callbacks), never `CFNumber`
    /// objects. Passing `[NSNumber]` hands WindowServer an object heap pointer
    /// and silently returns an empty array.
    private static func windowDescriptions(for windowID: UInt32) -> [[String: Any]]? {
        guard windowID != 0, let raw = UnsafeRawPointer(bitPattern: UInt(windowID)) else { return nil }
        var pointer: UnsafeRawPointer? = raw
        guard let windowArray = CFArrayCreate(kCFAllocatorDefault, &pointer, 1, nil) else { return nil }
        return CGWindowListCreateDescriptionFromArray(windowArray) as? [[String: Any]]
    }

    static func recoverySurface(windowID: UInt32, pid: pid_t) -> StashRecoverySurface? {
        guard let list = windowDescriptions(for: windowID) else { return nil }
        return recoveryWindows(from: list)?.first { $0.windowID == windowID && $0.pid == pid }
    }

    static func belongsToProcess(windowID: UInt32, pid: pid_t) -> Bool {
        guard let list = windowDescriptions(for: windowID) else { return false }
        return list.contains {
            ($0[kCGWindowNumber as String] as? UInt32) == windowID
                && ($0[kCGWindowOwnerPID as String] as? pid_t) == pid
        }
    }

    // A window number can exist a few refreshes before a usable rectangle.
    // Keep the owner in the inventory, never synthesize an origin at (0,0).
    private static func usableBounds(from info: [String: Any]) -> CGRect? {
        guard let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds),
              WindowRecoveryPolicy.isUsableFrame(rect) else { return nil }
        return rect
    }

    static func windowBounds(windowID: UInt32, pid: pid_t) -> CGRect? {
        recoverySurface(windowID: windowID, pid: pid)?.frame
    }

    static func frontmostWindow(atQuartz point: CGPoint) -> (windowID: UInt32, pid: pid_t)? {
        guard let hit = WindowSurfacePolicy.frontmostWindow(at: point, in: onScreenWindows() ?? []) else { return nil }
        return (hit.windowID, hit.pid)
    }

    /// Fresh, ordered metadata for a caller-owned synchronous observation pass.
    /// Never retain this across events or use it for rescue identity checks.
    static func onScreenWindows() -> [WindowSurfaceHit]? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        return list.compactMap { info in
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let windowID = info[kCGWindowNumber as String] as? UInt32,
                  let frame = usableBounds(from: info) else {
                return nil
            }
            return WindowSurfaceHit(
                windowID: windowID, pid: pid, frame: frame, layer: layer,
                alpha: info[kCGWindowAlpha as String] as? CGFloat ?? 1
            )
        }
    }

    @discardableResult
    static func setAlpha(windowID: UInt32, alpha: Float) -> Bool {
        guard windowID != 0, alpha.isFinite, (0...1).contains(alpha) else { return false }
        let status = CGSSetWindowAlpha(CGSMainConnectionID(), CInt(bitPattern: windowID), alpha)
        if status != .success {
            StashDiagnostics.recordFailure(
                category: .axError,
                event: "surface.alpha-failed",
                reason: "cgsError_\(status.rawValue)",
                details: [
                    "window": "\(windowID)",
                    "alpha": String(format: "%.2f", alpha),
                    "error": "\(status.rawValue)"
                ],
                throttleKey: "alpha:\(windowID):\(status.rawValue)"
            )
        }
        return status == .success
    }

    static func onScreenBounds(windowID: UInt32, pid: pid_t) -> CGRect? {
        WindowSurfacePolicy.onScreenBounds(windowID: windowID, pid: pid, in: onScreenWindows() ?? [])
    }
}
