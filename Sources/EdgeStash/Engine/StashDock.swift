import AppKit
import ApplicationServices
import CoreGraphics
import EdgeStashLogic

enum StashDock {
    typealias Hit = (bundleID: String?, windowTitle: String?)
    private static var lastDown: (at: Date, inDock: Bool, bundleID: String?, windowTitle: String?, focusedBefore: UInt32?, thumbnailPID: pid_t?)?
    private static let intentWindow: TimeInterval = 0.8

    static func noteMouseDown(atQuartz point: CGPoint, control: WindowControlPort) {
        let inDock = isDockPoint(StashGeometryPolicy.appKitHitPoint(
            fromQuartz: point, primaryHeight: DisplayCatalog.primaryHeight()))
        if inDock, let hit = hit(atQuartz: point, control: control) {
            let focusedBefore: UInt32?
            if hit.windowTitle != nil, let front = NSWorkspace.shared.frontmostApplication,
               let focused = control.focusedWindow(of: AXUIElementCreateApplication(front.processIdentifier)) {
                focusedBefore = control.windowID(of: focused)
            } else { focusedBefore = nil }
            lastDown = (Date(), true, hit.bundleID, hit.windowTitle, focusedBefore, nil)
        } else {
            lastDown = (Date(), inDock, nil, nil, nil, nil)
        }
    }

    static func hasRecentClick(now: Date = Date()) -> Bool {
        guard let lastDown, lastDown.inDock else { return false }
        return now.timeIntervalSince(lastDown.at) <= intentWindow
    }

    static func clickedBundleID() -> String? {
        lastDown?.bundleID
    }

    static func clickedWindowTitle() -> String? {
        lastDown?.windowTitle
    }

    static func focusedWindowBeforeClick() -> UInt32? { lastDown?.focusedBefore }

    static func bindThumbnail(to bundleID: String, pid: pid_t) -> Bool {
        guard var click = lastDown, click.windowTitle != nil else { return false }
        guard click.bundleID == nil || click.bundleID == bundleID,
              click.thumbnailPID == nil || click.thumbnailPID == pid else { return false }
        click.bundleID = bundleID
        click.thumbnailPID = pid
        lastDown = click
        return true
    }

    static func consumeRecentClick() {
        lastDown = nil
    }

    /// Best-effort Dock identity: an app icon title matches the running name;
    /// a minimized tile or peek thumbnail uses the window title.
    private static func hit(atQuartz point: CGPoint, control: WindowControlPort) -> Hit? {
        guard let dock = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == dockProcessBundleID
        }) else {
            return nil
        }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        let running = NSWorkspace.shared.runningApplications
        return control.dockHit(in: app, point: point) { subrole, title in
            let matchedApp = title.flatMap { name in
                running.first { $0.localizedName == name }
            }
            switch DockItemPolicy.kind(
                subrole: subrole,
                title: title,
                appLocalizedName: matchedApp?.localizedName
            ) {
            case .applicationIcon:
                return (matchedApp?.bundleIdentifier, nil)
            case .windowThumbnail:
                return (nil, title)
            case .other:
                return nil
            }
        }
    }

    static func isDockPoint(_ point: CGPoint) -> Bool {
        let screens = NSScreen.screens
        guard let index = screens.firstIndex(where: { $0.frame.contains(point) }) else { return false }
        let screen = screens[index]
        guard let side = Preferences.shared.resolvedDockSide() else { return false }
        let depth = reservedDepth(screen: screen, side: side)
        let measurement = DockMeasurement(depth: depth, revealsOnApproach: depth == nil)
        let hit = DockHitPolicy.contains(point, screenFrame: screen.frame, side: side, measurement: measurement) {
            dockRun(screen: screen, side: side)
        }
        guard hit, depth == nil, side == "left" || side == "right" else { return hit }
        // A parked Dock does not own the first 12pt of every other display.
        let displays = DisplayCatalog.cgGeometries(screens: screens)
        return DisplayEdgePolicy.blockedDockSide(for: displays[index], in: displays, dockSide: side) == side
    }

    /// Exact depth the visible Dock reserves on this side, read from the gap
    /// between the full screen frame and the usable visible frame. The bottom
    /// gap excludes the menu bar because the menu bar only shortens the frame
    /// from the top. A parked Dock reserves nothing and reports nil.
    private static func reservedDepth(screen: NSScreen, side: String) -> CGFloat? {
        switch side {
        case "bottom":
            let depth = screen.visibleFrame.minY - screen.frame.minY
            return depth > 1 ? depth : nil
        case "left", "right":
            let depth = side == "left" ? screen.visibleFrame.minX - screen.frame.minX
                                       : screen.frame.maxX - screen.visibleFrame.maxX
            return depth > 1 ? depth : nil
        default:
            return nil
        }
    }

    private static let dockProcessBundleID = "com.apple.dock"

    /// Reads the Dock's on-screen footprint from the window server: the
    /// union of on-screen Dock-owned windows sitting below normal window
    /// level along the owning rail. Returns the run's length and midpoint
    /// along the owned axis, or nil when the server exposes nothing usable.
    private static func dockRun(screen: NSScreen, side: String) -> (extent: CGFloat, midpoint: CGFloat)? {
        guard side == "left" || side == "right" || side == "bottom" else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)
        guard let windows = list as? [[String: Any]] else { return nil }

        let primaryHeight = DisplayCatalog.primaryHeight()
        let railBand = dockRailBand(screen: screen, side: side)
        var union: CGRect?
        for window in windows {
            guard let pid = window[kCGWindowOwnerPID as String] as? Int32,
                  NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == dockProcessBundleID,
                  let layer = window[kCGWindowLayer as String] as? Int, layer < 0,
                  let rawBounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: rawBounds as CFDictionary),
                  WindowRecoveryPolicy.isUsableFrame(frame) else { continue }
            let bounds = StashGeometryPolicy.appKitRect(fromQuartz: frame, primaryHeight: primaryHeight)
            guard railBand.intersects(bounds) else { continue }
            union = union?.union(bounds) ?? bounds
        }
        guard let dockFrame = union else { return nil }
        if side == "bottom" {
            return (dockFrame.width, dockFrame.midX)
        }
        return (dockFrame.height, dockFrame.midY)
    }

    /// The strip of the display the Dock can occupy on its owning side, used
    /// only to decide which server windows belong to the rail.
    private static func dockRailBand(screen: NSScreen, side: String) -> CGRect {
        let frame = screen.frame
        let depth = reservedDepth(screen: screen, side: side) ?? 80
        switch side {
        case "bottom":
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: depth)
        case "left":
            return CGRect(x: frame.minX, y: frame.minY, width: depth, height: frame.height)
        default:
            return CGRect(x: frame.maxX - depth, y: frame.minY, width: depth, height: frame.height)
        }
    }
}
