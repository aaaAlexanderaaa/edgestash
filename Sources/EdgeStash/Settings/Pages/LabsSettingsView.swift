import SwiftUI

@MainActor
struct LabsSettingsView: View {
    @StateObject private var model: LabsSettingsModel

    init(host: FeatureHost?) {
        _model = StateObject(wrappedValue: LabsSettingsModel(host: host))
    }

    var body: some View {
        SettingsPageScaffold(tab: .labs) {
            ForEach(model.branches) { branch in
                SettingsCard {
                    featureRow(branch.root)
                    ForEach(branch.children) { row in
                        HStack(alignment: .top, spacing: 12) {
                            Rectangle()
                                .fill(SettingsTheme.ColorToken.hairline.opacity(0.4))
                                .frame(width: 1)
                                .accessibilityHidden(true)
                            featureRow(row)
                        }
                        .padding(.leading, CGFloat(row.depth - 1) * 16 + 6)
                    }
                }
            }
        }
    }

    private func featureRow(_ row: LabsSettingsModel.Row) -> some View {
        let title = L10n.text(row.spec.titleKey)
        let summary = L10n.text(row.spec.summaryKey)
        return VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { row.state.desiredEnabled }, set: { model.setDesired($0, for: row.id) })) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(row.depth == 0 ? .headline : .body)
                    Text(summary).font(.caption).foregroundStyle(.secondary)
                    if let badge = row.badge {
                        Text(badge).font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(SettingsTheme.ColorToken.hairline.opacity(0.22)))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityHint(Text(verbatim: row.badge.map {
                String(format: L10n.text("accessibility.sentenceJoin"), summary, $0)
            } ?? summary))
            if let settings = model.inlineSettings(for: row) {
                settings
            }
        }
    }
}
