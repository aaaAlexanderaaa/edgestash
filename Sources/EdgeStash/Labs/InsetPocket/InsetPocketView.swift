import AppKit
import EdgeStashLogic
import QuartzCore

/// Painted glass within the click-through surface; no captured window imagery.
final class InsetPocketView: NSView {
    private var strip = CGRect.zero
    private var edge: DisplayEdge = .left
    private var ready = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityRole(.image)
        setAccessibilityElement(true)
    }

    required init?(coder: NSCoder) { nil }

    func update(strip: CGRect, edge: DisplayEdge, ready: Bool) {
        guard self.strip != strip || self.edge != edge || self.ready != ready else { return }
        setNeedsDisplay(self.strip.union(strip))
        self.strip = strip
        self.edge = edge
        self.ready = ready
        setAccessibilityLabel(label)
    }

    private var label: String { L10n.text(edge == .left ? "labs.capture.insetPocket.stashLeft" : "labs.capture.insetPocket.stashRight") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.12
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(fade, forKey: "appear")
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = strip.insetBy(dx: 1, dy: 1)
        guard !rect.isEmpty else { return }
        StashMaterialPainter.paint(rect, material: .glass, tint: .controlAccentColor,
                                  strength: ready ? 1 : 0.58, circular: true)
        let radius = min(rect.width, rect.height) / 2
        let rim = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        rim.lineWidth = ready ? 2 : 1
        NSColor.white.withAlphaComponent(ready ? 0.95 : 0.48).setStroke()
        rim.stroke()

        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: NSColor.labelColor
        ])
        let size = text.size()
        let hasLabel = rect.height >= size.width + 44
        let cy = hasLabel ? rect.midY + size.width / 2 + 7 : rect.midY
        let direction: CGFloat = edge == .left ? -1 : 1
        let path = NSBezierPath()
        path.move(to: CGPoint(x: rect.midX - direction * 2.5, y: cy + 4))
        path.line(to: CGPoint(x: rect.midX + direction * 2.5, y: cy))
        path.line(to: CGPoint(x: rect.midX - direction * 2.5, y: cy - 4))
        path.lineWidth = 2
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        NSColor.labelColor.setStroke()
        path.stroke()
        guard hasLabel else { return }
        NSGraphicsContext.saveGraphicsState()
        let rotation = NSAffineTransform()
        rotation.translateX(by: rect.midX, yBy: rect.midY - 6)
        rotation.rotate(byDegrees: edge == .left ? 90 : -90)
        rotation.concat()
        text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
        NSGraphicsContext.restoreGraphicsState()
    }
}
