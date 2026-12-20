import AppKit
import PluginInterface
import PluginSupport
import SwiftUI

struct CPUManagerPopoverView: View {
    enum Presentation: Equatable {
        case popover
        case window
    }

    private static let popoverWidth: CGFloat = 452
    private static let popoverHeight: CGFloat = 588
    private static let windowMinWidth: CGFloat = 452
    private static let windowMinHeight: CGFloat = 560

    private enum MainTab: Hashable {
        case live
        case rules
    }

    @Bindable var store: CPUControlStore
    var presentation: Presentation = .popover
    var isPinned: Bool = false
    var onOpenWindow: (() -> Void)? = nil
    var onHoverChange: @MainActor (Bool) -> Void = { _ in }
    var onClose: () -> Void

    @State private var activeTab: MainTab = .live
    @State private var isAddRulePanelOpen: Bool = false
    @State private var isPopOutHovered: Bool = false

    var body: some View {
        containerChrome {
            VStack(spacing: 0) {
                headerSection
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        CPUTopologyCardView(store: store)

                        if let errorText = store.lastError {
                            errorBanner(errorText)
                        }

                        if let banner = store.lastBanner {
                            actionBanner(banner)
                        }

                        Divider()

                        bottomTabbedSection
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .overlayScrollers()
                }
                Divider()
                footerSection
            }
        }
        .onAppear {
            if presentation == .popover {
                store.startMonitoring(consumer: "popover")
            }
        }
        .onDisappear {
            if presentation == .popover {
                store.stopMonitoring(consumer: "popover")
            }
        }
        .background(
            CPUKeyboardMonitor(
                onEscape: { firstResponder in
                    if isAddRulePanelOpen {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isAddRulePanelOpen = false
                        }
                        return true
                    }
                    if presentation == .window {
                        if isPinned {
                            return false
                        }
                        if FocusedControlKeyPolicy.shouldDefer(
                            keyCode: 53,
                            firstResponder: firstResponder
                        ) {
                            return false
                        }
                    }
                    onClose()
                    return true
                }
            )
        )
    }

    @ViewBuilder
    private func containerChrome<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        switch presentation {
        case .popover:
            content()
                .frame(width: Self.popoverWidth, height: Self.popoverHeight)
                .background(.regularMaterial)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .onHoverSafe(perform: onHoverChange)
        case .window:
            content()
                .frame(
                    minWidth: Self.windowMinWidth,
                    maxWidth: .infinity,
                    minHeight: Self.windowMinHeight,
                    maxHeight: .infinity
                )
                .background(.regularMaterial)
        }
    }

    private var headerSection: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.accentColor)
                    .frame(width: 26, height: 26)
                Image(systemName: "cpu")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                LocalizedText(.builtinCPUControl)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(headerSubtitle)
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            lagStatusPill

            headerActionButton
        }
        .padding(.horizontal, 14)
        .padding(.top, presentation == .window ? 4 : 10)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var headerActionButton: some View {
        if presentation == .popover, let onOpenWindow {
            Button(action: onOpenWindow) {
                Image(systemName: "macwindow.badge.plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(isPopOutHovered ? Color.primary.opacity(0.08) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHoverSafe { isPopOutHovered = $0 }
            .help(L(.cpuWindowOpenHelp))
        }
    }

    private var headerSubtitle: String {
        let capText = store.isGlobalCapUnlimited
            ? L(.cpuHeaderUnlimited)
            : L(.cpuHeaderCapFormat, store.globalCoreCap)
        return "\(store.topology.shortSummary) · \(capText)"
    }

    private var lagStatusPill: some View {
        let color: Color
        let key: L10n.Key
        switch store.snapshot.lagLevel {
        case .smooth:
            color = .green
            key = .cpuLagSmooth
        case .warn:
            color = .orange
            key = .cpuLagWarn
        case .risk:
            color = .red
            key = .cpuLagRisk
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            LocalizedText(key)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(color.opacity(0.15))
        )
        .overlay(
            Capsule()
                .strokeBorder(color.opacity(0.35), lineWidth: 0.5)
        )
        .fixedSize()
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(2)
            Spacer(minLength: 4)
            Button {
                store.dismissError()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.orange.opacity(0.14))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.5)
        )
    }

    private func actionBanner(_ banner: CPUActionBanner) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.teal)
                .frame(width: 6, height: 6)

            VStack(alignment: .leading, spacing: 1) {
                Text(banner.message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let preview = banner.commandPreview, !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 4)

            if banner.canUndo {
                Button {
                    Task { await store.undoLastAction() }
                } label: {
                    LocalizedText(.cpuBannerUndo)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(Color.accentColor.opacity(0.15))
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            Button {
                store.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color.teal.opacity(0.13))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.teal.opacity(0.30), lineWidth: 0.5)
        )
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var bottomTabbedSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $activeTab) {
                Text("\(L(.cpuTabLiveProcesses)) (\(store.processes.count))")
                    .tag(MainTab.live)
                Text("\(L(.cpuTabManualRules)) (\(store.rules.count))")
                    .tag(MainTab.rules)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch activeTab {
            case .live:
                liveProcessesTab
            case .rules:
                manualRulesTab
            }
        }
    }

    private var liveProcessesTab: some View {
        let allVisibleThrottled = !store.processes.isEmpty && store.processes.allSatisfy(\.isThrottled)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LocalizedText(.cpuLiveHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Task {
                        if allVisibleThrottled {
                            await store.restoreAllThrottledProcesses()
                        } else {
                            await store.throttleHighCPUProcesses()
                        }
                    }
                } label: {
                    LocalizedText(allVisibleThrottled ? .cpuLiveBatchRestore : .cpuLiveBatchThrottle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(Color.primary.opacity(0.07))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .disabled(store.processes.isEmpty)
                .opacity(store.processes.isEmpty ? 0.45 : 1)
                .fixedSize()
            }

            if store.processes.isEmpty {
                LocalizedText(.cpuLiveEmpty)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(store.processes) { proc in
                        LiveProcessRow(
                            process: proc,
                            hasRule: store.hasRule(forProcessName: proc.name),
                            onToggleThrottle: {
                                Task { await store.toggleProcessThrottle(pid: proc.pid) }
                            },
                            onAddRule: {
                                Task { await store.addProcessRule(name: proc.name) }
                            }
                        )
                    }
                }
            }
        }
    }

    private var manualRulesTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                LocalizedText(.cpuRulesHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        isAddRulePanelOpen.toggle()
                    }
                    if isAddRulePanelOpen {
                        Task { await store.refreshDetectedTools() }
                    }
                } label: {
                    LocalizedText(isAddRulePanelOpen ? .cpuRulesCollapseButton : .cpuRulesAddButton)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isAddRulePanelOpen ? Color.primary : Color.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isAddRulePanelOpen ? Color.primary.opacity(0.08) : Color.accentColor)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            if isAddRulePanelOpen {
                CPUAddRuleSheetView(
                    store: store,
                    onCollapse: {
                        withAnimation(.easeOut(duration: 0.16)) {
                            isAddRulePanelOpen = false
                        }
                    }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if store.rules.isEmpty {
                VStack(spacing: 8) {
                    LocalizedText(.cpuRulesEmpty)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if !isAddRulePanelOpen {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                isAddRulePanelOpen = true
                            }
                            Task { await store.refreshDetectedTools() }
                        } label: {
                            LocalizedText(.cpuRulesAddButton)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    Capsule()
                                        .fill(Color.accentColor.opacity(0.14))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.5)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.vertical, 18)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            Color.primary.opacity(0.14),
                            style: StrokeStyle(lineWidth: 0.8, dash: [4, 3])
                        )
                )
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(store.rules) { rule in
                        ManualRuleRow(store: store, rule: rule)
                    }
                }
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 8) {
            Text(L(.cpuFooterStatus, store.activeThrottledCount, store.rules.count))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Button {
                Task { await store.restoreAllDefaults() }
            } label: {
                LocalizedText(.cpuFooterRestoreAll)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.06))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct LiveProcessRow: View {
    let process: CPUProcessInfo
    let hasRule: Bool
    let onToggleThrottle: () -> Void
    let onAddRule: () -> Void

    @State private var isHovered: Bool = false

    private var accentTone: Color {
        if process.isThrottled { return .teal }
        if process.cpuPercent >= 120 { return .red }
        if process.cpuPercent >= 60 { return .orange }
        return .accentColor
    }

    private var memoryLabel: String {
        if process.memoryMB >= 1024 {
            return String(format: "%.1f GB", process.memoryMB / 1024.0)
        }
        return String(format: "%.0f MB", process.memoryMB)
    }

    var body: some View {
        HStack(spacing: 7) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(accentTone.opacity(0.15))
                    .frame(width: 24, height: 24)
                Image(systemName: process.isThrottled ? "leaf.fill" : "gauge.with.needle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accentTone)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(process.name)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if process.isThrottled {
                        LocalizedText(.cpuLiveECoreBadge)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.teal)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.teal.opacity(0.16)))
                            .fixedSize()
                    }
                }

                Text("PID \(process.pid) · \(memoryLabel)")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("\(Int(process.cpuPercent.rounded()))%")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(process.isThrottled ? .teal : (process.cpuPercent >= 60 ? accentTone : .primary))
                .frame(minWidth: 38, alignment: .trailing)

            Button(action: onToggleThrottle) {
                HStack(spacing: 3) {
                    LocalizedText(process.isThrottled ? .cpuLiveRestore : .cpuLiveMoveToECore)
                        .font(.system(size: 10.5, weight: .medium))
                    Text(process.isThrottled ? "-B" : "-b")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .opacity(0.8)
                }
                .foregroundStyle(process.isThrottled ? Color.white : Color.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(process.isThrottled ? Color.teal : Color.primary.opacity(0.08))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            process.isThrottled ? Color.clear : Color.primary.opacity(0.10),
                            lineWidth: 0.5
                        )
                )
            }
            .buttonStyle(.plain)
            .fixedSize()

            if hasRule {
                LocalizedText(.cpuLiveInRules)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.green.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(Color.green.opacity(0.3), lineWidth: 0.5))
                    .fixedSize()
            } else {
                Button(action: onAddRule) {
                    LocalizedText(.cpuLiveAddRule)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Color.primary.opacity(0.05)))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    process.isThrottled
                        ? Color.teal.opacity(0.11)
                        : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
        )
        .onHoverSafe { isHovered = $0 }
    }
}

