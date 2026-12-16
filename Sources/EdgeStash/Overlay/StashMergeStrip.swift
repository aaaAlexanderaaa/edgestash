import AppKit
import EdgeStashLogic

struct StashMergeSegmentModel: Equatable {
    let id: ObjectIdentifier
    let color: NSColor
    let material: StashMaterial
    let title: String
    let icon: NSImage?
    let slotRect: CGRect
    let kind: StashOverlayKind
}

struct StashMergeStripModel: Equatable {
    let windowFrame: CGRect
    let edge: DisplayEdge
    let trackRect: CGRect
    let hitRect: CGRect
    let segments: [StashMergeSegmentModel]
    let labelWindowFrame: CGRect
    let labelSegments: [StashMergeSegmentModel]
    let activeID: ObjectIdentifier?
    var hoveredID: ObjectIdentifier?
    var showsLabels: Bool
}

final class StashMergeStrip: NSPanel, SpringPortalRail {
    var onHoverSegment: ((ObjectIdentifier?) -> Void)?
    var onClickSegment: ((ObjectIdentifier) -> Void)?

    private let content = StashMergeStripView()
    private let labels = StashMergeLabelsView()
    private let labelPanel: NSPanel
    private var model: StashMergeStripModel?

    init() {
        labelPanel = NSPanel(
            contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false
        )
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: MergeGroupPolicy.mouseOpaqueWidth,
                height: 200
            ),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        animationBehavior = .none
        level = .mainMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = content
        content.autoresizingMask = [.width, .height]
        content.onHover = { [weak self] id in self?.onHoverSegment?(id) }
        content.onClick = { [weak self] id in self?.onClickSegment?(id) }
        labelPanel.hidesOnDeactivate = false
        labelPanel.isOpaque = false
        labelPanel.backgroundColor = .clear
        labelPanel.hasShadow = false
        labelPanel.ignoresMouseEvents = true
        labelPanel.animationBehavior = .none
        labelPanel.level = .mainMenu
        labelPanel.collectionBehavior = collectionBehavior
        labelPanel.contentView = labels
        labels.autoresizingMask = [.width, .height]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func orderOut(_ sender: Any?) {
        content.endSpringHover()
        model = nil
        content.model = nil
        labels.model = nil
        labelPanel.orderOut(sender)
        super.orderOut(sender)
    }

    func present(_ model: StashMergeStripModel) {
        // The five-second discovery poll also reconciles merge groups. An
        // unchanged visible strip needs neither repainting nor window ordering.
        let labelsChanged = labelPanel.isVisible != model.showsLabels
            || (model.showsLabels && labelPanel.frame != model.labelWindowFrame)
        guard self.model != model || !isVisible || (content.normalWindowFrame ?? frame) != model.windowFrame || labelsChanged else { return }
        if self.model?.windowFrame != model.windowFrame || self.model?.segments != model.segments { content.endSpringHover() }
        self.model = model
        if (content.normalWindowFrame ?? frame) != model.windowFrame { setFrame(model.windowFrame, display: true) }
        content.model = model
        if !isVisible { orderFront(nil) }
        if model.showsLabels {
            labels.model = model
            if labelPanel.frame != model.labelWindowFrame {
                labelPanel.setFrame(model.labelWindowFrame, display: true)
            }
            if !labelPanel.isVisible { labelPanel.orderFront(nil) }
        } else {
            if labelPanel.isVisible { labelPanel.orderOut(nil) }
        }
    }

    func updateHover(_ id: ObjectIdentifier?) {
        guard var model, model.hoveredID != id else { return }
        model.hoveredID = id
        model.showsLabels = id != nil
        present(model)
    }

    func rearmHoverAfterMouseUp() {
        onHoverSegment?(segmentAtPointer())
    }

    func setSpringDragHandler(_ handler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?) {
        content.setSpringHandler(handler)
    }

    func springSegment(at point: CGPoint) -> ObjectIdentifier? {
        guard let model else { return nil }
        let local = CGPoint(x: point.x - model.windowFrame.minX, y: point.y - model.windowFrame.minY)
        return model.segments.first { $0.slotRect.contains(local) }?.id
    }

    func showSpringCue(at point: CGPoint?) {
        guard let point, let model, let id = springSegment(at: point),
              let segment = model.segments.first(where: { $0.id == id }) else {
            content.clearSpringCue()
            return
        }
        content.showSpringCue(rail: segment.slotRect, edge: model.edge, color: segment.color,
                              base: model.windowFrame, point: point)
    }

    func segmentAtPointer() -> ObjectIdentifier? {
        let local = content.convert(convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        return content.hit(at: local)
    }
}

private final class StashMergeStripView: SpringPortalRailView {
    var model: StashMergeStripModel? {
        didSet {
            needsDisplay = true
            if oldValue?.segments != model?.segments || oldValue?.windowFrame != model?.windowFrame {
                updateAccessibilitySegments()
            }
        }
    }
    var onHover: ((ObjectIdentifier?) -> Void)?
    var onClick: ((ObjectIdentifier) -> Void)?
    private var accessibleSegments: [ObjectIdentifier: StashMergeAccessibilityElement] = [:]

