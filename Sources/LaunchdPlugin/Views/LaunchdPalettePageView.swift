import PluginInterface
import PluginSupport
import SwiftUI

struct LaunchdPalettePageView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var store: LaunchdStore
    let pageContext: PluginPalettePageContext
    @FocusState private var isActionSearchFocused: Bool

    var body: some View {
        ZStack {
            Group {
                switch store.pageMode {
                case .browse:
                    LaunchdBrowseSplitView(store: store, pageContext: pageContext)
                case .detail(let tab):
                    LaunchdDetailView(store: store, activeTab: tab)
                case .quickCreate:
                    LaunchdQuickCreateView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if store.isActionMenuOpen {
                actionMenuOverlay
            }

            if let confirmation = store.pendingConfirmation {
                confirmCardOverlay(confirmation)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: store.isActionMenuOpen) { _, open in
            isActionSearchFocused = open
        }
    }

    private var actionMenuOverlay: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.black.opacity(0.18)
                .ignoresSafeArea()
                .onTapGesture {
                    store.isActionMenuOpen = false
                }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    TextField(L(host, .actionMenuPlaceholder), text: $store.actionMenuQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .focused($isActionSearchFocused)
                    if !store.actionMenuQuery.isEmpty {
                        Button {
                            store.actionMenuQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                LaunchdDivider()

                let actions = store.availableQuickActions
                if actions.isEmpty {
                    VStack {
                        LocalizedText(.actionMenuEmpty)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 24)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(actions.enumerated()), id: \.element.id) { idx, item in
                                    ActionMenuRow(
                                        item: item,
                                        isSelected: idx == store.actionMenuSelectedIndex,
                                        onSelect: { store.executeQuickAction(item) },
                                        onHover: { hovered in
                                            if hovered { store.actionMenuSelectedIndex = idx }
                                        }
                                    )
                                    .id(item.id)
                                }
                            }
                            .padding(6)
                            .launchdOverlayScrollers()
                        }
                        .frame(maxHeight: 300)
                        .onChange(of: store.actionMenuSelectedIndex) { _, newIndex in
                            guard actions.indices.contains(newIndex) else { return }
                            proxy.scrollTo(actions[newIndex].id)
                        }
                    }
                }
            }
            .frame(width: 310)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.24), radius: 22, y: 8)
            .padding(.trailing, 16)
            .padding(.bottom, 48)
        }
    }

    private func confirmCardOverlay(_ confirmation: LaunchdStore.PendingConfirmation) -> some View {
        ZStack {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .onTapGesture { store.cancelPendingAction() }

            VStack(spacing: 12) {
                Image(systemName: confirmation.isDestructive ? "exclamationmark.triangle.fill" : "lock.shield.fill")
                    .font(.system(size: 26))
                    .foregroundStyle(confirmation.isDestructive ? .red : .orange)
                    .frame(maxWidth: .infinity)

                Text(confirmation.title)
                    .font(.system(size: 15, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)

                Text(confirmation.message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)

                Text(confirmation.commandPreview)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )

                HStack(spacing: 10) {
                    confirmModalButton(
                        title: L(host, .confirmCancel),
                        hintText: "Esc",
                        hintSymbol: nil,
                        tint: .secondary,
                        action: { store.cancelPendingAction() }
                    )
                    confirmModalButton(
                        title: confirmation.confirmLabel,
                        hintText: nil,
                        hintSymbol: "return",
                        tint: confirmation.isDestructive ? .red : .accentColor,
                        action: { store.confirmPendingAction() }
                    )
                }
                .padding(.top, 2)
            }
            .padding(20)
            .frame(maxWidth: 400)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
            )
            .shadow(color: Color.black.opacity(0.28), radius: 24, y: 8)
        }
    }

    private func confirmModalButton(
        title: String,
        hintText: String?,
        hintSymbol: String?,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                if let hintSymbol {
                    LaunchdKeyCap(symbol: hintSymbol)
                } else if let hintText {
                    LaunchdKeyCap(hintText)
                }
            }
            .foregroundStyle(tint == .secondary ? AnyShapeStyle(.primary) : AnyShapeStyle(tint))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tint == .secondary ? Color.primary.opacity(0.07) : tint.opacity(0.15))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct ActionMenuRow: View {
    let item: LaunchdStore.QuickActionItem
    let isSelected: Bool
    let onSelect: () -> Void
    let onHover: @MainActor (Bool) -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                Image(systemName: item.symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: 18)
                Text(item.title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(titleColor)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if let shortcut = item.shortcutDisplay {
                    LaunchdKeyCap(shortcut, lit: isSelected && item.isEnabled)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.primary.opacity(0.11) : Color.clear)
            )
            .contentShape(Rectangle())
            .opacity(item.isEnabled ? 1 : 0.42)
        }
        .buttonStyle(.plain)
        .disabled(!item.isEnabled)
        .onHoverSafe(perform: onHover)
    }

    private var titleColor: Color {
        if !item.isEnabled { return .secondary }
        return item.isDestructive ? .red : .primary
    }

    private var iconColor: Color {
        if !item.isEnabled { return .secondary }
        return item.isDestructive ? .red : .secondary
    }
}

struct LaunchdStatusIconTile: View {
    let status: LaunchdJobStatus
    var size: CGFloat = 26
    var isSelected: Bool = false

    var body: some View {
        let color = LaunchdVisualTokens.statusColor(for: status)
        let symbol = LaunchdVisualTokens.statusSymbol(for: status)
        Image(systemName: symbol)
            .font(.system(size: size * 0.48, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .fill(color.opacity(isSelected ? 0.20 : 0.13))
                    .overlay(
                        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                            .strokeBorder(color.opacity(0.18), lineWidth: 0.5)
                    )
            )
    }
}

struct LaunchdStatusPill: View {
    let status: LaunchdJobStatus
    let title: String

    var body: some View {
        let color = LaunchdVisualTokens.statusColor(for: status)
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5.5, height: 5.5)
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(0.14))
        )
    }
}

struct LaunchdPrivilegeBadge: View {
    let domain: LaunchdDomain
    let title: String

    var body: some View {
        let style = badgeStyle
        HStack(spacing: 4) {
            Image(systemName: style.symbol)
                .font(.system(size: 9.5, weight: .semibold))
            Text(title)
                .font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(style.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule(style: .continuous)
                .fill(style.color.opacity(0.12))
        )
    }

    private var badgeStyle: (symbol: String, color: Color) {
        if domain.isReadOnly {
            return ("lock.shield.fill", .secondary)
        }
        if domain.requiresAdminForPlistWrite || domain.requiresAdminForLifecycle {
            return ("key.fill", .orange)
        }
        return ("person.fill", .blue)
    }
}

enum LaunchdVisualTokens {
    static func statusColor(for status: LaunchdJobStatus) -> Color {
        switch status {
        case .running: return .green
        case .scheduled: return .blue
        case .idle: return .secondary
        case .error: return .red
        case .disabled: return .orange
        case .unloaded: return .secondary
        }
    }

    static func statusSymbol(for status: LaunchdJobStatus) -> String {
        switch status {
        case .running: return "play.circle.fill"
        case .scheduled: return "clock.fill"
        case .idle: return "pause.circle"
        case .error: return "exclamationmark.triangle.fill"
        case .disabled: return "nosign"
        case .unloaded: return "circle.dashed"
        }
    }
}
