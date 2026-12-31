import PluginInterface
import SwiftUI

/// Step 1 — "AnyDoor lives in your menu bar". The status icon pulses once, then
/// a simplified panel drops from under it with a stagger of tiles.
struct OnboardingMenuBarStep: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var revealed = false
    @State private var pulse = false

    private struct Tile: Identifiable {
        let item: BuiltinItem
        let tint: Color
        var isOn = false

        var id: BuiltinItem { item }
    }

    private static let columns = 3

    private let tiles: [Tile] = [
        Tile(item: .keepAwake, tint: .orange, isOn: true),
        Tile(item: .darkMode, tint: .indigo),
        Tile(item: .screenshot, tint: .blue),
        Tile(item: .clipboardWall, tint: .teal),
        Tile(item: .windowLayout, tint: .purple),
        Tile(item: .portManager, tint: .pink),
    ]

    var body: some View {
        OnboardingDemoStage(tint: .blue) {
            VStack(spacing: 0) {
                OnboardingMenuBarStrip(iconHighlighted: true)
                    .frame(width: 320)
                    .scaleEffect(pulse ? 1.04 : 1.0)
                    .padding(.top, 18)

                panel
                    .padding(.top, 8)
                    .padding(.trailing, 28)
                    .frame(maxWidth: .infinity, alignment: .trailing)

                Spacer(minLength: 0)

                Label {
                    LocalizedText(.onboardingMenuBarHint)
                } icon: {
                    Image(systemName: "sparkles")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.bottom, 16)
                .opacity(revealed ? 1 : 0)
            }
            .padding(.horizontal, 18)
        }
        .onAppear { runIntro() }
    }

    private var panel: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: Self.columns),
            spacing: 0
        ) {
            ForEach(Array(tiles.enumerated()), id: \.element.id) { index, tile in
                OnboardingMockTile(
                    symbol: tile.item.symbol,
                    title: L(tile.item.panelLabelKey),
                    tint: tile.tint,
                    isOn: tile.isOn
                )
                .opacity(revealed ? 1 : 0)
                .offset(y: revealed ? 0 : 10)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.82)
                        .delay(0.12 + Double(index) * 0.045),
                    value: revealed
                )
            }
        }
        .padding(6)
        .frame(width: 248)
        .adaptivePanelSurface(cornerRadius: 12)
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.quaternary, lineWidth: 1)
        }
        .scaleEffect(revealed ? 1 : 0.96, anchor: .top)
        .opacity(revealed ? 1 : 0)
        .onboardingAnimation(.spring(response: 0.4, dampingFraction: 0.85), reduceMotion: reduceMotion, value: revealed)
    }

    private func runIntro() {
        guard !revealed else { return }
        if reduceMotion {
            revealed = true
            return
        }
        revealed = true
        withAnimation(.easeInOut(duration: 0.45).repeatCount(2, autoreverses: true)) {
            pulse = true
        }
    }
}
