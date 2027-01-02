import PluginInterface
import PluginSupport
import SwiftUI

struct PanelItemButtonStyle: ButtonStyle {
    var isHighlighted = false
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        PanelItemSurface(
            isPressed: configuration.isPressed,
            isHighlighted: isHighlighted,
            cornerRadius: cornerRadius
        ) {
            configuration.label
        }
    }
}

private struct PanelItemSurface<Label: View>: View {
    let isPressed: Bool
    let isHighlighted: Bool
    let cornerRadius: CGFloat
    @ViewBuilder let label: Label

    @State private var isHovered = false

    var body: some View {
        label
            .background {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(fillOpacity))
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHoverSafe { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
            .animation(.easeOut(duration: 0.12), value: isHighlighted)
    }

    private var fillOpacity: Double {
        if isPressed { return 0.16 }
        if isHighlighted { return 0.13 }
        return isHovered ? 0.08 : 0
    }
}

struct PanelActionCell: View {
    let entry: PanelEntry
    let label: String
    var isPopoverShown = false
    var badge: AnyView?
    let action: () -> Void

    @State private var activationPulse = 0

    var body: some View {
        Button {
            activationPulse &+= 1
            if case let .builtin(item) = entry.source { item.feedbackSound?.play() }
            action()
        } label: {
            VStack(spacing: 3) {
                Image(systemName: entry.symbol)
                    .font(.system(size: 15))
                    .symbolEffect(.bounce, value: activationPulse)
                    .opticallyCentered(symbol: entry.symbol, pointSize: 15)
                    .frame(width: 26, height: 24)
                    .overlay(alignment: .topTrailing) {
                        PanelItemBadge(entry: entry, badge: badge)
                    }
                PanelItemLabel(text: label)
            }
            .padding(.horizontal, 1)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 50, maxHeight: .infinity, alignment: .top)
        }
        .buttonStyle(PanelItemButtonStyle(isHighlighted: isPopoverShown))
        .panelItemHelp(entry)
    }
}

struct PanelToggleTile: View {
    let entry: PanelEntry
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                PanelToggleIcon(entry: entry, diameter: 32)
                    .overlay(alignment: .topTrailing) {
                        PanelItemBadge(entry: entry, badge: nil)
                    }
                PanelItemLabel(text: entry.panelLabel())
            }
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .buttonStyle(PanelItemButtonStyle())
        .panelToggleAccessibility(entry)
        .panelItemHelp(entry)
    }
}

struct PanelSessionRow<Accessory: View>: View {
    let entry: PanelEntry
    let action: () -> Void
    @ViewBuilder let accessory: Accessory

    private static var accessoryWidth: CGFloat { Accessory.self == EmptyView.self ? 8 : 24 }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                PanelToggleIcon(entry: entry, diameter: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.panelLabel())
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    status
                        .font(.system(size: 11))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 7)
            .padding(.trailing, Self.accessoryWidth)
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(PanelItemButtonStyle())
        .panelToggleAccessibility(entry)
        .panelItemHelp(entry)
        .overlay(alignment: .trailing) {
            accessory.frame(width: Self.accessoryWidth)
        }
    }

    @ViewBuilder private var status: some View {
        if entry.permission == .denied {
            LocalizedText(.panelRowNeedsPermission).foregroundStyle(.orange)
        } else if let subtitle = entry.subtitle {
            Text(subtitle).foregroundStyle(.secondary)
        } else {
            LocalizedText(entry.panelStateKey).foregroundStyle(.secondary)
        }
    }
}

private struct PanelToggleIcon: View {
    let entry: PanelEntry
    let diameter: CGFloat

    private var isOn: Bool { entry.toggleState == true }

    var body: some View {
        Circle()
            .fill(isOn ? Color.accentColor : Color.primary.opacity(0.13))
            .frame(width: diameter, height: diameter)
            .overlay {
                Image(systemName: entry.symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isOn ? Color.white : Color.primary)
                    .symbolEffect(.bounce, value: isOn)
                    .opticallyCentered(symbol: entry.symbol, pointSize: 13)
            }
            .animation(.snappy(duration: 0.16), value: isOn)
    }
}

struct PanelItemLabel: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct PanelItemBadge: View {
    let entry: PanelEntry
    let badge: AnyView?

    var body: some View {
        Group {
            if entry.permission == .denied {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white, .orange)
            } else if let badge {
                badge
            }
        }
        .fixedSize()
        .alignmentGuide(.trailing) { $0[HorizontalAlignment.center] }
        .offset(y: -3)
    }
}

struct PanelEmptyView: View {
    let onCustomize: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "eye.slash")
                .font(.system(size: 22))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            LocalizedText(.panelEmptyTitle)
                .font(.system(size: 13))
            Button(action: onCustomize) {
                LocalizedText(.panelEmptyCustomize)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

extension PanelEntry {
    var panelStateKey: L10n.Key {
        toggleState == true ? .panelStateOn : .panelStateOff
    }

    @MainActor
    func panelLabel() -> String {
        guard case let .builtin(item) = source else { return localizedTitle() }
        return L(item.panelLabelKey)
    }

    @MainActor
    func recentLabel() -> String {
        guard case let .builtin(item) = source else { return localizedTitle() }
        return L(item.recentLabelKey)
    }
}

extension View {
    func panelCard() -> some View {
        background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    @MainActor
    fileprivate func panelToggleAccessibility(_ entry: PanelEntry) -> some View {
        accessibilityLabel(entry.localizedTitle())
            .accessibilityValue(entry.subtitle ?? L(entry.panelStateKey))
            .accessibilityAddTraits(.isToggle)
    }

    @MainActor
    fileprivate func panelItemHelp(_ entry: PanelEntry) -> some View {
        var parts = [entry.localizedTitle()]
        if let hotkey = entry.hotkey {
            parts.append(hotkey.displayString(hyperFlags: HyperKeyService.shared.hyperModifierFlags))
        }
        if entry.permission == .denied { parts.append(L(.panelRowNeedsPermission)) }
        return help(parts.joined(separator: "  "))
    }
}
