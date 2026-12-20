import AppKit
import SwiftUI

struct CPUTopologyCardView: View {
    @Bindable var store: CPUControlStore
    @State private var dragPreviewCap: Int? = nil

    private var topology: CPUHardwareTopology { store.topology }
    private var snapshot: CPUSystemSnapshot { store.snapshot }
    private var performanceSamples: [CPUCoreSample] { snapshot.performanceCoreSamples }
    private var efficiencySamples: [CPUCoreSample] { snapshot.efficiencyCoreSamples }

    private var effectiveDisplayCap: Int {
        dragPreviewCap ?? store.globalCoreCap
    }

    private var displayedPCap: Int {
        let pCount = max(1, performanceSamples.count)
        return min(pCount, max(1, effectiveDisplayCap))
    }

    private var balancedPresetCores: Int {
        let pCount = max(1, topology.performanceCores)
        return max(1, min(pCount, pCount / 2))
    }

    private var quietPresetCores: Int {
        let pCount = max(1, topology.performanceCores)
        if pCount >= 12 { return 4 }
        return max(1, pCount / 3)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader
            clustersChart
            globalCapControlBar
            LocalizedText(.cpuGlobalCapFootnote)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            telemetryStrip
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
        )
    }

    private var cardHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                LocalizedText(.cpuTopologyTitle)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(topologyClusterTag)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) {
                Image(systemName: "arrow.left.and.right")
                    .font(.system(size: 9.5, weight: .medium))
                LocalizedText(.cpuTopologyDragHint)
                    .font(.system(size: 10.5))
            }
            .foregroundStyle(.tertiary)
        }
    }

    private var topologyClusterTag: String {
        if topology.hasEfficiencyCluster {
            return "\(topology.performanceCores)P + \(topology.efficiencyCores)E"
        }
        return "\(topology.totalCores)C"
    }

    private var clustersChart: some View {
        HStack(alignment: .top, spacing: 8) {
            performanceClusterView
                .layoutPriority(2)
            if topology.hasEfficiencyCluster && !efficiencySamples.isEmpty {
                efficiencyClusterView
                    .frame(width: efficiencyClusterWidth)
            }
        }
    }

    private var efficiencyClusterWidth: CGFloat {
        let eCount = max(1, efficiencySamples.count)
        let pCount = max(1, performanceSamples.count)
        let ratio = CGFloat(eCount) / CGFloat(pCount + eCount)
        return max(92, min(148, 396 * ratio))
    }

    private var performanceClusterView: some View {
        let samples = performanceSamples.isEmpty ? snapshot.cores : performanceSamples
        let pCount = max(1, samples.count)
        let pCap = min(pCount, displayedPCap)
        let reserved = max(0, pCount - pCap)
        let capFraction = CGFloat(pCap) / CGFloat(pCount)

        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(
                    topology.hasEfficiencyCluster
                        ? L(.cpuTopologyBudgetZone, pCap)
                        : L(.cpuTopologyAllCores, pCap)
                )
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.indigo)
                .lineLimit(1)
                Spacer(minLength: 4)
                if reserved > 0 {
                    Text(L(.cpuTopologyReservedZone, reserved))
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.green)
                        .lineLimit(1)
                }
            }
            .monospacedDigit()
            .frame(height: 15)

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let dividerX = width * capFraction

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.primary.opacity(0.05))

                    HStack(spacing: 0) {
                        Color.indigo.opacity(0.11)
                            .frame(width: dividerX)
                        Color.green.opacity(0.10)
                            .frame(maxWidth: .infinity)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    HStack(spacing: 3) {
                        ForEach(Array(samples.enumerated()), id: \.element.id) { index, core in
                            let inCap = index < pCap
                            CoreBarColumn(
                                sample: core,
                                barColor: performanceBarColor(utilization: core.utilization, inCap: inCap)
                            )
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 6)

                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)

                    capDividerHandle
                        .position(x: max(8, min(width - 8, dividerX)), y: geo.size.height / 2)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let rel = max(0, min(1, value.location.x / width))
                            let computed = max(1, min(pCount, Int((rel * CGFloat(pCount)).rounded())))
                            dragPreviewCap = computed
                        }
                        .onEnded { value in
                            let rel = max(0, min(1, value.location.x / width))
                            let computed = max(1, min(pCount, Int((rel * CGFloat(pCount)).rounded())))
                            dragPreviewCap = nil
                            Task { await store.setGlobalCoreCap(computed) }
                        }
                )
            }
            .frame(height: 76)
        }
    }

    private var capDividerHandle: some View {
        ZStack {
            Capsule()
                .fill(Color.accentColor)
                .frame(width: 2, height: 80)
                .shadow(color: Color.black.opacity(0.25), radius: 1, y: 0)

            RoundedRectangle(cornerRadius: 5)
                .fill(Color(nsColor: .controlBackgroundColor))
                .frame(width: 11, height: 22)
                .overlay(
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 0.8)
                )
                .overlay(
                    HStack(spacing: 2) {
                        Capsule().fill(Color.accentColor.opacity(0.85)).frame(width: 1.4, height: 8)
                        Capsule().fill(Color.accentColor.opacity(0.85)).frame(width: 1.4, height: 8)
                    }
                )
                .shadow(color: Color.black.opacity(0.25), radius: 2, y: 1)
        }
    }

    private var efficiencyClusterView: some View {
        VStack(spacing: 4) {
            Text(L(.cpuTopologyECores, efficiencySamples.count))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.teal)
                .monospacedDigit()
                .lineLimit(1)
                .frame(height: 15)

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.teal.opacity(0.11))

                HStack(spacing: 3) {
                    ForEach(efficiencySamples) { core in
                        CoreBarColumn(
                            sample: core,
                            barColor: core.utilization >= 0.85 ? .orange : .teal
                        )
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 6)

                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.teal.opacity(0.32), lineWidth: 0.5)
            }
            .frame(height: 76)
        }
    }

    private var globalCapControlBar: some View {
        HStack(spacing: 6) {
            LocalizedText(.cpuGlobalCapLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
                .fixedSize()

            quickCapChip(
                label: L(.cpuPresetUnlimited),
                targetCores: topology.totalCores
            )
            quickCapChip(
                label: L(.cpuPresetBalanced),
                targetCores: balancedPresetCores
            )
            quickCapChip(
                label: L(.cpuPresetQuiet),
                targetCores: quietPresetCores
            )

            Spacer(minLength: 4)

            HStack(spacing: 0) {
                Button {
                    let next = max(1, effectiveDisplayCap - 1)
                    Task { await store.setGlobalCoreCap(next) }
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(effectiveDisplayCap <= 1)
                .opacity(effectiveDisplayCap <= 1 ? 0.35 : 1)
                .help(L(.cpuDecreaseHelp))

                Text(
                    effectiveDisplayCap >= topology.totalCores
                        ? L(.cpuPresetUnlimited)
                        : L(.cpuCoresCountShort, effectiveDisplayCap)
                )
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .frame(minWidth: 42)
                .lineLimit(1)

                Button {
                    let next = min(topology.totalCores, effectiveDisplayCap + 1)
                    Task { await store.setGlobalCoreCap(next) }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(effectiveDisplayCap >= topology.totalCores)
                .opacity(effectiveDisplayCap >= topology.totalCores ? 0.35 : 1)
                .help(L(.cpuIncreaseHelp))
            }
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.primary.opacity(0.06))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
            )
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func quickCapChip(label: String, targetCores: Int) -> some View {
        let isActive = effectiveDisplayCap == targetCores
        return Button {
            Task { await store.setGlobalCoreCap(targetCores) }
        } label: {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(isActive ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                )
                .overlay(
                    Capsule()
                        .strokeBorder(
                            isActive ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                            lineWidth: 0.5
                        )
                )
                .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
        }
        .buttonStyle(.plain)
        .fixedSize()
    }

    private var telemetryStrip: some View {
        let pPercent = Int((snapshot.pCoreAverage * 100).rounded())
        let ePercent = Int((snapshot.eCoreAverage * 100).rounded())

        return HStack(spacing: 6) {
            telemetryCell(
                title: L(.cpuMetricPAvg),
                value: "\(pPercent)%",
                valueColor: pAverageColor(pPercent)
            )
            if topology.hasEfficiencyCluster {
                telemetryCell(
                    title: L(.cpuMetricEAvg),
                    value: "\(ePercent)%",
                    valueColor: ePercent >= 85 ? .orange : .teal
                )
            } else {
                telemetryCell(
                    title: L(.cpuMetricLoad),
                    value: String(format: "%.2f", snapshot.loadAverage1m),
                    valueColor: .primary
                )
            }
            telemetryCell(
                title: L(.cpuMetricHeadroom),
                value: L(.cpuMetricHeadroomValue, snapshot.headroomExact),
                valueColor: headroomColor(snapshot.headroomExact)
            )
            .layoutPriority(1)
        }
    }

    private func telemetryCell(title: String, value: String, valueColor: Color) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func performanceBarColor(utilization: Double, inCap: Bool) -> Color {
        if utilization >= 0.84 { return .red }
        if utilization >= 0.64 { return .orange }
        return inCap ? .indigo : .green
    }

    private func pAverageColor(_ percent: Int) -> Color {
        if percent >= 75 { return .red }
        if percent >= 45 { return .orange }
        return .green
    }

    private func headroomColor(_ cores: Double) -> Color {
        let ratio = cores / Double(max(1, topology.performanceCores))
        if ratio >= 0.5 { return .green }
        if ratio >= 0.25 { return .accentColor }
        return .orange
    }
}

private struct CoreBarColumn: View {
    let sample: CPUCoreSample
    let barColor: Color

    var body: some View {
        let clamped = max(0, min(1, sample.utilization))
        let pct = Int((clamped * 100).rounded())

        VStack(spacing: 3) {
            GeometryReader { geo in
                let fillHeight = max(3, geo.size.height * clamped)
                ZStack(alignment: .bottom) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.primary.opacity(0.08))
                    RoundedRectangle(cornerRadius: 2.5)
                        .fill(barColor)
                        .frame(height: fillHeight)
                        .animation(.easeOut(duration: 0.3), value: clamped)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)

            Text(sample.label)
                .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .help("\(sample.label) · \(pct)%")
    }
}
