import AppKit
import SwiftUI

struct CPUProcessIconView: View {
    let icon: CPUResolvedIcon
    var size: CGFloat = 28
    var showThrottledBadge: Bool = false

    private var badgeDiameter: CGFloat {
        size >= 26 ? 12 : 10
    }

    private var badgeSymbolSize: CGFloat {
        size >= 26 ? 6.5 : 5.5
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            iconContent
                .frame(width: size, height: size)

            if showThrottledBadge {
                ZStack {
                    Circle()
                        .fill(Color.teal)
                    Image(systemName: "leaf.fill")
                        .font(.system(size: badgeSymbolSize, weight: .bold))
                        .foregroundStyle(.white)
                }
                .frame(width: badgeDiameter, height: badgeDiameter)
                .overlay(
                    Circle()
                        .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.2)
                )
                .offset(x: 1, y: 1)
            }
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var iconContent: some View {
        switch icon {
        case .appIcon(let image, let isSimulatorApp):
            if isSimulatorApp {
                let insetSide = (size * 0.84).rounded()
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: insetSide, height: insetSide)
                    .clipShape(RoundedRectangle(cornerRadius: insetSide * 0.225, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: insetSide * 0.225, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                    )
            } else {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
            }

        case .symbol(let symbolName, let tone):
            let badgeSide = (size * 0.86).rounded()
            let cornerRadius = max(5, (badgeSide * 0.27).rounded())
            let symbolSize = max(10, (badgeSide * 0.50).rounded())
            let style = symbolStyle(for: tone)

            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(style.background)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(style.border, lineWidth: 0.5)
                    )
                    .frame(width: badgeSide, height: badgeSide)

                Image(systemName: symbolName)
                    .font(.system(size: symbolSize, weight: .semibold))
                    .foregroundStyle(style.foreground)
            }
        }
    }

    private func symbolStyle(for tone: CPUSymbolTone) -> (foreground: Color, background: Color, border: Color) {
        switch tone {
        case .systemDaemon:
            return (
                foreground: .secondary,
                background: Color.primary.opacity(0.075),
                border: Color.primary.opacity(0.10)
            )
        case .simulator:
            return (
                foreground: .blue,
                background: Color.blue.opacity(0.13),
                border: Color.blue.opacity(0.24)
            )
        case .cliTool:
            return (
                foreground: Color.primary.opacity(0.82),
                background: Color.primary.opacity(0.085),
                border: Color.primary.opacity(0.12)
            )
        case .cargo:
            return (
                foreground: .orange,
                background: Color.orange.opacity(0.14),
                border: Color.orange.opacity(0.26)
            )
        case .generic:
            return (
                foreground: .secondary,
                background: Color.primary.opacity(0.075),
                border: Color.primary.opacity(0.10)
            )
        }
    }
}
