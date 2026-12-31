import SwiftUI

struct PanelSettingsView: View {
    private enum Pane: Hashable {
        case layout
        case hotkeys
    }

    @State private var pane = Pane.layout
    @State private var opener = SettingsOpener.shared

    var body: some View {
        VStack(spacing: 0) {
            Picker(selection: $pane) {
                LocalizedText(.settingsPanelPaneLayout).tag(Pane.layout)
                LocalizedText(.settingsPanelPaneHotkeys).tag(Pane.hotkeys)
            } label: {
                LocalizedText(.settingsTabPanel)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)
            .offset(y: -37)
            .padding(.bottom, -24)
            .zIndex(1)

            switch pane {
            case .layout: PanelLayoutEditorView()
            case .hotkeys: PanelHotkeysView()
            }
        }
        .onChange(of: opener.pendingAppShortcutRecording, initial: true) { _, pending in
            if pending != nil { pane = .hotkeys }
        }
    }
}
