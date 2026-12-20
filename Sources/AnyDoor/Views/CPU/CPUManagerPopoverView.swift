import AppKit
import PluginInterface
import PluginSupport
import SwiftUI

struct CPUManagerPopoverView: View {
    enum Presentation: Equatable {
        case popover
        case window
    }

    private static let popoverWidth: CGFloat = 468
    private static let popoverHeight: CGFloat = 608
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
    @State private var isActivityLogExpanded: Bool = true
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

                Text(store.topology.shortSummary)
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

    static func isSystemDaemonGroup(_ group: CPUProcessGroup) -> Bool {
        let candidatePaths = [group.bundlePath, group.executablePath].compactMap { $0 }
        guard !candidatePaths.isEmpty else { return false }
        return candidatePaths.contains { path in
            if path.hasPrefix("/System/Applications/") {
                return false
            }
            return path.hasPrefix("/System/")
                || path.hasPrefix("/usr/libexec/")
                || path.hasPrefix("/usr/sbin/")
                || path.hasPrefix("/sbin/")
        }
    }

    static func visibleLiveGroups(from store: CPUControlStore) -> [CPUProcessGroup] {
        let nonDaemon = store.processGroups.filter { group in
            if store.isGroupThrottled(group)
                || store.hasAlwaysThrottleRule(for: group)
                || store.hasNeverThrottleRule(for: group) {
                return true
            }
            return !isSystemDaemonGroup(group)
        }

        let active = nonDaemon.filter { group in
            store.isGroupThrottled(group)
                || store.hasAlwaysThrottleRule(for: group)
                || store.hasNeverThrottleRule(for: group)
                || group.pCoreUsage >= 0.05
                || group.totalCPUUsage >= 0.05
        }

        let base = active.isEmpty
            ? Array(nonDaemon.sorted { $0.totalCPUUsage > $1.totalCPUUsage }.prefix(8))
            : active

        return base.sorted { lhs, rhs in
            let lhsThrottled = store.isGroupThrottled(lhs)
            let rhsThrottled = store.isGroupThrottled(rhs)
            if lhsThrottled != rhsThrottled {
                return lhsThrottled
            }

            let lhsP = lhs.pCoreUsage < 0.05 ? 0.0 : lhs.pCoreUsage
            let rhsP = rhs.pCoreUsage < 0.05 ? 0.0 : rhs.pCoreUsage
            if lhsP != rhsP {
                return lhsP > rhsP
            }

            if lhs.totalCPUUsage != rhs.totalCPUUsage {
                return lhs.totalCPUUsage > rhs.totalCPUUsage
            }

            if lhs.memoryMB != rhs.memoryMB {
                return lhs.memoryMB > rhs.memoryMB
            }

            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private var displayedLiveGroups: [CPUProcessGroup] {
        Self.visibleLiveGroups(from: store)
    }

    private var bottomTabbedSection: some View {
        let liveGroups = displayedLiveGroups
        return VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $activeTab) {
                Text("\(L(.cpuTabLiveGroups)) (\(liveGroups.count))")
                    .tag(MainTab.live)
                Text("\(L(.cpuTabRulesAndTools)) (\(store.rules.count))")
                    .tag(MainTab.rules)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch activeTab {
            case .live:
                liveGroupsTab(liveGroups)
            case .rules:
                rulesAndToolsTab
            }
        }
    }

    private func liveGroupsTab(_ liveGroups: [CPUProcessGroup]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                LocalizedText(.cpuLiveHint)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button {
                    Task { await store.yieldHeavyBackgroundGroups() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "leaf.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.teal)
                        LocalizedText(.cpuLiveYieldBackground)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.primary)
                    }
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
                .disabled(liveGroups.isEmpty)
                .opacity(liveGroups.isEmpty ? 0.45 : 1)
                .fixedSize()
            }

            if liveGroups.isEmpty {
                LocalizedText(.cpuLiveEmpty)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 4) {
                    ForEach(liveGroups) { group in
                        LiveProcessGroupRow(
                            group: group,
                            isThrottled: store.isGroupThrottled(group),
                            throttleSource: store.throttleSource(for: group),
                            isSystemOverridden: store.isGroupSystemOverridden(group),
                            hasAlwaysRule: store.hasAlwaysThrottleRule(for: group),
                            hasNeverRule: store.hasNeverThrottleRule(for: group),
                            onToggleThrottle: {
                                Task { await store.toggleGroupThrottle(group) }
                            },
                            onAddAlwaysRule: {
                                Task { await store.addAlwaysThrottleRule(for: group) }
                            },
                            onAddNeverRule: {
                                Task { await store.addNeverThrottleRule(for: group) }
                            }
                        )
                    }
                }
            }
        }
    }

    private var rulesAndToolsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            persistentProcessRulesSection
            devToolConcurrencySection
            recentActivitySection
        }
    }

    private var persistentProcessRulesSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        LocalizedText(.cpuRulesProcessSectionTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        if !store.processRules.isEmpty {
                            Text("\(store.processRules.count)")
                                .font(.system(size: 10, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                    }
                    LocalizedText(.cpuRulesProcessSectionHint)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 6)

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        isAddRulePanelOpen.toggle()
                    }
                } label: {
                    LocalizedText(isAddRulePanelOpen ? .cpuRulesCollapseButton : .cpuRulesAddButton)
                        .font(.system(size: 10.5, weight: .semibold))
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

            if store.processRules.isEmpty {
                VStack(spacing: 8) {
                    LocalizedText(.cpuRulesEmpty)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if !isAddRulePanelOpen {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                isAddRulePanelOpen = true
                            }
                        } label: {
                            LocalizedText(.cpuRulesAddButton)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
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
                .padding(.horizontal, 12)
                .padding(.vertical, 14)
                .background(
                    RoundedRectangle(cornerRadius: 9)
                        .fill(Color.primary.opacity(0.03))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9)
                        .strokeBorder(
                            Color.primary.opacity(0.14),
                            style: StrokeStyle(lineWidth: 0.8, dash: [4, 3])
                        )
                )
            } else {
                LazyVStack(spacing: 5) {
                    ForEach(store.processRules) { rule in
                        ProcessRuleRow(store: store, rule: rule)
                    }
                }
            }
        }
    }

    private var devToolConcurrencySection: some View {
        let unaddedTools = store.detectedTools.filter { !store.hasRule(forTool: $0.id) }

        return VStack(alignment: .leading, spacing: 7) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    LocalizedText(.cpuToolSectionTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if !store.toolRules.isEmpty {
                        Text("\(store.toolRules.count)")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                }
                LocalizedText(.cpuToolNextBuildNote)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !store.toolRules.isEmpty {
                LazyVStack(spacing: 6) {
                    ForEach(store.toolRules) { rule in
                        ToolRuleRow(store: store, rule: rule)
                    }
                }
            }

            if !unaddedTools.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    LocalizedText(.cpuToolDetectedLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    VStack(spacing: 5) {
                        ForEach(unaddedTools) { tool in
                            DetectedToolRow(
                                tool: tool,
                                defaultCores: defaultSeedCores(for: tool),
                                onAdd: { cores in
                                    Task { await store.addToolRule(tool: tool.id, targetCores: cores) }
                                }
                            )
                        }
                    }
                }
            } else if store.toolRules.isEmpty {
                LocalizedText(.cpuToolEmpty)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color.primary.opacity(0.03))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
            }
        }
    }

    private func defaultSeedCores(for tool: DetectedCPUTool) -> Int {
        if let configured = tool.currentConfiguredCores {
            return max(1, min(store.topology.totalCores, configured))
        }
        let pCount = max(1, store.topology.performanceCores)
        return max(1, min(store.topology.totalCores, pCount / 2))
    }

    private var recentActivitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        isActivityLogExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isActivityLogExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        LocalizedText(.cpuActivitySectionTitle)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("\(store.activityLog.count)")
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                if !store.activityLog.isEmpty {
                    Button {
                        store.clearActivityLog()
                    } label: {
                        LocalizedText(.cpuActivityClear)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if isActivityLogExpanded {
                if store.activityLog.isEmpty {
                    LocalizedText(.cpuActivityEmpty)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.primary.opacity(0.03))
                        )
                } else {
                    LazyVStack(spacing: 4) {
                        ForEach(store.activityLog.prefix(15)) { event in
                            ActivityEventRow(
                                event: event,
                                canRestore: store.canRestoreEvent(event),
                                onRestore: {
                                    Task { await store.restoreFromEvent(event) }
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    private var footerSection: some View {
        HStack(spacing: 8) {
            Text(
                L(
                    .cpuFooterStatus,
                    store.activeThrottledGroupCount,
                    store.activeThrottledProcessCount,
                    store.rules.count
                )
            )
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

private struct LiveProcessGroupRow: View {
    let group: CPUProcessGroup
    let isThrottled: Bool
    let throttleSource: CPUThrottleSource?
    let isSystemOverridden: Bool
    let hasAlwaysRule: Bool
    let hasNeverRule: Bool
    let onToggleThrottle: () -> Void
    let onAddAlwaysRule: () -> Void
    let onAddNeverRule: () -> Void

    @State private var isHovered: Bool = false

    private var pCoreColor: Color {
        if isThrottled && group.pCoreUsage < 0.15 { return .teal }
        if group.pCoreUsage >= 2.0 { return .red }
        if group.pCoreUsage >= 0.5 { return .orange }
        if group.pCoreUsage >= 0.1 { return .primary }
        return .secondary
    }

    private var memoryLabel: String {
        if group.memoryMB >= 1024 {
            return String(format: "%.1f GB", group.memoryMB / 1024.0)
        }
        return String(format: "%.0f MB", group.memoryMB)
    }

    private var secondarySummary: String {
        let totalPct = Int((group.totalCPUUsage * 100).rounded())
        if group.memberCount > 1 {
            return "CPU \(totalPct)% · \(memoryLabel) · \(L(.cpuLiveMemberCount, group.memberCount))"
        }
        return "PID \(group.rootIdentity.pid) · CPU \(totalPct)% · \(memoryLabel)"
    }

    private var membersTooltip: String {
        if group.memberCount <= 1 {
            return group.executablePath ?? group.displayName
        }
        let topNames = group.memberSamples
            .sorted { $0.totalCPUUsage > $1.totalCPUUsage }
            .prefix(5)
            .map { "\($0.name) (\($0.pid))" }
            .joined(separator: ", ")
        return topNames
    }

    var body: some View {
        HStack(spacing: 8) {
            CPUProcessIconView(
                icon: CPUAppIconProvider.shared.icon(for: group.asProcessInfo),
                size: 28,
                showThrottledBadge: isThrottled
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(group.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if group.memberCount > 1 {
                        Text("(\(group.memberCount))")
                            .font(.system(size: 10.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }

                    if isThrottled {
                        compactTag(L(.cpuLiveECoreBadge), color: .teal)
                    }

                    if isSystemOverridden {
                        compactTag(L(.cpuLiveSourceOverride), color: .orange)
                    } else if let source = throttleSource {
                        switch source {
                        case .autoYield:
                            compactTag(L(.cpuLiveSourceAuto), color: .blue)
                        case .manualRule:
                            compactTag(L(.cpuLiveSourceRule), color: .indigo)
                        case .manualOnce:
                            compactTag(L(.cpuLiveSourceManual), color: .secondary)
                        }
                    }

                    if hasNeverRule {
                        compactTag(L(.cpuLiveWhitelistBadge), color: .green)
                    }
                }

                Text(secondarySummary)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(membersTooltip)

            Text(L(.cpuLivePCoreFormat, group.pCoreUsage))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(pCoreColor)
                .frame(minWidth: 50, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)

            Button(action: onToggleThrottle) {
                LocalizedText(isThrottled ? .cpuLiveRestore : .cpuLiveMoveToECore)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isThrottled ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule()
                            .fill(isThrottled ? Color.teal : Color.primary.opacity(0.08))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isThrottled ? Color.clear : Color.primary.opacity(0.10),
                                lineWidth: 0.5
                            )
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()

            Menu {
                Button(action: onAddAlwaysRule) {
                    Text(hasAlwaysRule ? "✓ \(L(.cpuLiveAlwaysThrottle))" : L(.cpuLiveAlwaysThrottle))
                }
                Button(action: onAddNeverRule) {
                    Text(hasNeverRule ? "✓ \(L(.cpuLiveNeverThrottle))" : L(.cpuLiveNeverThrottle))
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.primary.opacity(0.055))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
                    )
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(L(.cpuLiveMoreActionsHelp))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(
                    isThrottled
                        ? Color.teal.opacity(0.11)
                        : (isHovered ? Color.primary.opacity(0.06) : Color.clear)
                )
        )
        .onHoverSafe { isHovered = $0 }
    }

    private func compactTag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.15)))
            .fixedSize()
    }
}

private struct ProcessRuleRow: View {
    @Bindable var store: CPUControlStore
    let rule: CPURule

    private var resolvedIcon: CPUResolvedIcon {
        let activeProcess = store.matchingGroup(for: rule)?.asProcessInfo ?? syntheticProcessInfo
        return CPUAppIconProvider.shared.icon(
            forRuleProcessName: rule.displayName,
            activeProcess: activeProcess
        )
    }

    private var syntheticProcessInfo: CPUProcessInfo? {
        guard let path = rule.matchPath, !path.isEmpty else { return nil }
        return CPUProcessInfo(
            pid: 0,
            name: rule.displayName,
            executablePath: path,
            cpuPercent: 0,
            memoryMB: 0,
            isThrottled: false
        )
    }

    var body: some View {
        let badgeKey: L10n.Key = rule.isNeverThrottle ? .cpuRulesBadgeNever : .cpuRulesBadgeAlways
        let badgeColor: Color = rule.isNeverThrottle ? .green : .teal

        HStack(spacing: 8) {
            CPUProcessIconView(
                icon: resolvedIcon,
                size: 26,
                showThrottledBadge: rule.isAlwaysThrottle && rule.isEnabled
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.displayName)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    LocalizedText(badgeKey)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(badgeColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(badgeColor.opacity(0.15)))
                        .fixedSize()
                }

                if let matchPath = rule.matchPath, !matchPath.isEmpty {
                    Text(matchPath)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
}

private struct ToolRuleRow: View {
    @Bindable var store: CPUControlStore
    let rule: CPURule

    private var toolID: CPUToolID? {
        if case .configurableTool(let tool) = rule.kind {
            return tool
        }
        return nil
    }

    private var targetCores: Int {
        max(1, min(store.topology.totalCores, rule.targetCores ?? max(1, store.topology.performanceCores / 2)))
    }

    var body: some View {
        if let tool = toolID {
            let detected = store.detectedTool(for: tool)
            let currentText = detected?.currentConfiguredCores.map { L(.cpuToolCurrentValue, $0) }
                ?? L(.cpuToolCurrentDefault)
            let originalText = rule.originalCores.map { L(.cpuToolOriginalValue, $0) }
                ?? L(.cpuToolOriginalDefault)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    CPUProcessIconView(
                        icon: CPUAppIconProvider.shared.icon(forTool: tool),
                        size: 26,
                        showThrottledBadge: false
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(tool.displayName)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            Text(currentText)
                                .font(.system(size: 9.5, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.indigo.opacity(0.14)))
                                .fixedSize()
                        }

                        Text("\(tool.configHint) · \(originalText)")
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 0) {
                        Button {
                            let next = max(1, targetCores - 1)
                            Task { await store.setToolRuleCores(id: rule.id, cores: next) }
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(targetCores <= 1)
                        .opacity(targetCores <= 1 ? 0.35 : 1)
                        .help(L(.cpuDecreaseHelp))

                        Text(L(.cpuCoresCountShort, targetCores))
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .frame(minWidth: 32)

                        Button {
                            let next = min(store.topology.totalCores, targetCores + 1)
                            Task { await store.setToolRuleCores(id: rule.id, cores: next) }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(targetCores >= store.topology.totalCores)
                        .opacity(targetCores >= store.topology.totalCores ? 0.35 : 1)
                        .help(L(.cpuIncreaseHelp))
                    }
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))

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

                if tool == .cargo {
                    HStack(spacing: 4) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 9.5))
                        LocalizedText(.cpuToolCargoOverrideHint)
                            .font(.system(size: 9.5))
                    }
                    .foregroundStyle(.orange)
                    .padding(.leading, 34)
                }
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
    }
}

private struct DetectedToolRow: View {
    let tool: DetectedCPUTool
    let defaultCores: Int
    let onAdd: (Int) -> Void

    var body: some View {
        let currentText = tool.currentConfiguredCores.map { L(.cpuToolCurrentValue, $0) }
            ?? L(.cpuToolCurrentDefault)

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                CPUProcessIconView(
                    icon: CPUAppIconProvider.shared.icon(forTool: tool.id),
                    size: 24,
                    showThrottledBadge: false
                )

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(tool.displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text(currentText)
                            .font(.system(size: 9.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                            .fixedSize()
                    }

                    Text(tool.configHint)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    onAdd(defaultCores)
                } label: {
                    LocalizedText(.cpuToolAddButton)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(Color.accentColor.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .fixedSize()
            }

            if tool.id == .cargo {
                HStack(spacing: 4) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 9.5))
                    LocalizedText(.cpuToolCargoOverrideHint)
                        .font(.system(size: 9.5))
                }
                .foregroundStyle(.orange)
                .padding(.leading, 32)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }
}

private struct ActivityEventRow: View {
    let event: CPUThrottleEvent
    let canRestore: Bool
    let onRestore: () -> Void

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var iconSpec: (symbol: String, color: Color) {
        switch event.kind {
        case .throttled:
            return ("leaf.fill", .teal)
        case .restored:
            return ("arrow.uturn.backward", .blue)
        case .systemOverride:
            return ("exclamationmark.triangle.fill", .orange)
        case .idleReleased:
            return ("moon.zzz.fill", .orange)
        case .toolConfigured:
            return ("slider.horizontal.3", .indigo)
        case .toolRestored:
            return ("arrow.counterclockwise", .secondary)
        }
    }

    private var sourceTag: (text: String, color: Color)? {
        guard let source = event.source else { return nil }
        switch source {
        case .autoYield:
            return (L(.cpuLiveSourceAuto), .blue)
        case .manualRule:
            return (L(.cpuLiveSourceRule), .indigo)
        case .manualOnce:
            return (L(.cpuLiveSourceManual), .secondary)
        }
    }

    var body: some View {
        let spec = iconSpec
        HStack(spacing: 7) {
            Image(systemName: spec.symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(spec.color)
                .frame(width: 18, height: 18)
                .background(Circle().fill(spec.color.opacity(0.14)))

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(event.targetName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let tag = sourceTag {
                        Text(tag.text)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(tag.color)
                            .padding(.horizontal, 4.5)
                            .padding(.vertical, 0.5)
                            .background(Capsule().fill(tag.color.opacity(0.14)))
                            .fixedSize()
                    }

                    if event.processCount > 1 {
                        Text(L(.cpuActivityProcessCount, event.processCount))
                            .font(.system(size: 9.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }

                Text(event.reason)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Text(Self.timeFormatter.string(from: event.timestamp))
                .font(.system(size: 9.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .fixedSize()

            if canRestore {
                Button(action: onRestore) {
                    LocalizedText(.cpuActivityRestore)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.035))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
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
