import Foundation

public enum CaptureScope: String, Codable {
    case selectedApps
    case allAppsExceptExcluded
}

public enum CaptureScopePolicy {
    public static func admitsPassiveDrag(bundleID: String, scope: CaptureScope,
                                         whitelisted: Bool, excluded: Bool) -> Bool {
        switch scope {
        case .selectedApps: return whitelisted
        case .allAppsExceptExcluded: return !excluded
        }
    }

    public static func admitsExplicitOneOff(isStandard: Bool, minimized: Bool?, fullScreen: Bool?,
                                            hasWindowNumber: Bool, frame: CGRect?) -> Bool {
        StashSessionPolicy.mayCapture(isStandard: isStandard, minimized: minimized,
            fullScreen: fullScreen, hasWindowNumber: hasWindowNumber, frame: frame)
    }
}
