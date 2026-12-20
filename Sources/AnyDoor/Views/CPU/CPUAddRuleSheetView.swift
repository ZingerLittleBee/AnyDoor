import AppKit
import SwiftUI

struct CPUAddRuleSheetView: View {
    enum SubTab: Hashable {
        case active
        case manual
    }

    enum RuleMode: Hashable {
        case alwaysThrottle
        case neverThrottle
    }

    @Bindable var store: CPUControlStore
    var onCollapse: () -> Void

    @State private var subTab: SubTab = .active
    @State private var ruleMode: RuleMode = .alwaysThrottle
    @State private var manualTargetInput: String = ""
    @FocusState private var manualInputFocused: Bool

    private var uniqueActiveGroups: [CPUProcessGroup] {
        var seen: Set<String> = []
        var result: [CPUProcessGroup] = []
        for group in CPUManagerPopoverView.visibleLiveGroups(from: store) {
            let key = (group.bundlePath ?? group.executablePath ?? group.displayName)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(group)
            if result.count >= 8 { break }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                ruleModeChip(
                    mode: .alwaysThrottle,
                    titleKey: .cpuAddRuleTypeAlways,
                    color: .teal
                )
                ruleModeChip(
                    mode: .neverThrottle,
                    titleKey: .cpuAddRuleTypeNever,
                    color: .green
                )
                Spacer(minLength: 4)
            }

            Picker("", selection: $subTab) {
                LocalizedText(.cpuAddTabActive).tag(SubTab.active)
                LocalizedText(.cpuAddTabManual).tag(SubTab.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            switch subTab {
            case .active:
                activeGroupsContent
            case .manual:
                manualContent
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.7)
        )
        .onChange(of: subTab) { _, next in
            if next == .manual {
                manualInputFocused = true
            }
        }
    }

    private func ruleModeChip(mode: RuleMode, titleKey: L10n.Key, color: Color) -> some View {
        let isSelected = ruleMode == mode
        return Button {
            ruleMode = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: mode == .alwaysThrottle ? "leaf.fill" : "checkmark.shield.fill")
                    .font(.system(size: 9.5, weight: .semibold))
                LocalizedText(titleKey)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(isSelected ? color : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(isSelected ? color.opacity(0.16) : Color.primary.opacity(0.05))
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isSelected ? color.opacity(0.42) : Color.primary.opacity(0.09),
                        lineWidth: 0.6
                    )
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    @ViewBuilder
    private var activeGroupsContent: some View {
        if uniqueActiveGroups.isEmpty {
            LocalizedText(.cpuAddDetectedEmpty)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 12)
        } else {
            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 6),
                    GridItem(.flexible(), spacing: 6)
                ],
                spacing: 6
            ) {
                ForEach(uniqueActiveGroups) { group in
                    activeGroupTile(group)
                }
            }
        }
    }

    private func activeGroupTile(_ group: CPUProcessGroup) -> some View {
        let alreadyAdded: Bool
        switch ruleMode {
        case .alwaysThrottle:
            alreadyAdded = store.hasAlwaysThrottleRule(for: group)
        case .neverThrottle:
            alreadyAdded = store.hasNeverThrottleRule(for: group)
        }
        let isThrottled = store.isGroupThrottled(group)
        let titleText = group.memberCount > 1
            ? "\(group.displayName) (\(group.memberCount))"
            : group.displayName

        return HStack(spacing: 6) {
            CPUProcessIconView(
                icon: CPUAppIconProvider.shared.icon(for: group.asProcessInfo),
                size: 24,
                showThrottledBadge: isThrottled
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(titleText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text("\(L(.cpuLivePCoreFormat, group.pCoreUsage)) · \(Int((group.totalCPUUsage * 100).rounded()))%")
                    .font(.system(size: 9.5))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if alreadyAdded {
                addedBadge
            } else {
                addButton {
                    Task {
                        switch ruleMode {
                        case .alwaysThrottle:
                            await store.addAlwaysThrottleRule(for: group)
                        case .neverThrottle:
                            await store.addNeverThrottleRule(for: group)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private var manualContent: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField(L(.cpuAddManualPlaceholder), text: $manualTargetInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 7)
                            .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7)
                            .strokeBorder(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
                    .focused($manualInputFocused)
                    .onSubmit(submitManualInput)

                Button(action: submitManualInput) {
                    LocalizedText(.cpuAddActionAdd)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(canSubmitManual ? Color.accentColor : Color.accentColor.opacity(0.4))
                        )
                }
                .buttonStyle(.plain)
                .disabled(!canSubmitManual)
            }

            LocalizedText(ruleMode == .alwaysThrottle ? .cpuAddManualHintAlways : .cpuAddManualHintNever)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var canSubmitManual: Bool {
        !manualTargetInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitManualInput() {
        let trimmed = manualTargetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let targetName: String
        let matchPath: String?
        if trimmed.contains("/") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            let last = (expanded as NSString).lastPathComponent
            let cleanBase = last.lowercased().hasSuffix(".app")
                ? String(last.dropLast(4))
                : last
            targetName = cleanBase.isEmpty ? trimmed : cleanBase
            matchPath = expanded
        } else {
            targetName = trimmed
            matchPath = nil
        }

        let selectedMode = ruleMode
        manualTargetInput = ""
        Task {
            switch selectedMode {
            case .alwaysThrottle:
                await store.addAlwaysThrottleRule(target: targetName, matchPath: matchPath)
            case .neverThrottle:
                await store.addNeverThrottleRule(target: targetName, matchPath: matchPath)
            }
        }
        onCollapse()
    }

    private func addButton(action: @escaping () -> Void) -> some View {
        let color: Color = ruleMode == .alwaysThrottle ? .teal : .green
        return Button(action: action) {
            LocalizedText(.cpuAddActionAdd)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(color)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(color.opacity(0.14))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(color.opacity(0.32), lineWidth: 0.5)
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var addedBadge: some View {
        LocalizedText(.cpuAddActionAdded)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.green)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(Color.green.opacity(0.14))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.green.opacity(0.3), lineWidth: 0.5)
            )
            .fixedSize()
    }
}
