import AppKit
import EdgeStashLogic
import UniformTypeIdentifiers

/// Desktop placeholder for a collapsed stash. Outer strip and seam beacon share
/// restore actions but draw as distinct presentations.
///
/// The whole panel is the hover and click target; the drawn pill is only the
/// visible affordance. A pill-sized target is unhittable at a seam, where the
/// pointer cannot be slammed into a bezel and a gentle approach crosses a
/// two-point strip in a single event.
final class StashMarkerWindow: NSPanel, SpringPortalRail {
    var onHoverEntered: (() -> Void)?
    var onHoverExited: (() -> Void)?
    var onClicked: (() -> Void)?

    private let markView = StashMarkerView()
    private var pointerInside = false
    var hasPointerInside: Bool { pointerInside }
    private var interactionEnabled = true
    private var disabledExplanation = ""
    private var currentEdge: DisplayEdge = .left
    private var explanationPanel: NSPanel?
    private var explanationTimer: Timer?
    /// A retired fade must not order out the signal that replaced it.
    struct FadeState {
        private(set) var presented = false
        private var generation: UInt = 0

        mutating func present() {
            generation &+= 1
            presented = true
        }

        mutating func dismiss() -> UInt? {
            guard presented else { return nil }
            generation &+= 1
            presented = false
            return generation
        }

        func allowsDismissal(_ ticket: UInt) -> Bool {
            !presented && generation == ticket
        }
    }

    private var fadeState = FadeState()
    private var presented: Bool { fadeState.presented }
    private var presentation: Presentation?

    private struct Presentation: Equatable {
        let kind: StashOverlayKind
        let edge: DisplayEdge
        let color: NSColor
        let material: StashMaterial
        let frame: CGRect
        let title: String
        let enabled: Bool
        let explanation: String
    }

    /// Placeholder frame until the first present; sized from the marker
    /// metrics so the placeholder already matches real geometry.
    init() {
        super.init(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: StashGeometryPolicy.outerPanelWidth,
                height: 240
            ),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        animationBehavior = .none
        level = .mainMenu
        // The marker is a permanent signal above every app's windows:
        // canJoinAllSpaces + fullScreenAuxiliary keep it visible on any Space
        // (including full-screen apps), and stationary keeps the system from
        // sweeping it aside during full-screen transitions.
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = markView
        markView.onPress = { [weak self] in
            guard let self, self.presented, self.isVisible, self.interactionEnabled,
                  let onClicked = self.onClicked else { return false }
            onClicked()
            return true
        }
        markView.autoresizingMask = [.width, .height]
        markView.addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
        )
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func present(
        kind: StashOverlayKind,
        edge: DisplayEdge,
        color: NSColor,
        material: StashMaterial = .glass,
        frame: CGRect,
        title: String,
        enabled: Bool,
        disabledExplanation: String,
        reduceMotion: Bool
    ) {
        let next = Presentation(
            kind: kind, edge: edge, color: color, material: material, frame: frame,
            title: title, enabled: enabled, explanation: disabledExplanation
        )
        let arriving = !presented || !isVisible
        guard presentation != next || arriving || (markView.normalWindowFrame ?? self.frame) != frame else { return }
        if presentation?.frame != frame || !enabled { markView.endSpringHover() }
        presentation = next
        fadeState.present()
        ignoresMouseEvents = false
        if interactionEnabled, !enabled, pointerInside {
            onHoverExited?()
        }
        if !interactionEnabled && enabled { pointerInside = false }
        interactionEnabled = enabled
        self.disabledExplanation = disabledExplanation
        currentEdge = edge
        markView.apply(kind: kind, edge: edge, color: color, material: material, title: title, enabled: enabled,
                       help: enabled ? nil : disabledExplanation)
        if (markView.normalWindowFrame ?? self.frame) != frame { setFrame(frame, display: true) }
        if arriving {
            fade(visible: true, reduceMotion: reduceMotion)
            orderFront(nil)
        }
    }

    func dismiss(reduceMotion: Bool) {
        pointerInside = false
        markView.highlight(at: nil)
        dismissExplanation()
        markView.endSpringHover()
        guard let ticket = fadeState.dismiss() else { return }
        ignoresMouseEvents = true
        markView.setAccessibilityElement(false)
        fade(visible: false, reduceMotion: reduceMotion) { [weak self] in
            guard let self, self.fadeState.allowsDismissal(ticket) else { return }
            self.orderOut(nil)
        }
    }

    func setSpringDragHandler(_ handler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?) {
        markView.setSpringHandler(handler)
    }

    static func springHit(_ point: CGPoint, kind: StashOverlayKind, edge: DisplayEdge, frame: CGRect) -> Bool {
        StashGeometryPolicy.visibleRailRect(kind: kind, edge: edge, in: frame).contains(point)
    }

    func springHit(_ point: CGPoint) -> Bool {
        guard presented, interactionEnabled, let p = presentation else { return false }
        return Self.springHit(point, kind: p.kind, edge: p.edge, frame: p.frame)
    }

