import AppKit
import EdgeStashLogic

enum StashColorResolver {
    private static let stripSaturation: CGFloat = 0.78
    private static let stripBrightness: CGFloat = 0.96

    static func stripColor(token: String) -> NSColor {
        if token == "adaptive" {
            return NSColor(name: nil) { appearance in
                Self.appearanceIsDark(appearance) ? .white : .black
            }
        }
        if let hue = StashTintPreset(rawValue: token)?.hueDegrees {
            return NSColor(
                hue: hue / 360,
                saturation: Self.stripSaturation,
                brightness: Self.stripBrightness,
                alpha: 1
            )
        }
        if token.hasPrefix("#"), let decoded = NSColor(decodingColorCode: token) {
            return decoded
        }
        if token == "graphite" { return .black }
        if token == "ivory" { return .white }
        return .white
    }

    /// Dark appearance detection via the system's own best-match ranking;
    /// an unknown appearance reads as light, the safer default for contrast.
    private static func appearanceIsDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
