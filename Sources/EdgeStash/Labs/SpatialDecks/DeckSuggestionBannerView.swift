import AppKit

/// Only the controls own hit regions; the rest of the nonactivating banner passes through.
@MainActor
final class DeckSuggestionBannerView: NSView {
    private let applyButton: NSButton
    private let dismissButton: NSButton
    private let onApply: () -> Void
    private let onDismiss: () -> Void

    init(frame: CGRect, name: String, apply: @escaping () -> Void, dismiss: @escaping () -> Void) {
        applyButton = NSButton(title: L10n.text("labs.workspaces.spatialDecks.apply"), target: nil, action: nil)
        dismissButton = NSButton(title: L10n.text("labs.workspaces.spatialDecks.dismiss"), target: nil, action: nil)
        onApply = apply
        onDismiss = dismiss
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.96).cgColor
        let title = NSTextField(labelWithString: String(format: L10n.text("labs.workspaces.spatialDecks.suggestion"), name))
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        applyButton.target = self; applyButton.action = #selector(confirm)
        dismissButton.target = self; dismissButton.action = #selector(closeBanner)
        let row = NSStackView(views: [title, applyButton, dismissButton])
        row.spacing = 8
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }
    @objc private func confirm() { apply() }
    @objc private func closeBanner() { dismiss() }
    func apply() { onApply() }
    func dismiss() { onDismiss() }

    private func button(at local: NSPoint) -> NSButton? {
        [applyButton, dismissButton].first { $0.bounds.contains($0.convert(local, from: self)) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        button(at: convert(point, from: superview))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layoutSubtreeIfNeeded()
        updateMousePassThrough()
    }

    func updateMousePassThrough() {
        guard let window else { return }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        window.ignoresMouseEvents = button(at: local) == nil
    }
}
