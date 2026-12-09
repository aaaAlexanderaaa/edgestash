import AppKit
import EdgeStashLogic
import SwiftUI

func stripTintTitle(for token: String) -> String {
    if token == "custom" || token.hasPrefix("#") { return L10n.tintCustom }
    return L10n.text("tint.\((StashTintPreset(rawValue: token) ?? .ivory).rawValue)")
}

/// One opening of the shared color panel belongs to one visible app editor.
final class CustomTintPicker: NSObject {
    private static weak var active: CustomTintPicker?
    private let panel: NSColorPanel
    private let previousTitle: String
    private let previouslyContinuous: Bool
    private var commit: ((String) -> Void)?

    init(title: String, startingFrom base: NSColor, commit: @escaping (String) -> Void) {
        CustomTintPicker.active?.retire(hidePanel: false)
        let panel = NSColorPanel.shared
        self.panel = panel
        previousTitle = panel.title
        previouslyContinuous = panel.isContinuous
        self.commit = commit
        super.init()
        Self.active = self
        panel.title = title
        panel.color = base
        panel.isContinuous = false
        panel.setTarget(self)
        panel.setAction(#selector(panelColorChanged))
        NotificationCenter.default.addObserver(self, selector: #selector(panelWillClose),
                                              name: NSWindow.willCloseNotification, object: panel)
    }

    func present() {
        guard Self.active === self else { return }
        panel.makeKeyAndOrderFront(nil)
    }

    static func dismissActive() { active?.dismiss() }
    func dismiss() { retire(hidePanel: true) }

    @objc private func panelColorChanged(_ sender: NSColorPanel) {
        guard Self.active === self, sender === panel, let code = sender.color.encodedColorCode else { return }
        commit?("#\(code)")
    }

    @objc private func panelWillClose(_ notification: Notification) { retire(hidePanel: false) }

    private func retire(hidePanel: Bool) {
        guard Self.active === self else { return }
        Self.active = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: panel)
        panel.setAction(nil)
        panel.setTarget(nil)
        panel.title = previousTitle
        panel.isContinuous = previouslyContinuous
        commit = nil
        if hidePanel { panel.orderOut(nil) }
    }
}

// MARK: - Menu plumbing

struct MenuChoice: Identifiable {
    var id: String { title }
    let title: String
    var image: NSImage? = nil
    var isSelected: Bool = false
    var isEnabled: Bool = true
    let action: () -> Void
}

/// A compact pull-down field: optional leading glyph, title, hairline capsule
/// chrome.
struct FieldMenu: View {
    let title: String
    var minWidth: CGFloat = 96
    var leadingImage: NSImage? = nil
    var alignment: Alignment = .leading
    let choices: [MenuChoice]

    var body: some View {
        Menu {
            ForEach(choices) { choice in
                Toggle(isOn: Binding(get: { choice.isSelected }, set: { selected in
                    if selected { choice.action() }
                })) {
                    fieldLabel(title: choice.title, image: choice.image)
                }
                .disabled(!choice.isEnabled)
            }
        } label: {
            HStack(spacing: 7) {
                if let leadingImage {
                    Image(nsImage: leadingImage)
                }
                Text(title)
                    .font(.callout)
                    .lineLimit(1)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: alignment)
        }
        .frame(width: minWidth, alignment: alignment)
    }
}

/// A row of glass-rail chips. Each chip is painted with the same plate +
/// wash + specular as the desktop rail, so the color you tap is the color
/// you get after the glass lens.
struct GlassTintPicker: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var customPanel: CustomTintPicker?
    let colorName: String
    let panelTitle: String
    var material: StashMaterial = .glass
    let onColorChange: (String) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 24), spacing: 6)], alignment: .leading, spacing: 7) {
            ForEach(StashTintPreset.allCases, id: \.rawValue) { preset in
                let key = preset.rawValue
                glassChipButton(key: key, tint: resolvedTint(for: key), selected: colorName == key) {
                    customPanel?.dismiss()
                    onColorChange(key)
                }
            }
            glassChipButton(
                key: "custom",
                tint: customTint,
                selected: colorName.hasPrefix("#"),
                customMark: true
            ) {
                let session = CustomTintPicker(title: panelTitle, startingFrom: resolvedTint(for: colorName),
                                               commit: onColorChange)
                customPanel = session
                session.present()
            }
        }
        .onDisappear { customPanel?.dismiss() }
    }

    private var customTint: NSColor {
        if colorName.hasPrefix("#"), let stored = NSColor(decodingColorCode: colorName) {
            return stored
        }
        return NSColor(srgbRed: 1, green: 0.78, blue: 0.16, alpha: 1)
    }

    private func resolvedTint(for key: String) -> NSColor {
        if key == "adaptive" {
            return colorScheme == .dark ? .white : .black
        }
        return Preferences.stripColor(token: key)
    }

    private func glassChipButton(
        key: String,
        tint: NSColor,
        selected: Bool,
        customMark: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let title = stripTintTitle(for: key)
        return Button(action: action) {
            Image(nsImage: glassRailChipImage(
                tint: tint,
                selected: selected,
                colorScheme: colorScheme,
                customMark: customMark,
                material: material
            ))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }
}

