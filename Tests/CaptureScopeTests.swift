import Foundation
import EdgeStashLogic

func runCaptureScopeTests(_ expect: (Bool, String) -> Void) {
    for member in [false, true] {
        for excluded in [false, true] {
            expect(CaptureScopePolicy.admitsPassiveDrag(bundleID: "test.app", scope: .selectedApps,
                whitelisted: member, excluded: excluded) == member,
                "selected-apps admission uses only whitelist membership")
            expect(CaptureScopePolicy.admitsPassiveDrag(bundleID: "test.app", scope: .allAppsExceptExcluded,
                whitelisted: member, excluded: excluded) == !excluded,
                "all-apps admission uses only explicit exclusions")
        }
    }

    let bounds = CGRect(x: 20, y: 20, width: 600, height: 400)
    func oneOff(standard: Bool = true, minimized: Bool? = false, fullScreen: Bool? = false,
                numbered: Bool = true, frame: CGRect? = nil) -> Bool {
        CaptureScopePolicy.admitsExplicitOneOff(isStandard: standard, minimized: minimized,
            fullScreen: fullScreen, hasWindowNumber: numbered, frame: frame)
    }
    expect(oneOff(frame: bounds), "explicit capture of a standard window needs no app membership")
    expect(!oneOff(standard: false, frame: bounds) && !oneOff(numbered: false, frame: bounds),
           "one-off capture rejects nonstandard and unidentified windows")
    expect(!oneOff(minimized: true, frame: bounds) && !oneOff(minimized: nil, frame: bounds)
        && !oneOff(fullScreen: true, frame: bounds) && !oneOff(fullScreen: nil, frame: bounds),
           "one-off capture requires a known nonminimized, non-full-screen state")
    expect(!oneOff() && !oneOff(frame: .zero), "one-off capture requires usable geometry")
}
