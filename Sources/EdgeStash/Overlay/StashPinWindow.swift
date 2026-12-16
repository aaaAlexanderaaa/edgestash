import AppKit
import EdgeStashLogic
import QuartzCore

/// The floating pin control for an expanded stash. Lifecycle is a small
/// explicit phase machine (hidden → revealing → shown → hiding) so teardown
/// paths can call `conceal()` without the window having to intercept its own
/// `orderOut` to stay consistent.
final class StashPinWindow: NSPanel {
    var onToggle: (() -> Void)? {
        get { button.onToggle }
        set { button.onToggle = newValue }
    }

    private let button = StashPinButton()
    private var glideRevision: UInt = 0
    private var phase = Phase.hidden

    private enum Phase {
        case hidden
        case revealing
        case shown
        case hiding
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: PinControlPolicy.buttonSize, height: PinControlPolicy.buttonSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hidesOnDeactivate = false
        animationBehavior = .none
        level = .mainMenu
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        button.autoresizingMask = [.width, .height]
        contentView = button
        alphaValue = 0
    }

    override var canBecomeKey: Bool { false }

    func update(
        frames: PinControlFrames,
        visible: Bool,
        pinned: Bool,
        accent: NSColor,
        material: StashMaterial = .glass,
        reduceMotion: Bool
    ) {
        button.apply(pinned: pinned, accent: accent, material: material)
        setAcceptsActions(visible)
        if visible {
            surface(frames: frames, reduceMotion: reduceMotion)
        } else {
            tuckAway(frames: frames, reduceMotion: reduceMotion)
        }
    }

    /// Hard teardown: no animation, phase reset. Engine paths that tear the
    /// session down call this instead of ordering the panel out themselves.
    func conceal() {
        guard phase != .hidden || isVisible else { return }
        glideRevision &+= 1
        setAcceptsActions(false)
        phase = .hidden
        alphaValue = 0
        super.orderOut(nil)
    }

    private func setAcceptsActions(_ accepts: Bool) {
        guard button.acceptsActions != accepts else { return }
        button.acceptsActions = accepts
        ignoresMouseEvents = !accepts
    }

    private func surface(frames: PinControlFrames, reduceMotion: Bool) {
        switch phase {
        case .shown:
            if frame != frames.buttonFrame { setFrame(frames.buttonFrame, display: true) }
            if alphaValue != 1 { alphaValue = 1 }
        case .revealing:
            if frame != frames.buttonFrame { setFrame(frames.buttonFrame, display: true) }
        case .hiding, .hidden:
            phase = .revealing
            alphaValue = 0
            setFrame(frames.hiddenFrame, display: false)
            orderFront(nil)
            glide(
                to: frames.buttonFrame,
                alpha: 1,
                span: StashMotionPolicy.pinRevealSpan(reduceMotion: reduceMotion),
                settling: { [weak self] in
                    guard let self, self.phase == .revealing else { return }
                    self.phase = .shown
                }
            )
        }
    }

    private func tuckAway(frames: PinControlFrames, reduceMotion: Bool) {
        switch phase {
        case .hidden:
            break
        case .hiding:
            break
        case .revealing, .shown:
            phase = .hiding
            glide(
                to: frames.hiddenFrame,
                alpha: 0,
                span: StashMotionPolicy.pinRetireSpan(reduceMotion: reduceMotion),
                settling: { [weak self] in
                    guard let self, self.phase == .hiding else { return }
                    self.conceal()
                }
            )
        }
    }

    /// Departures accelerate, arrivals decelerate — the standard screen-edge
    /// motion pairing — so the timing function follows the direction.
    private func glide(to frame: CGRect, alpha: CGFloat, span: TimeInterval, settling: @escaping () -> Void) {
        glideRevision &+= 1
        let revision = glideRevision
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = span
            context.timingFunction = CAMediaTimingFunction(name: alpha > 0 ? .easeOut : .easeIn)
            animator().alphaValue = alpha
            animator().setFrame(frame, display: true)
        }, completionHandler: { [weak self] in
            if self?.glideRevision == revision { settling() }
        })
    }
}

private final class StashPinButton: NSView {
    var onToggle: (() -> Void)?
    var acceptsActions = false {
        didSet {
            setAccessibilityElement(acceptsActions)
            if !acceptsActions {
                pressed = false
                glyph.alphaValue = 1
                glass.highlight(at: nil)
            }
        }
    }
    private var pinned = false
    private var accent: NSColor?
    private var material: StashMaterial = .glass
    private var pressed = false
    private let glass = StashAppearanceSurface()
    private let glyph = NSImageView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installContent()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installContent()
    }

    private func installContent() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        addSubview(glass)
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        setAccessibilityElement(false)
        setAccessibilityRole(.checkBox)
        setAccessibilityLabel(L10n.pinPlace)
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        glyph.frame = CGRect(x: bounds.midX - 7, y: bounds.midY - 7, width: 14, height: 14)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Both children are decoration; all presses belong to the toggle.
        acceptsActions && super.hitTest(point) != nil ? self : nil
    }

    func apply(pinned: Bool, accent: NSColor, material: StashMaterial) {
        guard self.pinned != pinned || self.accent != accent || self.material != material else { return }
        self.pinned = pinned
        self.accent = accent
        self.material = material
        glass.apply(role: .disc, tint: accent, material: material)
        glyph.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        glyph.image?.isTemplate = true
        updateInk()
        setAccessibilityValue(pinned)
        toolTip = pinned ? L10n.pinRelease : L10n.pinPlace
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateInk()
    }

    private func updateInk() {
        guard let accent else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            glyph.contentTintColor = StashMaterialPainter.ink(on: accent)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard acceptsActions, let onToggle else { return false }
        onToggle()
        return true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        guard acceptsActions else { return }
        glass.highlight(at: convert(event.locationInWindow, from: nil))
        glyph.alphaValue = pressed ? 0.7 : 1
    }

    override func mouseExited(with event: NSEvent) {
        glass.highlight(at: nil)
        glyph.alphaValue = 1
    }

    override func mouseDown(with event: NSEvent) {
        guard acceptsActions else { return }
        pressed = true
        glyph.alphaValue = 0.7
    }

    override func mouseUp(with event: NSEvent) {
        let activate = acceptsActions && pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        glyph.alphaValue = 1
        if activate { onToggle?() }
    }
}