private struct ManualRuleRow: View {
    @Bindable var store: CPUControlStore
    let rule: CPURule

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill((rule.isConfigurableTool ? Color.indigo : Color.teal).opacity(0.16))
                    .frame(width: 24, height: 24)
                Image(systemName: rule.isConfigurableTool ? "slider.horizontal.3" : "leaf.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(rule.isConfigurableTool ? .indigo : .teal)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.displayName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    LocalizedText(rule.isConfigurableTool ? .cpuRulesBadgeCoreCap : .cpuRulesBadgeECore)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(rule.isConfigurableTool ? .indigo : .teal)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill((rule.isConfigurableTool ? Color.indigo : Color.teal).opacity(0.15))
                        )
                        .fixedSize()
                }

                if case .configurableTool(let tool) = rule.kind {
                    Text(tool.configHint)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ruleControls

            Toggle(
                "",
                isOn: Binding(
                    get: { rule.isEnabled },
                    set: { enabled in
                        Task { await store.setRuleEnabled(id: rule.id, enabled: enabled) }
                    }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            Button {
                Task { await store.removeRule(id: rule.id) }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L(.cpuRulesRemoveHelp))
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
        )
        .opacity(rule.isEnabled ? 1.0 : 0.6)
    }

    @ViewBuilder
    private var ruleControls: some View {
        switch rule.kind {
        case .configurableTool:
            HStack(spacing: 4) {
                Button {
                    let nextMode: CPUToolCapMode
                    switch rule.toolCapMode {
                    case .followGlobal:
                        let seed = min(store.topology.totalCores, max(1, store.globalCoreCap))
                        nextMode = .customCores(seed)
                    case .customCores:
                        nextMode = .followGlobal
                    }
                    Task { await store.setToolRuleMode(id: rule.id, mode: nextMode) }
                } label: {
                    Text(toolModeLabel)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(rule.toolCapMode == .followGlobal ? Color.indigo : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(
                                    rule.toolCapMode == .followGlobal
                                        ? Color.indigo.opacity(0.14)
                                        : Color.primary.opacity(0.06)
                                )
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    rule.toolCapMode == .followGlobal
                                        ? Color.indigo.opacity(0.32)
                                        : Color.primary.opacity(0.09),
                                    lineWidth: 0.5
                                )
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()

                if case .customCores(let customCores) = rule.toolCapMode {
                    HStack(spacing: 0) {
                        Button {
                            let next = max(1, customCores - 1)
                            Task { await store.setToolRuleMode(id: rule.id, mode: .customCores(next)) }
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 18, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(customCores <= 1)

                        Text(L(.cpuCoresCountShort, customCores))
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .frame(minWidth: 30)

                        Button {
                            let next = min(store.topology.totalCores, customCores + 1)
                            Task { await store.setToolRuleMode(id: rule.id, mode: .customCores(next)) }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 18, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(customCores >= store.topology.totalCores)
                    }
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
                }
            }

        case .processThrottle:
            LocalizedText(.cpuRulesProcessPolicy)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.teal)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.teal.opacity(0.14)))
                .overlay(Capsule().strokeBorder(Color.teal.opacity(0.30), lineWidth: 0.5))
                .fixedSize()
        }
    }

    private var toolModeLabel: String {
        switch rule.toolCapMode {
        case .followGlobal:
            let effective = store.effectiveCores(for: rule) ?? store.globalCoreCap
            let suffix = effective >= store.topology.totalCores
                ? L(.cpuPresetUnlimited)
                : L(.cpuCoresCountShort, effective)
            return "\(L(.cpuRulesModeFollowGlobal)) · \(suffix)"
        case .customCores:
            return L(.cpuRulesModeCustom)
        }
    }
}

private struct CPUKeyboardMonitor: NSViewRepresentable {
    var onEscape: @MainActor (NSResponder?) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(onEscape: onEscape)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.hostView = view
        context.coordinator.install()
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.hostView = nsView
        context.coordinator.onEscape = onEscape
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.uninstall()
    }

    @MainActor
    final class Coordinator {
        var onEscape: @MainActor (NSResponder?) -> Bool
        weak var hostView: NSView?
        nonisolated(unsafe) private var monitor: Any?

        init(onEscape: @escaping @MainActor (NSResponder?) -> Bool) {
            self.onEscape = onEscape
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        func install() {
            uninstall()
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let keyCode = event.keyCode
                let eventWindowNumber = event.windowNumber
                let consumed: Bool = MainThreadIsolation.run {
                    guard let self,
                          let window = self.hostView?.window,
                          window.isVisible,
                          window.isKeyWindow,
                          eventWindowNumber == window.windowNumber else {
                        return false
                    }
                    if keyCode == 53 {
                        return self.onEscape(window.firstResponder)
                    }
                    return false
                }
                return consumed ? nil : event
            }
        }

        func uninstall() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
