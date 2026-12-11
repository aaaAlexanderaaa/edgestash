import AppKit
import EdgeStashLogic

/// Settings-only teaching light. Preview, not a strip or beacon.
final class EdgeHaloWindow: NSPanel {
    private let band = StashAppearanceSurface()
    private var presentedKind: DisplayEdgePreviewKind?
    private var presentationID: UInt = 0

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        contentView = band
        band.autoresizingMask = [.width, .height]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func show(kind: DisplayEdgePreviewKind, frame: CGRect, reduceMotion: Bool) {
        guard presentedKind != kind || self.frame != frame || !isVisible else { return }
        let needsReveal = presentedKind == nil || !isVisible
        presentedKind = kind
        presentationID &+= 1
        band.apply(role: .halo(kind), tint: SettingsTheme.ColorToken.railNSColor())
        if self.frame != frame { setFrame(frame, display: true) }
        guard needsReveal else { return }
        if !isVisible { alphaValue = 0 }
        orderFront(nil)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0.12 : 0.22
            animator().alphaValue = 1
        }
    }

    func hide(reduceMotion: Bool) {
        guard presentedKind != nil else { return }
        presentedKind = nil
        presentationID &+= 1
        let hiding = presentationID
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = reduceMotion ? 0.12 : 0.18
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.presentationID == hiding else { return }
            self.orderOut(nil)
        })
    }
}
