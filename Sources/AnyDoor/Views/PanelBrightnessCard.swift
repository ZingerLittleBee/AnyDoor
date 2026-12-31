import SwiftUI

struct PanelBrightnessCard: View {
    @State private var service = DisplayBrightnessService.shared

    var body: some View {
        let displays = service.displays.filter(\.supportsDDC)
        VStack(spacing: 2) {
            if displays.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "display")
                    LocalizedText(.panelBrightnessUnavailable)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(height: 28)
            } else {
                ForEach(displays) { display in
                    slider(for: display, showsName: displays.count > 1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .panelCard()
        .task { await service.refresh() }
    }

    private func slider(for display: DisplayInfo, showsName: Bool) -> some View {
        HStack(spacing: 8) {
            if showsName {
                Text(display.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 92, alignment: .leading)
                    .help(display.name)
            }
            Image(systemName: "sun.min.fill").foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: { Double(service.levels[display.id] ?? 0.5) },
                    set: { service.setBrightness(Float($0), for: display.id) }
                ),
                in: 0...1
            )
            .controlSize(.small)
            .tint(.accentColor)
            .environment(\.appearsActive, true)
            .accessibilityLabel(Text(display.name))
            Image(systemName: "sun.max.fill").foregroundStyle(.secondary)
        }
        .font(.system(size: 12))
        .frame(height: 28)
    }
}