    func showSpringCue(at point: CGPoint?) {
        guard let point, let p = presentation, presented, interactionEnabled, p.frame.contains(point) else {
            markView.clearSpringCue()
            return
        }
        let rail = StashGeometryPolicy.visibleRailRect(kind: p.kind, edge: p.edge,
                                                       in: CGRect(origin: .zero, size: p.frame.size))
        markView.showSpringCue(rail: rail, edge: p.edge, color: p.color, base: p.frame, point: point)
    }

    override func mouseEntered(with event: NSEvent) { highlight(event); reconcilePointer(inside: true) }
    override func mouseMoved(with event: NSEvent) { highlight(event); reconcilePointer(inside: true) }

    override func mouseExited(with event: NSEvent) {
        markView.highlight(at: nil)
        reconcilePointer(inside: false)
    }

    private func highlight(_ event: NSEvent) {
        guard presented, interactionEnabled else { return }
        markView.highlight(at: markView.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        guard presented else { return }
        reconcilePointer(inside: true)
        if interactionEnabled {
            onClicked?()
        } else {
            showDisabledExplanation()
        }
    }

    private func reconcilePointer(inside: Bool) {
        guard presented, inside != pointerInside else { return }
        pointerInside = inside
        guard interactionEnabled else { return }
        if inside {
            onHoverEntered?()
        } else {
            onHoverExited?()
        }
    }

    func showDisabledExplanation() {
        guard !disabledExplanation.isEmpty else { return }
        guard SpaceChangePolicy.shouldPresentSeamLimitationExplanation(
            alreadyAdvised: Preferences.shared.advisedSeamRevealLimitation
        ) else { return }
        Preferences.shared.advisedSeamRevealLimitation = true
        dismissExplanation()

        let width: CGFloat = 360
        let inset: CGFloat = 16
        let title = NSTextField(labelWithString: L10n.seamLimitationTitle)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.textColor = .labelColor
        title.drawsBackground = false
        title.isBezeled = false
        let body = NSTextField(wrappingLabelWithString: disabledExplanation)
        body.font = .systemFont(ofSize: 13, weight: .regular)
        body.textColor = .secondaryLabelColor
        body.drawsBackground = false
        body.isBezeled = false
        let bodySize = body.sizeThatFits(NSSize(width: width - inset * 2, height: 400))
        let titleHeight: CGFloat = 20
        let height = inset + titleHeight + 8 + bodySize.height + inset
        title.frame = CGRect(x: inset, y: height - inset - titleHeight, width: width - inset * 2, height: titleHeight)
        body.frame = CGRect(x: inset, y: inset, width: width - inset * 2, height: bodySize.height)

        let plate = StashLimitationPlateView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        plate.addSubview(title)
        plate.addSubview(body)

        let panel = NSPanel(
            contentRect: plate.bounds,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.level = .mainMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.contentView = plate

        let screen = self.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(frame) })
        let visible = screen?.visibleFrame ?? frame.insetBy(dx: -width, dy: -height)
        let preferredX = currentEdge == .left ? frame.maxX + 10 : frame.minX - width - 10
        let origin = CGPoint(
            x: min(max(preferredX, visible.minX + 8), visible.maxX - width - 8),
            y: min(max(frame.midY - height / 2, visible.minY + 8), visible.maxY - height - 8)
        )
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
        explanationPanel = panel
        explanationTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.dismissExplanation()
        }
    }

    private func dismissExplanation() {
        explanationTimer?.invalidate()
        explanationTimer = nil
        explanationPanel?.orderOut(nil)
        explanationPanel = nil
    }

    /// Arrivals get a beat to read as intentional; departures are quicker so
    /// the placeholder never lingers.
    private func fade(visible: Bool, reduceMotion: Bool, completion: (() -> Void)? = nil) {
        let duration: TimeInterval
        if reduceMotion {
            duration = 0.08
        } else {
            duration = visible ? 0.2 : 0.14
        }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = duration
            animator().alphaValue = visible ? 1 : 0
        }, completionHandler: completion)
    }
}

private final class StashLimitationPlateView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            StashGlassPainter.paintCapsule(bounds.insetBy(dx: 1, dy: 1), tint: .white, strength: 0.72)
        }
    }
}

/// A registered rail observes a native drag; it never accepts the drop or requests its data.
class SpringPortalRailView: NSView {
    private var springHandler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?
    private var dragSequence: Int?
    private var cue: CALayer?
    private(set) var normalWindowFrame: CGRect?