@ViewBuilder
private func fieldLabel(title: String, image: NSImage?) -> some View {
    if let image {
        Label {
            Text(title)
        } icon: {
            Image(nsImage: image)
        }
    } else {
        Text(title)
    }
}

// MARK: - Glyph drawing

extension View {
    @ViewBuilder
    func menuIndicatorSuppressed() -> some View {
        if #available(macOS 13.0, *) {
            self.menuIndicator(.hidden)
        } else {
            self
        }
    }
}

private func glyphCanvas(size: CGFloat, draw: (NSRect) -> Void) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    draw(NSRect(origin: .zero, size: image.size))
    image.unlockFocus()
    image.isTemplate = false
    return image
}

/// Mini glass rail painted with the live desktop recipe, on a mid-tone
/// desktop stand-in so the wash is readable.
func glassRailChipImage(
    tint: NSColor,
    selected: Bool,
    colorScheme: ColorScheme,
    customMark: Bool,
    material: StashMaterial = .glass
) -> NSImage {
    let size = NSSize(width: 22, height: 36)
    let image = NSImage(size: size)
    image.lockFocus()
    let bounds = NSRect(origin: .zero, size: size)
    let desktop = colorScheme == .dark
        ? NSColor(srgbRed: 0.16, green: 0.18, blue: 0.22, alpha: 1)
        : NSColor(srgbRed: 0.42, green: 0.52, blue: 0.64, alpha: 1)
    let clip = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
    clip.addClip()
    desktop.setFill()
    NSBezierPath(rect: bounds).fill()

    let rail = bounds.insetBy(dx: 7, dy: 4)
    StashMaterialPainter.paint(rail, material: material, tint: tint, strength: 1)

    if customMark {
        let mark = NSBezierPath()
        mark.move(to: NSPoint(x: bounds.midX - 3.2, y: 7))
        mark.line(to: NSPoint(x: bounds.midX + 3.2, y: 7))
        NSColor.white.withAlphaComponent(0.85).setStroke()
        mark.lineWidth = 1.2
        mark.lineCapStyle = .round
        mark.stroke()
    }

    let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.6, dy: 0.6), xRadius: 5.4, yRadius: 5.4)
    ring.lineWidth = selected ? 2 : 1
    if selected {
        NSColor.controlAccentColor.setStroke()
    } else {
        NSColor.white.withAlphaComponent(colorScheme == .dark ? 0.22 : 0.28).setStroke()
    }
    ring.stroke()
    image.unlockFocus()
    image.isTemplate = false
    return image
}

/// Mini window with accent-filled bars marking the edges a stash may use.
func edgeGlyphImage(side: String, size: CGFloat = 14, colorScheme: ColorScheme, enabled: Bool = true) -> NSImage {
    glyphCanvas(size: size) { fullRect in
        let rect = fullRect.insetBy(dx: 1.4, dy: 1.4)
        let radius: CGFloat = 3
        let quiet = colorScheme == .dark
            ? NSColor.white.withAlphaComponent(enabled ? 0.22 : 0.11)
            : NSColor.black.withAlphaComponent(enabled ? 0.20 : 0.09)
        let loud = SettingsTheme.ColorToken.railNSColor(enabled: enabled)

        quiet.setStroke()
        let outline = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        outline.lineWidth = 1.2
        outline.stroke()

        let barThickness: CGFloat = 2.6
        let verticalInset: CGFloat = 3.2
        loud.setFill()

        if StashSessionPolicy.snapSideAllows(edge: .left, snapSide: side) {
            NSBezierPath(roundedRect: NSRect(
                x: rect.minX,
                y: rect.minY + verticalInset,
                width: barThickness,
                height: rect.height - verticalInset * 2
            ), xRadius: 1.3, yRadius: 1.3).fill()
        }
        if StashSessionPolicy.snapSideAllows(edge: .right, snapSide: side) {
            NSBezierPath(roundedRect: NSRect(
                x: rect.maxX - barThickness,
                y: rect.minY + verticalInset,
                width: barThickness,
                height: rect.height - verticalInset * 2
            ), xRadius: 1.3, yRadius: 1.3).fill()
        }
    }
}
