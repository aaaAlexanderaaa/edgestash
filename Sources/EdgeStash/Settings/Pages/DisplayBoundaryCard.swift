import AppKit
import EdgeStashLogic
import SwiftUI

struct DisplayBoundarySettingsView: View {
    @ObservedObject var model: DisplaysSettingsModel

    private var hasEnabledSharedBoundary: Bool {
        let geometries = model.geometries
        return model.displays.contains { display in
            let geometry = geometries.first { $0.id == display.id }
                ?? DisplayGeometry(id: display.id, frame: display.frame)
            let selection = model.selection(for: display)
            return DisplayEdge.allCases.contains { edge in
                selection.isEnabled(edge) &&
                    DisplayEdgePolicy.collapseStrategy(
                        at: edge,
                        of: geometry,
                        in: geometries
                    ) == .systemMinimize
            }
        }
    }

    var body: some View {
        let displays = model.displays
        return VStack(alignment: .leading, spacing: 12) {
            Text(L10n.displayIntro)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if displays.isEmpty {
                Text(L10n.displayNone)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.leading, 8)
            } else {
                ForEach(displays) { display in
                    if display.id != displays.first?.id { Divider() }
                    DisplayBoundaryRow(
                        model: model,
                        display: display,
                        displayName: display.settingsName(in: displays)
                    )
                }

                if hasEnabledSharedBoundary {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "dock.rectangle")
                            .foregroundStyle(SettingsTheme.ColorToken.rail)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.displaySharedNote)
                                .font(.system(size: 12, weight: .semibold))
                            if DisplaySpaceTransport.shared.isAvailable {
                                Text(L10n.displaySharedHowTo)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Button(L10n.displayOpenDockPane) {
                                    openDesktopAndDockSettings()
                                }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                            } else {
                                Text(L10n.displaySharedUnavailable)
                                    .font(.system(size: 11))
                                    .foregroundColor(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SettingsTheme.ColorToken.rail.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
    }

    private func openDesktopAndDockSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.dock") else { return }
        NSWorkspace.shared.open(url)
    }
}

struct DisplayBoundaryRow: View {
    @ObservedObject var model: DisplaysSettingsModel
    let display: ConnectedDisplay
    let displayName: String

    private var geometries: [DisplayGeometry] {
        model.geometries
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "display")
                    .foregroundStyle(SettingsTheme.ColorToken.rail)
                Text(displayName)
                    .font(.system(size: 13, weight: .semibold))
                if display.isMain {
                    Text(L10n.displayPrimary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.12))
                        .clipShape(Capsule())
                }
                Spacer()
                Text("\(Int(display.frame.width)) × \(Int(display.frame.height))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(.secondary)
                if model.edges[display.id] != nil {
                    Button(L10n.displaySafeDefaults) {
                        model.reset(displayID: display.id)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .accessibilityLabel(Text(verbatim: String(format: L10n.text("display.resetNamed"), displayName)))
                }
            }

            HStack(spacing: 24) {
                edgeToggle(.left, title: L10n.displayLeftEdge)
                edgeToggle(.right, title: L10n.displayRightEdge)
            }
            .padding(.leading, 28)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func edgeToggle(_ edge: DisplayEdge, title: String) -> some View {
        let geometry = geometries.first { $0.id == display.id }
            ?? DisplayGeometry(id: display.id, frame: display.frame)
        let adjacency = DisplayEdgePolicy.adjacency(
            at: edge,
            of: geometry,
            in: geometries
        )
        let isShared = adjacency != .outer
        let detail = displayEdgeDetail(adjacency, sharedAvailable: DisplaySpaceTransport.shared.isAvailable)

        Toggle(isOn: binding(for: edge)) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(isShared ? SettingsTheme.ColorToken.rail : .secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .accessibilityLabel(Text(verbatim: String(format: L10n.text("display.namedEdge"), title, displayName)))
        .accessibilityHint(Text(verbatim: detail))
    }

    private func binding(for edge: DisplayEdge) -> Binding<Bool> {
        Binding(
            get: {
                model.selection(for: display).isEnabled(edge)
            },
            set: { enabled in
                model.setEnabled(enabled, edge: edge, display: display)
            }
        )
    }
}

extension ConnectedDisplay {
    /// Identical monitors are numbered within their name, in arrangement order.
    func settingsName(in displays: [ConnectedDisplay]) -> String {
        let matches = displays.filter { $0.name == name }
        guard matches.count > 1, let index = matches.firstIndex(where: { $0.id == id }) else { return name }
        return "\(name) \(index + 1)"
    }
}

func displayEdgeDetail(_ adjacency: DisplayEdgeAdjacency, sharedAvailable: Bool) -> String {
    switch adjacency {
    case .outer: return L10n.displayOuterEdge
    case .partiallyShared: return sharedAvailable ? L10n.displayPartialShared : L10n.displayPartialSharedUnavailable
    case .fullyShared: return sharedAvailable ? L10n.displayFullyShared : L10n.displayFullySharedUnavailable
    }
}
