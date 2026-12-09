import AppKit
import EdgeStashLogic
import SwiftUI

struct ArrangementMapView: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject private var halo = HaloController.shared
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.settingsPageWidth) private var pageWidth

    var body: some View {
        _ = preferences.displayTopologyRevision
        let screens = NSScreen.screens
        let displays = DisplayCatalog.connectedDisplays(screens: screens)
        let geometries = displays.map { DisplayGeometry(id: $0.id, frame: $0.frame) }
        return VStack(alignment: .leading, spacing: 10) {
            Text(L10n.mapIntro)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if displays.isEmpty {
                Text(L10n.displayNone)
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
            } else {
                GeometryReader { proxy in
                    let slots = DisplayArrangementPolicy.fittedSlots(
                        displays: geometries,
                        canvas: proxy.size
                    )
                    ZStack(alignment: .topLeading) {
                        ForEach(displays) { display in
                            if let slot = slots.first(where: { $0.id == display.id }) {
                                displayTile(display: display, name: display.settingsName(in: displays), slot: slot, geometries: geometries)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0).onEnded { value in
                            if let hit = StashGeometryPolicy.hitMapEdge(at: value.location, slots: slots) {
                                halo.select(displayID: hit.displayID, edge: hit.edge)
                            }
                        }
                    )
                }
                .frame(height: mapHeight)
                .accessibilityElement(children: .contain)
            }
        }
        .onChange(of: preferences.displayTopologyRevision) { _ in halo.refreshSelection() }
        .onChange(of: preferences.displayEdgePreferences) { _ in halo.refreshSelection() }
    }

    private var mapHeight: CGFloat {
        pageWidth < 700 ? 160 : 200
    }

    private func displayTile(display: ConnectedDisplay, name: String, slot: DisplayArrangementSlot,
                             geometries: [DisplayGeometry]) -> some View {
        let geometry = geometries.first { $0.id == display.id }
            ?? DisplayGeometry(id: display.id, frame: display.frame)
        let selection = preferences.displayEdgeSelection(for: display)
        let selected = halo.target

        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(SettingsTheme.ColorToken.glass(for: colorScheme))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(SettingsTheme.ColorToken.hairline(for: colorScheme), lineWidth: 1)
                )
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(SettingsTheme.TypeRole.mono)
                    .lineLimit(1)
                if display.isMain {
                    Text(L10n.displayPrimary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(8)

            ForEach(DisplayEdge.allCases, id: \.rawValue) { edge in
                let kind = DisplayArrangementPolicy.previewKind(
                    at: edge,
                    of: geometry,
                    in: geometries,
                    selection: selection
                )
                edgeMark(
                    edge: edge,
                    slot: slot,
                    display: geometry,
                    kind: kind,
                    geometries: geometries,
                    selected: selected?.displayID == display.id && selected?.edge == edge
                )
            }
        }
        .frame(width: slot.canvasFrame.width, height: slot.canvasFrame.height)
        .position(
            x: slot.canvasFrame.midX,
            y: slot.canvasFrame.midY
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: display.isMain ? "\(name), \(L10n.displayPrimary)" : name))
        .accessibilityValue(Text(verbatim: edgeSummary(for: geometry, in: geometries, selection: selection)))
        .accessibilityAction(named: Text(verbatim: L10n.text("map.previewLeft"))) { halo.select(displayID: display.id, edge: .left) }
        .accessibilityAction(named: Text(verbatim: L10n.text("map.previewRight"))) { halo.select(displayID: display.id, edge: .right) }
    }

    @ViewBuilder
    private func edgeMark(
        edge: DisplayEdge,
        slot: DisplayArrangementSlot,
        display: DisplayGeometry,
        kind: DisplayEdgePreviewKind,
        geometries: [DisplayGeometry],
        selected: Bool
    ) -> some View {
        // The base already paints a wholly shared or disabled edge.
        let shared = kind == .slideOffscreen ? DisplayEdgePolicy.sharedIntervals(at: edge, of: display, in: geometries) : []
        let segments = DisplayArrangementPolicy.canvasSegments(
            worldIntervals: shared,
            display: display,
            slot: DisplayArrangementSlot(
                id: slot.id,
                canvasFrame: CGRect(origin: .zero, size: slot.canvasFrame.size)
            ),
            edge: edge,
            thickness: 4
        )
        let full = edge == .left
            ? CGRect(x: 0, y: 0, width: 4, height: slot.canvasFrame.height)
            : CGRect(x: slot.canvasFrame.width - 4, y: 0, width: 4, height: slot.canvasFrame.height)

        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(markColor(kind).opacity(selected ? 0.95 : 0.55))
                .frame(width: full.width, height: full.height)
                .offset(x: full.minX, y: full.minY)
            ForEach(Array(segments.enumerated()), id: \.offset) { _, rect in
                Rectangle()
                    .fill(SettingsTheme.ColorToken.railMuted)
                    .frame(width: rect.width, height: rect.height)
                    .offset(x: rect.minX, y: rect.minY)
            }
        }
        .allowsHitTesting(false)
    }

    private func markColor(_ kind: DisplayEdgePreviewKind) -> Color {
        switch kind {
        case .disabled:
            return Color.secondary.opacity(0.45)
        case .slideOffscreen:
            return SettingsTheme.ColorToken.rail
        case .systemMinimize:
            return SettingsTheme.ColorToken.railMuted
        }
    }

    private func edgeSummary(for display: DisplayGeometry, in geometries: [DisplayGeometry],
                             selection: DisplayEdgeSelection) -> String {
        func state(_ edge: DisplayEdge) -> String {
            guard selection.isEnabled(edge) else { return L10n.mapStateOff }
            let adjacency = DisplayEdgePolicy.adjacency(at: edge, of: display, in: geometries)
            if adjacency == .outer { return L10n.mapStateOuter }
            return displayEdgeDetail(adjacency, sharedAvailable: DisplaySpaceTransport.shared.isAvailable)
        }
        return "\(L10n.displayLeftEdge): \(state(.left)). \(L10n.displayRightEdge): \(state(.right))."
    }
}
