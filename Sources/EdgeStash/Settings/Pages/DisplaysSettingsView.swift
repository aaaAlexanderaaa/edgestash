import SwiftUI

struct DisplaysSettingsView: View {
    @StateObject private var model = DisplaysSettingsModel()

    var body: some View {
        SettingsPageScaffold(tab: .displays) {
            SettingsCard(L10n.mapCard) {
                ArrangementMapView(model: model)
            }
            SettingsCard(L10n.displayCard) {
                DisplayBoundarySettingsView(model: model)
            }
        }
    }
}
