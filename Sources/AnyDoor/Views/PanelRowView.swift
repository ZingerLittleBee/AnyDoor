import PluginInterface
import SwiftUI

/// Renders a single PanelEntry in the menu bar panel.
///
/// Three visual variants driven by `entry.kind`:
/// - `.toggle`  — icon + title + (subtitle) + right-side switch
/// - `.action`  — icon + title + optional hotkey + chevron when the action has a hover popover
/// - `.submenu` — icon + title + (subtitle) + right-side chevron
///
/// All rows are tappable on the whole row, matching Apple-menu / NSMenuItem behavior.
struct PanelRowView: View {
    let entry: PanelEntry
    var onToggle: () -> Void
    var onAction: () -> Void
    var onSubmenu: () -> Void
    var onPermission: () -> Void
    /// Optional accessory inserted left of the trailing switch on `.toggle`
    /// rows. Used today only by the Keep Awake row for its duration menu —
    /// keep usage rare; most rows should not need a secondary control.
    var trailingAccessory: AnyView? = nil

    @State private var activationPulse = 0
    @State private var isHovered = false

    private var needsPermission: Bool { entry.permission == .denied }

    /// True when the row is a built-in action that exposes a hover-only history popover
    /// (OCR / pick color / QR / screenshot). Used to render an affordance chevron so
    /// users discover hover-to-reveal even when no hotkey is bound.
    private var hasHoverPopover: Bool {
        if case let .builtin(item) = entry.source { return item.historyKind != nil }
        return false
    }

    var body: some View {
        HStack(spacing: 10) {
            iconBadge
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.localizedTitle()).font(.body)
                if needsPermission {
                    LocalizedText(.panelRowNeedsPermission)
                        .font(.caption2)
                        .foregroundStyle(Color.orange)
                } else if let subtitle = entry.subtitle {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        // Subtle neutral hover highlight, layered above the material/glass
        // surface so it reads on both macOS < 26 and Liquid Glass. Uses the
        // AppKit-backed `onHoverSafe` (not SwiftUI `.onHover`, which can resume
        // off the main thread and crash on this toolchain — see HoverReader).
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(isHovered ? 0.08 : 0))
        }
        .adaptiveMenuBarRowSurface(cornerRadius: 8)
        .contentShape(Rectangle())
        .onHoverSafe { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onTapGesture {
            if needsPermission { onPermission(); return }
            triggerFeedback()
            switch entry.kind {
            case .toggle:  onToggle()
            case .submenu: onSubmenu()
            case .action:  onAction()
            case .brightnessControl: break          // click is intentionally a no-op (hover-only UI)
            case .hiddenHotkey: break                // never reaches PanelRowView; defensive only
            }
        }
    }

    /// Visual + auditory feedback fired the instant the user activates an entry.
    ///
    /// Animation runs for every kind (so users get the same affordance everywhere);
    /// sound only fires for items that opt in via `BuiltinItem.feedbackSound`.
    private func triggerFeedback() {
        activationPulse &+= 1
        if case let .builtin(item) = entry.source {
            item.feedbackSound?.play()
        }
    }

    @ViewBuilder private var iconBadge: some View {
        let tint: Color = (entry.toggleState == true)
            ? .accentColor.opacity(0.5)
            : (needsPermission ? .orange.opacity(0.4) : .secondary.opacity(0.25))
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(tint.opacity(0.2))
            Image(systemName: entry.symbol)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .symbolEffect(.bounce, value: activationPulse)
                .opticallyCentered(symbol: entry.symbol, pointSize: 12)
        }
        .frame(width: 24, height: 24)
    }

    @ViewBuilder private var trailing: some View {
        switch entry.kind {
        case .toggle:
            HStack(spacing: 6) {
                // Reserve a fixed accessory slot on every toggle row so the
                // trailing region keeps a uniform width regardless of whether
                // an accessory is present. Without this, only the Keep Awake
                // row would gain ~24pt on the right and its title column
                // would shrink, breaking visual alignment across rows.
                Group {
                    if let trailingAccessory { trailingAccessory } else { Color.clear }
                }
                .frame(width: 18, height: 18)
                Toggle("", isOn: Binding(
                    get: { entry.toggleState ?? false },
                    set: { _ in onToggle() }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(.accentColor)
                .environment(\.appearsActive, true)
                .labelsHidden()
                .disabled(needsPermission)
                .opacity(0.01)
                .overlay {
                    PanelSwitchIndicator(
                        isOn: entry.toggleState ?? false,
                        isEnabled: !needsPermission
                    )
                    .allowsHitTesting(false)
                }
                .frame(width: 42, height: 24)
            }
        case .action:
            HStack(spacing: 6) {
                if let hk = entry.hotkey {
                    HotkeyLabel(hotkey: hk)
                }
                if hasHoverPopover {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        case .submenu:
            HStack(spacing: 6) {
                if let trailingAccessory {
                    trailingAccessory
                }
                if let hk = entry.hotkey {
                    HotkeyLabel(hotkey: hk)
                }
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        case .brightnessControl:
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
        case .hiddenHotkey:
            EmptyView()
        }
    }
}

private struct PanelSwitchIndicator: View {
    let isOn: Bool
    let isEnabled: Bool

    var body: some View {
        ZStack(alignment: isOn ? .trailing : .leading) {
            Capsule()
                .fill(trackColor)
            Circle()
                .fill(.white)
                // Hairline edge so the white knob stays distinct from a light
                // off-track in light mode (matches the native NSSwitch knob,
                // which also keeps a subtle edge rather than relying on shadow
                // alone). Near-invisible against a dark track in dark mode.
                .overlay(Circle().strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 1, y: 1)
                .padding(2)
        }
        .frame(width: 42, height: 24)
        .opacity(isEnabled ? 1 : 0.45)
        .animation(.snappy(duration: 0.16), value: isOn)
    }

    private var trackColor: Color {
        if isOn { return .accentColor }
        // Slightly stronger than before so the off-track reads against the
        // white knob on the bright light-mode menu-bar panel.
        return .secondary.opacity(0.4)
    }
}