    private func updateAccessibilitySegments() {
        guard let model else {
            accessibleSegments.removeAll()
            setAccessibilityChildren([])
            setAccessibilityChildrenInNavigationOrder([])
            return
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        let old = accessibleSegments
        accessibleSegments.removeAll()
        let totals = model.segments.reduce(into: [String: Int]()) { $0[$1.title, default: 0] += 1 }
        var seen: [String: Int] = [:]
        // AppKit slots run from bottom to top. Read them from the top of the display.
        let children = model.segments.reversed().map { segment in
            let element = old[segment.id] ?? StashMergeAccessibilityElement()
            element.setAccessibilityRole(.button)
            if let total = totals[segment.title], total > 1 {
                let ordinal = (seen[segment.title] ?? 0) + 1
                seen[segment.title] = ordinal
                element.setAccessibilityLabel(String(format: L10n.text("merge.windowOrdinal"),
                                                     segment.title, ordinal, total))
            } else {
                element.setAccessibilityLabel(segment.title)
            }
            element.setAccessibilityParent(self)
            let local = convert(segment.slotRect, to: nil)
            element.setAccessibilityFrame(window?.convertToScreen(local) ?? .zero)
            let id = segment.id
            element.onPress = { [weak self, weak element] in
                guard let self, let element, self.accessibleSegments[id] === element,
                      self.window?.isVisible == true, let onClick = self.onClick else { return false }
                onClick(id)
                return true
            }
            accessibleSegments[segment.id] = element
            return element
        }
        setAccessibilityChildren(children)
        setAccessibilityChildrenInNavigationOrder(children)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard hit(at: point) != nil else { return nil }
        return super.hitTest(point) ?? self
    }

    override func mouseMoved(with event: NSEvent) { reportHover(event) }
    override func mouseEntered(with event: NSEvent) { reportHover(event) }
    override func mouseExited(with event: NSEvent) { onHover?(nil) }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let id = hit(at: point) {
            onClick?(id)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let model else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for segment in model.segments {
                let active = segment.id == model.activeID
                let hovered = segment.id == model.hoveredID
                let strength: CGFloat = (active ? 1 : (hovered ? 0.75 : 0.5))
                    * (segment.kind == .seamBeacon ? 0.5 : 1)
                let rail = segment.slotRect.insetBy(dx: 0, dy: 1)
                StashMaterialPainter.paint(
                    rail,
                    material: segment.material,
                    tint: segment.color,
                    strength: strength
                )
                if segment.kind == .seamBeacon {
                    StashGlassPainter.punchGap(StashGeometryPolicy.seamInnerGapRect(in: rail))
                }
            }
        }
    }

    private func reportHover(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        onHover?(hit(at: point))
    }

    func hit(at point: CGPoint) -> ObjectIdentifier? {
        guard let model else { return nil }
        return MergeGroupPolicy.hitSegment(at: point, in: model.hitRect, track: model.trackRect,
                                           segments: model.segments, slot: \.slotRect)?.id
    }
}

private final class StashMergeAccessibilityElement: NSAccessibilityElement, NSAccessibilityButton {
    private let elementID = "EdgeStash.merge.\(UUID().uuidString)"
    override func accessibilityIdentifier() -> String { elementID }
    var onPress: (() -> Bool)?
    override func accessibilityFrame() -> NSRect { super.accessibilityFrame() }
    override func accessibilityParent() -> Any? { super.accessibilityParent() }
    override func accessibilityLabel() -> String? { super.accessibilityLabel() }
    override func accessibilityPerformPress() -> Bool { onPress?() ?? false }
}

/// Labels never share the interactive window's footprint. WindowServer sees
/// an always-narrow rail and an independent mouse-transparent decoration.
private final class StashMergeLabelsView: NSView {
    var model: StashMergeStripModel? {
        didSet { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let model else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            for segment in model.labelSegments {
                drawLabel(for: segment, edge: model.edge,
                          emphasized: segment.id == model.activeID || segment.id == model.hoveredID)
            }
        }
    }

    private func drawLabel(for segment: StashMergeSegmentModel, edge: DisplayEdge, emphasized: Bool) {
        let iconSize: CGFloat = 18
        let padding: CGFloat = 8
        let text = segment.title as NSString
        // Text sits on a known fill even when the desktop behind it is patterned.
        let tint = segment.color.usingColorSpace(.sRGB) ?? segment.color
        let fill = (NSColor.windowBackgroundColor.usingColorSpace(.sRGB).flatMap {
            tint.blended(withFraction: emphasized ? 0.08 : 0.28, of: $0)
        } ?? tint).withAlphaComponent(1)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: StashMaterialPainter.ink(on: fill)
        ]
        let textSize = text.size(withAttributes: attributes)
        let iconSpan = segment.icon == nil ? 0 : iconSize + 6
        let width = min(max(ceil(textSize.width) + padding * 2 + iconSpan, 72), 140)
        let height: CGFloat = 28
        let x = edge == .left ? segment.slotRect.maxX + 10 : segment.slotRect.minX - 10 - width
        let y = segment.slotRect.midY - height / 2
        let capsule = CGRect(x: x, y: y, width: width, height: height)
        fill.setFill()
        NSBezierPath(roundedRect: capsule, xRadius: 14, yRadius: 14).fill()
        if let icon = segment.icon {
            icon.draw(
                in: CGRect(x: capsule.minX + padding, y: capsule.midY - iconSize / 2, width: iconSize, height: iconSize),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
        let textHeight = ceil(textSize.height)
        let textFrame = CGRect(x: capsule.minX + padding + iconSpan, y: capsule.midY - textHeight / 2,
                               width: width - padding * 2 - iconSpan, height: textHeight)
        text.draw(with: textFrame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                  attributes: attributes, context: nil)
    }

}
