import AppKit
import SwiftUI

@MainActor
struct QuickRecallHUDView: View {
    @ObservedObject var model: QuickRecallHUDModel

    var body: some View {
        let visible = model.rows
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: model.editingID == nil ? "magnifyingglass" : "pencil")
                    .foregroundStyle(.secondary)
                ZStack(alignment: .leading) {
                    if model.query.isEmpty && model.editingID == nil {
                        Text(L10n.text("labs.recall.quickHud.search"))
                            .foregroundStyle(.secondary).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    RecallInput(model: model).frame(height: 24)
                }
            }
            .font(.system(size: 17)).padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if model.rows.isEmpty {
                VStack(spacing: 10) {
                    Text(L10n.text(model.hasStashes ? "labs.recall.quickHud.noResults" : "labs.recall.quickHud.empty"))
                        .foregroundStyle(.secondary)
                    if !model.hasStashes {
                        Button(L10n.text("labs.recall.quickHud.stashFocused")) { model.action(.stashFocused) }
                            .disabled(!model.canStashFocused)
                    }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(visible.enumerated()), id: \.element.id) { index, row in
                                if index == 0 || visible[index - 1].section != row.section {
                                    Text(verbatim: row.section).font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary).padding(.leading, 9).padding(.top, 3)
                                }
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: row.title).lineLimit(1)
                                        if !row.subtitle.isEmpty {
                                            Text(verbatim: row.subtitle).font(.caption).lineLimit(1)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    if index < 9 {
                                        Text(verbatim: String(index + 1)).font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(.secondary).padding(.horizontal, 4)
                                            .background(RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.3)))
                                    }
                                }
                                .padding(.vertical, 4).padding(.horizontal, 9)
                                .background(RoundedRectangle(cornerRadius: 6).fill(model.selected == index
                                                   ? Color.accentColor.opacity(0.15) : Color.clear))
                                .contentShape(Rectangle())
                                .gesture(TapGesture(count: 2).onEnded { model.action(.select(row.id)); model.action(.open) }
                                    .exclusively(before: TapGesture().onEnded { model.action(.select(row.id)) }))
                                .accessibilityElement(children: .combine)
                                .accessibilityAddTraits(model.selected == index ? [.isSelected, .isButton] : .isButton)
                                .accessibilityAction { model.action(.select(row.id)); model.action(.open) }
                                .id(row.id)
                            }
                        }.padding(6)
                    }
                    .onChange(of: model.selected) { index in
                        if let index, model.rows.indices.contains(index) { proxy.scrollTo(model.rows[index].id) }
                    }
                }
            }
            Divider()
            HStack(spacing: 6) {
                Text(L10n.text("labs.recall.quickHud.footer")).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if model.slotsEnabled, let index = model.selected, model.rows.indices.contains(index),
                   model.rows[index].controllable {
                    let id = model.rows[index].id
                    Menu {
                        ForEach(1...3, id: \.self) { slot in
                            Button(TargetedPeekFeature.title(for: slot)) { model.action(.bind(slot, to: id)) }
                        }
                    } label: {
                        Label(L10n.text("labs.recall.quickHud.bindSlot"), systemImage: "link")
                    }.fixedSize()
                }
            }.padding(.horizontal, 14).padding(.vertical, 6)
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
            .allowsHitTesting(false))
        .environment(\.locale, L10n.shared.locale)
    }
}

// Keep key handling inside the panel's first responder. Text input outside it is never observed.
@MainActor
private struct RecallInput: NSViewRepresentable {
    let model: QuickRecallHUDModel

    func makeNSView(context: Context) -> Field {
        let field = Field(frame: .zero)
        field.isRichText = false
        field.isFieldEditor = false
        field.drawsBackground = false
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.font = .systemFont(ofSize: 17)
        field.textColor = .labelColor
        field.textContainerInset = .zero
        field.textContainer?.lineFragmentPadding = 0
        field.textContainer?.maximumNumberOfLines = 1
        field.textContainer?.lineBreakMode = .byClipping
        field.model = model
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.model = model
        let editing = model.editingID
        let changedMode = field.editingID != editing
        field.editingID = editing
        field.setAccessibilityLabel(L10n.text(editing == nil ? "labs.recall.quickHud.search" : "labs.recall.sessionAlias.placeholder"))
        if let editing {
            if changedMode {
                field.string = model.rows.first { $0.id == editing }?.alias ?? ""
                field.selectAll(nil)
                field.window?.makeFirstResponder(field)
            }
        } else if !field.hasMarkedText(), field.string != model.query {
            field.string = model.query
        }
    }

    final class Field: NSTextView {
        weak var model: QuickRecallHUDModel?
        var editingID: String?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
            window?.makeFirstResponder(self)
        }

        override func didChangeText() {
            super.didChangeText()
            if editingID == nil, !hasMarkedText() { model?.query = string }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if event.modifierFlags.contains(.command), handle(event) { return true }
            return super.performKeyEquivalent(with: event)
        }

        override func keyDown(with event: NSEvent) {
            if !handle(event) { super.keyDown(with: event) }
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let model, !hasMarkedText() else { return false }
            let flags = event.modifierFlags.intersection([.command, .option, .shift, .control])
            if let editingID {
                guard model.editingID == editingID, flags.isEmpty else { return false }
                switch event.keyCode {
                case 36, 76: model.action(.saveAlias(string))
                case 53: model.action(.cancelAlias)
                default: return false
                }
                return true
            }
            let command: QuickRecallHUDAction
            switch (event.keyCode, flags) {
            case (126, []): command = .move(-1)
            case (125, []): command = .move(1)
            case (36, []), (76, []): command = .open
            case (53, []): command = .dismiss
            case (49, .shift): command = .peek
            case (49, []) where model.query.isEmpty: command = .peek
            case (51, .command): command = .release
            default:
                let key = event.charactersIgnoringModifiers ?? ""
                if flags == .command, key.lowercased() == "r" {
                    guard model.aliasEnabled else { return true }
                    command = .editAlias
                } else if (flags == .command || (flags.isEmpty && model.query.isEmpty)),
                          let digit = Int(key), key.count == 1, (1...9).contains(digit) {
                    command = .digit(digit)
                } else { return false }
            }
            if !event.isARepeat || event.keyCode == 125 || event.keyCode == 126 { model.action(command) }
            return true
        }
    }
}
