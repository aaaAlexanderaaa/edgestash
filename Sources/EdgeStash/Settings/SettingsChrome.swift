import EdgeStashLogic
import SwiftUI

private struct SettingsPageWidthKey: EnvironmentKey {
    static let defaultValue: CGFloat = SettingsSurfacePolicy.idealWindowWidth - SettingsSurfacePolicy.railWidth
}

extension EnvironmentValues {
    var settingsPageWidth: CGFloat {
        get { self[SettingsPageWidthKey.self] }
        set { self[SettingsPageWidthKey.self] = newValue }
    }
}

struct SettingsPageHeader: View {
    let tab: SettingsTab

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(tab.displayName)
                .font(SettingsTheme.TypeRole.pageTitle)
            Text(tab.jobLine)
                .font(SettingsTheme.TypeRole.job)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, SettingsTheme.Space.page)
        .padding(.top, SettingsTheme.Space.page)
        .padding(.bottom, 12)
    }
}

struct SettingsCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String?
    @ViewBuilder var content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: SettingsTheme.Space.row) {
            if let title {
                Text(title)
                    .font(.headline)
            }
            content
        }
        .padding(SettingsTheme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: SettingsTheme.Radius.card, style: .continuous)
                .fill(SettingsTheme.ColorToken.glass(for: colorScheme))
                .overlay {
                    RoundedRectangle(cornerRadius: SettingsTheme.Radius.card, style: .continuous)
                        .strokeBorder(SettingsTheme.ColorToken.hairline.opacity(0.65), lineWidth: 0.5)
                }
        )
    }
}

struct SettingsPageScaffold<Content: View>: View {
    let tab: SettingsTab
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(tab: tab)
            ScrollView {
                VStack(alignment: .leading, spacing: SettingsTheme.Space.card) {
                    content
                }
                .padding(.horizontal, SettingsTheme.Space.page)
                .padding(.bottom, SettingsTheme.Space.page)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct SettingsEmptyState: View {
    let symbol: String
    let message: String

    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

struct SettingsFlagRow: View {
    let title: String
    let subtitle: String
    let symbol: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SettingsTheme.ColorToken.rail)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .toggleStyle(.switch)
        .accessibilityLabel(Text(verbatim: title))
        .accessibilityHint(Text(verbatim: subtitle))
    }
}
