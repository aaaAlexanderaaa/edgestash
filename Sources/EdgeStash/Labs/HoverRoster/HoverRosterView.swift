import AppKit
import EdgeStashLogic
import SwiftUI

struct HoverRosterView: View {
    struct Row: Identifiable {
        let model: RosterRowModel
        let tint: NSColor
        let icon: NSImage?
        let alias: String?
        let pinned: Bool
        let controllable: Bool
        var id: String { model.sessionID }

        init(model: RosterRowModel, snapshot: SessionSnapshot) {
            self.model = model
            tint = snapshot.tint
            icon = NSRunningApplication(processIdentifier: snapshot.pid)?.icon
            alias = snapshot.sessionAlias
            pinned = snapshot.visualState == .pinned
            controllable = snapshot.isControllable
        }
    }

    let rows: [Row]
    let aliasEnabled: Bool
    let editingID: String?
    let onHover: (String?) -> Void
    let onPin: (String) -> Void
    let onRelease: (String) -> Void
    let onEdit: (String) -> Void
    let onRename: (String, String?) -> Void
    let onCancelEdit: () -> Void
    @State private var hovered: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    rosterRow(row)
                }
            }
            .padding(4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
            .allowsHitTesting(false))
        .shadow(color: .black.opacity(0.12), radius: 3, y: 1)
        .environment(\.locale, L10n.shared.locale)
    }

    private func rosterRow(_ row: Row) -> some View {
        HStack(spacing: 5) {
            Capsule().fill(Color(nsColor: row.tint)).frame(width: 3, height: 21)
                .accessibilityHidden(true)
            if aliasEnabled && editingID == row.id {
                AliasField(initialValue: row.alias ?? "",
                           submit: { onRename(row.id, $0) }, cancel: onCancelEdit)
                    .id(row.id)
                action("xmark", "labs.recall.sessionAlias.cancel", onCancelEdit)
            } else {
                Button {
                    if !row.pinned { onPin(row.id) }
                } label: {
                    HStack(spacing: 6) {
                        Group {
                            if let icon = row.icon { Image(nsImage: icon).resizable() }
                            else { Image(systemName: "app").resizable() }
                        }
                        .scaledToFit().frame(width: 21, height: 21).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 3) {
                                Text(verbatim: row.model.primaryTitle)
                                    .font(.system(size: 12, weight: .medium)).lineLimit(1)
                                if let ordinal = row.model.ordinalLabel {
                                    Text(verbatim: ordinal).font(.caption2).foregroundColor(.secondary)
                                        .fixedSize()
                                }
                            }
                            HStack(spacing: 3) {
                                if !row.model.subtitle.isEmpty { Text(verbatim: row.model.subtitle).lineLimit(1) }
                                if let badge = row.model.badge {
                                    Text(verbatim: badgeText(badge))
                                        .padding(.horizontal, 3)
                                        .background(Color.secondary.opacity(0.13), in: Capsule())
                                }
                            }
                            .font(.system(size: 10)).foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!row.controllable)
                .accessibilityElement(children: .combine)
                if aliasEnabled {
                    action("pencil", "labs.recall.sessionAlias.rename") { onEdit(row.id) }
                }
                action(row.pinned ? "pin.fill" : "pin",
                       row.pinned ? "labs.recall.hoverRoster.unpin" : "labs.recall.hoverRoster.pin") {
                    onPin(row.id)
                }.disabled(!row.controllable)
                action("arrow.up.right.square", "labs.recall.hoverRoster.release") {
                    onRelease(row.id)
                }.disabled(!row.controllable)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(hovered == row.id ? Color.accentColor.opacity(0.1) : .clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                hovered = row.id
                onHover(row.id)
            } else if hovered == row.id {
                hovered = nil
                onHover(nil)
            }
        }
    }

    private func badgeText(_ badge: RosterRowModel.Badge) -> String {
        switch badge {
        case .pinned: return L10n.text("labs.recall.hoverRoster.pinned")
        case .seam: return L10n.text("labs.recall.hoverRoster.seam")
        case .oneOff: return L10n.text("labs.recall.hoverRoster.oneOff")
        }
    }

    private func action(_ symbol: String, _ key: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 16, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.text(key))
        .accessibilityLabel(Text(verbatim: L10n.text(key)))
    }

    private struct AliasField: View {
        @State private var value: String
        @FocusState private var focused: Bool
        let submit: (String) -> Void
        let cancel: () -> Void

        init(initialValue: String, submit: @escaping (String) -> Void, cancel: @escaping () -> Void) {
            _value = State(initialValue: initialValue)
            self.submit = submit
            self.cancel = cancel
        }

        var body: some View {
            TextField(L10n.text("labs.recall.sessionAlias.placeholder"), text: $value)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onAppear { focused = true }
                .onSubmit { submit(value) }
                .onExitCommand(perform: cancel)
        }
    }
}
