import AppKit
import SwiftUI

struct CPUAddRuleSheetView: View {
    enum SubTab: Hashable {
        case detected
        case manual
    }

    @Bindable var store: CPUControlStore
    var onCollapse: () -> Void

    @State private var subTab: SubTab = .detected
    @State private var manualProcessName: String = ""
    @FocusState private var manualInputFocused: Bool

    private var uniqueActiveProcesses: [CPUProcessInfo] {
        var seen: Set<String> = []
        var result: [CPUProcessInfo] = []
        for proc in store.processes {
            let key = proc.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(proc)
            if result.count >= 8 { break }
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("", selection: $subTab) {
                LocalizedText(.cpuAddTabDetected).tag(SubTab.detected)
                LocalizedText(.cpuAddTabManual).tag(SubTab.manual)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)

            switch subTab {
            case .detected:
                detectedContent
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

    @ViewBuilder
    private var detectedContent: some View {
        if store.detectedTools.isEmpty && uniqueActiveProcesses.isEmpty {
            LocalizedText(.cpuAddDetectedEmpty)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, 12)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !store.detectedTools.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        LocalizedText(.cpuAddSectionTools)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 6),
                                GridItem(.flexible(), spacing: 6)
                            ],
                            spacing: 6
                        ) {
                            ForEach(store.detectedTools) { tool in
                                detectedToolTile(tool)
                            }
                        }
                    }
                }

                if !uniqueActiveProcesses.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        LocalizedText(.cpuAddSectionProcesses)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)

                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 6),
                                GridItem(.flexible(), spacing: 6)
                            ],
                            spacing: 6
                        ) {
                            ForEach(uniqueActiveProcesses) { proc in
                                detectedProcessTile(proc)
                            }
                        }
                    }
                }
            }
        }
    }

    private func detectedToolTile(_ tool: DetectedCPUTool) -> some View {
        let alreadyAdded = store.hasRule(forTool: tool.id)
        let metaText: String
        if let current = tool.currentConfiguredCores {
            metaText = L(.cpuToolCurrentCap, current)
        } else {
            metaText = L(.cpuRulesBadgeCoreCap)
        }

        return HStack(spacing: 6) {
            CPUProcessIconView(
                icon: CPUAppIconProvider.shared.icon(forTool: tool.id),
                size: 24,
                showThrottledBadge: false
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(tool.displayName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(metaText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if alreadyAdded {
                addedBadge
            } else {
                addButton {
                    Task { await store.addToolRule(tool: tool.id, mode: .followGlobal) }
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
        .help(tool.configHint)
    }

    private func detectedProcessTile(_ proc: CPUProcessInfo) -> some View {
        let alreadyAdded = store.hasRule(forProcessName: proc.name)

        return HStack(spacing: 6) {
            CPUProcessIconView(
                icon: CPUAppIconProvider.shared.icon(for: proc),
                size: 24,
                showThrottledBadge: proc.isThrottled
            )
            VStack(alignment: .leading, spacing: 1) {
                Text(proc.name)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(Int(proc.cpuPercent.rounded()))% · \(L(.cpuRulesBadgeECore))")
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if alreadyAdded {
                addedBadge
            } else {
                addButton {
                    Task { await store.addProcessRule(name: proc.name) }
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
                TextField(L(.cpuAddManualPlaceholder), text: $manualProcessName)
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
                    .onSubmit(submitManualProcess)

                Button(action: submitManualProcess) {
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

            LocalizedText(.cpuAddManualHint)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }

    private var canSubmitManual: Bool {
        !manualProcessName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submitManualProcess() {
        let trimmed = manualProcessName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        manualProcessName = ""
        Task { await store.addProcessRule(name: trimmed) }
        onCollapse()
    }

    private func addButton(action: @escaping () -> Void) -> some View {
        Button(action: action) {
            LocalizedText(.cpuAddActionAdd)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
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
