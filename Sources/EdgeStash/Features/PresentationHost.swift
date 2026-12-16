import AppKit

enum PresentationSurfaceID: String, CaseIterable {
    case settingsWindow = "settings_window"
    case settingsHalo = "settings_halo_preview"
    case stashMarker = "stash_marker"
    case mergeStrip = "merge_strip"
    case pinControl = "pin_control"
    case slideSheen = "slide_sheen"
    case seamLimitation = "seam_limitation_explanation"
    case colorTintPicker = "color_tint_picker"
    case rescueAlert = "rescue_needs_accessibility_alert"
    case modalAlert = "modal_alert_engine"
    case perfRecorderError = "performance_recording_error"
    case perfReportSave = "performance_report_save"
    case failureReportError = "failure_report_error"
    case failureReportSave = "failure_report_save"
    case insetPocket = "lab_inset_pocket"
    case hoverRoster = "lab_hover_roster"
    case quickRecallHud = "lab_quick_recall_hud"
    case deckSuggestion = "lab_deck_suggestion"
}

struct PresentationIntent {
    enum Placement {
        case panel(frame: CGRect, ignoresMouseEvents: Bool, acceptsKeyInput: Bool)
        case popover(anchor: NSView, rect: CGRect, edge: NSRectEdge)
    }

    let surfaceID: PresentationSurfaceID
    let placement: Placement
    let content: NSView
    let releaseContentOnDismiss: Bool
    let dismissOnSpaceChange: Bool

    init(surfaceID: PresentationSurfaceID, frame: CGRect, content: NSView,
         ignoresMouseEvents: Bool = false, acceptsKeyInput: Bool = false,
         releaseContentOnDismiss: Bool = true, dismissOnSpaceChange: Bool = true) {
        self.surfaceID = surfaceID
        self.placement = .panel(frame: frame, ignoresMouseEvents: ignoresMouseEvents, acceptsKeyInput: acceptsKeyInput)
        self.content = content
        self.releaseContentOnDismiss = releaseContentOnDismiss
        self.dismissOnSpaceChange = dismissOnSpaceChange
    }

    init(surfaceID: PresentationSurfaceID, relativeTo rect: CGRect, of anchor: NSView,
         preferredEdge: NSRectEdge, content: NSView,
         releaseContentOnDismiss: Bool = true, dismissOnSpaceChange: Bool = true) {
        self.surfaceID = surfaceID
        self.placement = .popover(anchor: anchor, rect: rect, edge: preferredEdge)
        self.content = content
        self.releaseContentOnDismiss = releaseContentOnDismiss
        self.dismissOnSpaceChange = dismissOnSpaceChange
    }
}

struct PresentationToken: Hashable {
    fileprivate let surfaceID: PresentationSurfaceID
    fileprivate let id = UUID()
}

private final class SurfacePanel: NSPanel {
    let acceptsKeyInput: Bool
    override var canBecomeKey: Bool { acceptsKeyInput }
    override var canBecomeMain: Bool { false }

    init(frame: CGRect, ignoresMouseEvents: Bool, acceptsKeyInput: Bool,
         level: NSWindow.Level = .floating, hasShadow: Bool = true) {
        self.acceptsKeyInput = acceptsKeyInput
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        self.ignoresMouseEvents = ignoresMouseEvents
        isReleasedWhenClosed = false
        isFloatingPanel = true
        self.level = level
        self.hasShadow = hasShadow
        isOpaque = false
        backgroundColor = .clear
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }
}

@MainActor
final class PresentationHost {
    enum DismissReason { case trustLoss, engineSuspended, spaceChanged, termination }
    private struct Entry {
        let token: PresentationToken
        let dismissOnSpaceChange: Bool
        var close: (() -> Void)?
    }

    private var entries: [PresentationSurfaceID: Entry] = [:]
    private var dismissingAll = false
    private let presentSurface: ((PresentationIntent) -> () -> Void)?

    init(presentSurface: ((PresentationIntent) -> () -> Void)? = nil) {
        self.presentSurface = presentSurface
    }

    var activeTokenCount: Int { entries.count }

    func isActive(_ token: PresentationToken) -> Bool { entries[token.surfaceID]?.token == token }

    @discardableResult
    func present(intent: PresentationIntent, register: (PresentationToken) -> Void = { _ in }) -> PresentationToken {
        let token = PresentationToken(surfaceID: intent.surfaceID)
        guard !dismissingAll else { return token }
        let previous = entries.updateValue(Entry(token: token, dismissOnSpaceChange: intent.dismissOnSpaceChange),
                                           forKey: intent.surfaceID)
        register(token)
        previous?.close?()
        guard isActive(token) else { return token }

        let release = intent.releaseContentOnDismiss
        if let presentSurface {
            let close = presentSurface(intent)
            if isActive(token) { entries[intent.surfaceID]?.close = close } else { close() }
            return token
        }
        switch intent.placement {
        case let .panel(frame, ignoresMouse, acceptsKey):
            let isPocket = intent.surfaceID == .insetPocket
            let panel = SurfacePanel(
                frame: frame,
                ignoresMouseEvents: ignoresMouse,
                acceptsKeyInput: acceptsKey,
                level: isPocket ? .mainMenu : .floating,
                hasShadow: !isPocket
            )
            // AppKit's default panel zoom changes the WindowServer frame
            // during a drag. The pocket view already supplies its own fade.
            if isPocket { panel.animationBehavior = .none }
            guard isActive(token) else { return token }
            entries[intent.surfaceID]?.close = {
                panel.orderOut(nil)
                if release { panel.contentView = nil }
                panel.close()
            }
            panel.contentView = intent.content
            guard isActive(token) else { return token }
            if acceptsKey { panel.makeKeyAndOrderFront(nil) } else { panel.orderFrontRegardless() }
        case let .popover(anchor, rect, edge):
            let popover = NSPopover()
            let controller = NSViewController()
            guard isActive(token) else { return token }
            entries[intent.surfaceID]?.close = {
                popover.close()
                if release { popover.contentViewController = nil }
            }
            controller.view = intent.content
            popover.contentViewController = controller
            popover.behavior = .applicationDefined
            guard isActive(token) else { return token }
            popover.show(relativeTo: rect, of: anchor, preferredEdge: edge)
        }
        return token
    }

    func dismiss(token: PresentationToken) {
        guard isActive(token) else { return }
        entries.removeValue(forKey: token.surfaceID)?.close?()
    }

    func dismissAll(reason: DismissReason) {
        let alreadyDismissing = dismissingAll
        dismissingAll = true
        defer { dismissingAll = alreadyDismissing }
        let tokens = entries.values.compactMap { entry in
            reason == .spaceChanged && !entry.dismissOnSpaceChange ? nil : entry.token
        }
        for token in tokens { dismiss(token: token) }
    }
}
