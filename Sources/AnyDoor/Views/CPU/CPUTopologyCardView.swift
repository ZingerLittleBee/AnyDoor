import AppKit
import SwiftUI

struct CPUTopologyCardView: View {
    @Bindable var store: CPUControlStore

    private var topology: CPUHardwareTopology { store.topology }
    private var snapshot: CPUSystemSnapshot { store.snapshot }
    private var performanceSamples: [CPUCoreSample] { snapshot.performanceCoreSamples }
    private var efficiencySamples: [CPUCoreSample] { snapshot.efficiencyCoreSamples }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topologySection
            autoYieldCard
        }
    }

    private var topologySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            cardHeader
            clustersChart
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
            Text(L(.cpuTopologyLoadTag, snapshot.loadAverage1m))
                .font(.system(size: 10.5, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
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
        let pCount = samples.count

        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(
                    topology.hasEfficiencyCluster
                        ? L(.cpuTopologyPCores, pCount)
                        : L(.cpuTopologyAllCores, pCount)
                )
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.indigo)
                .lineLimit(1)
                Spacer(minLength: 4)
            }
            .monospacedDigit()
            .frame(height: 15)

            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.indigo.opacity(0.08))

                HStack(spacing: 3) {
                    ForEach(samples) { core in
                        CoreBarColumn(
                            sample: core,
                            barColor: performanceBarColor(utilization: core.utilization)
                        )
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 6)

                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.indigo.opacity(0.22), lineWidth: 0.5)
            }
            .frame(height: 76)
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

    private var telemetryStrip: some View {
        let pPercent = Int((snapshot.pCoreAverage * 100).rounded())
        let ePercent = Int((snapshot.eCoreAverage * 100).rounded())
        let interactivity = interactivityDisplay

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
                title: L(.cpuMetricInteractivity),
                value: interactivity.text,
                valueColor: interactivity.color
            )
            .layoutPriority(1)
        }
    }

    private var interactivityDisplay: (text: String, color: Color) {
        let levelColor: Color
        switch snapshot.lagLevel {
        case .smooth:
            levelColor = .green
        case .warn:
            levelColor = .orange
        case .risk:
            levelColor = .red
        }

        switch snapshot.lagReason {
        case .none:
            return (L(.cpuMetricInteractivitySmooth), .green)
        case .frontmostQueueDelay:
            let pct = max(1, Int((snapshot.frontmostRunnableRatio * 100).rounded()))
            return (L(.cpuMetricInteractivityQueue, pct), levelColor)
        case .interactionJitter:
            return (L(.cpuMetricInteractivityJitter, snapshot.interactionJitterP95Ms), levelColor)
        case .thermalPressure:
            return (L(.cpuMetricInteractivityThermal), levelColor)
        case .highPCoreLoad:
            return (L(.cpuMetricInteractivityHighLoad), levelColor)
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

    private var autoYieldCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: store.autoYieldEnabled ? "shield.lefthalf.filled" : "shield")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(autoYieldAccentColor)

                LocalizedText(.cpuAutoYieldTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)

                if store.autoYieldEnabled {
                    autoYieldStatusPill
                }

                Spacer(minLength: 6)

                Toggle(
                    "",
                    isOn: Binding(
                        get: { store.autoYieldEnabled },
                        set: { enabled in
                            Task { await store.setAutoYieldEnabled(enabled) }
                        }
                    )
                )
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            LocalizedText(.cpuAutoYieldDescription)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(
                    store.autoYieldEnabled
                        ? autoYieldAccentColor.opacity(0.07)
                        : Color.primary.opacity(0.04)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(
                    store.autoYieldEnabled
                        ? autoYieldAccentColor.opacity(0.28)
                        : Color.primary.opacity(0.09),
                    lineWidth: 0.5
                )
        )
    }

    private var autoYieldAccentColor: Color {
        guard store.autoYieldEnabled else { return .secondary }
        if store.isPausedForUserIdle { return .orange }
        if store.autoYieldThrottledGroupCount > 0 { return .teal }
        return snapshot.lagLevel == .smooth ? .green : .teal
    }

    private var autoYieldStatusPill: some View {
        let text: String
        let color: Color
        if store.isPausedForUserIdle {
            text = L(.cpuAutoYieldStatusIdle)
            color = .orange
        } else if store.autoYieldThrottledGroupCount > 0 {
            text = L(.cpuAutoYieldStatusYielding, store.autoYieldThrottledGroupCount)
            color = .teal
        } else if snapshot.lagLevel == .smooth {
            text = L(.cpuAutoYieldStatusReady)
            color = .green
        } else {
            text = L(.cpuAutoYieldStatusStandbyPCoreFree)
            color = .teal
        }

        return HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 5, height: 5)
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(color)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(
            Capsule()
                .fill(color.opacity(0.14))
        )
        .overlay(
            Capsule()
                .strokeBorder(color.opacity(0.30), lineWidth: 0.5)
        )
        .fixedSize()
    }

    private func performanceBarColor(utilization: Double) -> Color {
        if utilization >= 0.84 { return .red }
        if utilization >= 0.64 { return .orange }
        return .indigo
    }

    private func pAverageColor(_ percent: Int) -> Color {
        if percent >= 75 { return .red }
        if percent >= 45 { return .orange }
        return .green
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