    func setSpringHandler(_ handler: ((CGPoint?, SpringPortalPolicy.Payload) -> Void)?) {
        if handler == nil {
            springHandler = nil
            dragSequence = nil
            clearSpringCue()
            unregisterDraggedTypes()
        } else {
            if springHandler == nil {
                registerForDraggedTypes([.fileURL, .string, .rtf, .rtfd, .png, .tiff,
                                         .init(UTType.image.identifier), .init(UTType.jpeg.identifier),
                                         .init(UTType.text.identifier)])
            }
            springHandler = handler
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { track(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        if sender == nil || dragSequence == sender?.draggingSequenceNumber { endSpringHover() }
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        if dragSequence == sender.draggingSequenceNumber { endSpringHover() }
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }

    private func track(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let springHandler, let window, window.isVisible, !window.ignoresMouseEvents,
              sender.draggingDestinationWindow === window else { return [] }
        let point = window.convertPoint(toScreen: sender.draggingLocation)
        guard (normalWindowFrame ?? window.frame).contains(point) else { endSpringHover(); return [] }
        let types = sender.draggingPasteboard.types ?? []
        let payload: SpringPortalPolicy.Payload
        if types.contains(.fileURL) { payload = .file }
        else if types.contains(where: { UTType($0.rawValue)?.conforms(to: .image) == true }) { payload = .image }
        else if types.contains(.rtfd) || types.contains(where: { UTType($0.rawValue)?.conforms(to: .text) == true }) { payload = .text }
        else { endSpringHover(); return [] }
        if let dragSequence, dragSequence != sender.draggingSequenceNumber { endSpringHover() }
        dragSequence = sender.draggingSequenceNumber
        springHandler(point, payload)
        return []
    }

    func endSpringHover() {
        let wasTracking = dragSequence != nil
        dragSequence = nil
        clearSpringCue()
        if wasTracking { springHandler?(nil, .unsupported) }
    }

    func showSpringCue(rail: CGRect, edge: DisplayEdge, color: NSColor, base: CGRect, point: CGPoint) {
        guard springHandler != nil, let window, !rail.isEmpty, let layer else { return }
        let width: CGFloat = 22
        let height = min(rail.height, 76)
        let y = min(max(point.y - base.minY - height / 2, rail.minY), rail.maxY - height)
        let rect = CGRect(x: edge == .left ? rail.minX : rail.maxX - width,
                          y: y, width: width, height: height)
        let expanded = base.union(rect.offsetBy(dx: base.minX, dy: base.minY))
        normalWindowFrame = base
        if window.frame != expanded {
            window.setFrame(expanded, display: true)
            setBoundsOrigin(CGPoint(x: expanded.minX - base.minX, y: expanded.minY - base.minY))
            needsLayout = true
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let highlight = cue ?? CALayer()
        highlight.frame = rect
        highlight.cornerRadius = min(8, height / 2)
        highlight.backgroundColor = color.withAlphaComponent(0.3).cgColor
        if cue == nil { cue = highlight; layer.addSublayer(highlight) }
        CATransaction.commit()
    }

    func clearSpringCue() {
        cue?.removeFromSuperlayer()
        cue = nil
        guard let base = normalWindowFrame else { return }
        normalWindowFrame = nil
        window?.setFrame(base, display: true)
        setBoundsOrigin(.zero)
        needsLayout = true
    }
}

private final class StashMarkerView: SpringPortalRailView {
    var onPress: (() -> Bool)?
    private var kind: StashOverlayKind = .outerStrip
    private var edge: DisplayEdge = .left
    private var enabled = true
    private let glass = StashAppearanceSurface()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        glass.autoresizingMask = [.width, .height]
        addSubview(glass)
    }

    override func layout() {
        super.layout()
        glass.frame = normalWindowFrame.map { CGRect(origin: .zero, size: $0.size) } ?? bounds
    }

    func apply(kind: StashOverlayKind, edge: DisplayEdge, color: NSColor, material: StashMaterial,
               title: String, enabled: Bool, help: String?) {
        self.kind = kind
        self.edge = edge
        self.enabled = enabled
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityHelp(help)
        setAccessibilityEnabled(enabled)
        glass.apply(role: .rail(kind: kind, edge: edge, enabled: enabled), tint: color, material: material)
        if !enabled { glass.highlight(at: nil) }
        needsDisplay = true
    }

    func highlight(at point: CGPoint?) { glass.highlight(at: point) }

    override func accessibilityPerformPress() -> Bool { onPress?() ?? false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !enabled else { return }
        let mark = StashGeometryPolicy.visibleRailRect(kind: kind, edge: edge, in: bounds)
        guard !mark.isEmpty else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let badge = CGRect(x: mark.midX - 4, y: mark.midY - 4, width: 8, height: 8)
            NSColor.disabledControlTextColor.withAlphaComponent(0.72).setStroke()
            let path = NSBezierPath(ovalIn: badge)
            path.lineWidth = 1.25
            path.stroke()
            let slash = NSBezierPath()
            slash.move(to: CGPoint(x: badge.minX + 1.5, y: badge.minY + 1.5))
            slash.line(to: CGPoint(x: badge.maxX - 1.5, y: badge.maxY - 1.5))
            slash.lineWidth = 1.1
            slash.stroke()
        }
    }
}
