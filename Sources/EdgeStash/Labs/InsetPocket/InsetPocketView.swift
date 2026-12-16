import AppKit
import EdgeStashLogic
import QuartzCore

/// Painted glass drop zone within the click-through surface; no captured window imagery.
/// Its drawn bounds match the exact 8–52pt commit band.
final class InsetPocketView: NSView {
    private(set) var strip = CGRect.zero
    private var edge: DisplayEdge = .left
    private var ready = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        setAccessibilityRole(.image)
        setAccessibilityElement(true)
    }

    required init?(coder: NSCoder) { nil }

    override var isOpaque: Bool { false }

    func update(strip: CGRect, edge: DisplayEdge, ready: Bool) {
        guard self.strip != strip || self.edge != edge || self.ready != ready else { return }
        self.strip = strip
        self.edge = edge
        self.ready = ready
        setAccessibilityLabel(label)
        needsDisplay = true
    }

    private var label: String {
        L10n.text(edge == .left ? "labs.capture.insetPocket.stashLeft" : "labs.capture.insetPocket.stashRight")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.65
        fade.toValue = 1
        fade.duration = 0.12
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(fade, forKey: "appear")
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = strip.insetBy(dx: 1.5, dy: 1.5)
        guard !rect.isEmpty else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tint = NSColor.controlAccentColor
            let radius = min(14, min(rect.width, rect.height) / 2)
            let plate = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

            // Distinct preview vs armed visual state so the user immediately
            // sees where the 8–52pt drop zone sits and when releasing commits.
            if ready {
                StashMaterialPainter.paint(rect, material: .glass, tint: tint, strength: 1.0, circular: false)
                tint.withAlphaComponent(0.32).setFill()
                plate.fill()
            } else {
                StashMaterialPainter.paint(rect, material: .glass, tint: tint, strength: 0.45, circular: false)
                NSColor.windowBackgroundColor.withAlphaComponent(0.28).setFill()
                plate.fill()
            }

            let rim = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            rim.lineWidth = ready ? 2.2 : 1.2
            if !ready {
                let dash: [CGFloat] = [5, 4]
                rim.setLineDash(dash, count: dash.count, phase: 0)
            }
            (ready ? NSColor.white.withAlphaComponent(0.95) : tint.withAlphaComponent(0.75)).setStroke()
            rim.stroke()

            let ink: NSColor = ready ? StashMaterialPainter.ink(on: tint) : .labelColor
            let text = NSAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: ready ? .bold : .semibold),
                .foregroundColor: ink
            ])
            let size = text.size()
            let hasLabel = rect.height >= size.width + 48
            let cy = hasLabel ? rect.midY + size.width / 2 + 10 : rect.midY
            let direction: CGFloat = edge == .left ? -1 : 1
            let path = NSBezierPath()
            path.move(to: CGPoint(x: rect.midX - direction * 3.5, y: cy + 5))
            path.line(to: CGPoint(x: rect.midX + direction * 3.5, y: cy))
            path.line(to: CGPoint(x: rect.midX - direction * 3.5, y: cy - 5))
            path.lineWidth = ready ? 2.4 : 2.0
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            ink.setStroke()
            path.stroke()
            guard hasLabel else { return }
            NSGraphicsContext.saveGraphicsState()
            let rotation = NSAffineTransform()
            rotation.translateX(by: rect.midX, yBy: rect.midY - 8)
            rotation.rotate(byDegrees: edge == .left ? 90 : -90)
            rotation.concat()
            text.draw(at: CGPoint(x: -size.width / 2, y: -size.height / 2))
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}
