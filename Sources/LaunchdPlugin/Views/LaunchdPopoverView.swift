import PluginInterface
import PluginSupport
import SwiftUI

struct LaunchdPopoverView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var store: LaunchdStore
    let context: PluginPanelPopoverContext

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if !store.brokenJobs.isEmpty {
                brokenSection
                Divider()
            }

            pinnedSection

            Divider()
            footer
        }
        .frame(width: 340)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHoverSafe { context.onHoverChange($0) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "gearshape.2")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                LocalizedText(.popoverTitle)
                    .font(.headline)
                Spacer()
                Button {
                    Task { await store.refresh(force: true) }
                } label: {
                    if store.isLoading {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                    }
                }
                .buttonStyle(.plain)
                .help(L(host, .refreshHelp))
            }

            HStack(spacing: 6) {
                summaryPill(
                    text: L(host, .popoverSummaryRunning, store.runningCount),
                    color: .green
                )
                if store.brokenCount > 0 {
                    summaryPill(
                        text: L(host, .popoverSummaryBroken, store.brokenCount),
                        color: .red
                    )
                }
                summaryPill(
                    text: L(host, .popoverSummaryScheduled, store.scheduledCount),
                    color: .blue
                )
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private func summaryPill(text: String, color: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 10.5, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(color == .red ? .red : .secondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(color.opacity(color == .red ? 0.14 : 0.10))
        )
    }

    private var brokenSection: some View {
        let broken = store.brokenJobs
        let displayed = Array(broken.prefix(4))
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                LocalizedText(.popoverBrokenHeader)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.red)
                Spacer()
                Text("\(broken.count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.red)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            VStack(spacing: 2) {
                ForEach(displayed) { job in
                    PopoverBrokenRow(
                        job: job,
                        store: store,
                        onOpen: { openPalette(route: "job:\(job.label)") }
                    )
                }
                if broken.count > displayed.count {
                    PopoverActionStripRow(
                        symbol: "ellipsis.circle",
                        title: L(host, .popoverMoreBroken, broken.count - displayed.count),
                        shortcutText: nil,
                        tint: .red,
                        action: { openPalette(route: nil) }
                    )
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
    }

    private var pinnedSection: some View {
        let pinned = store.pinnedJobs
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                LocalizedText(.popoverPinnedHeader)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !pinned.isEmpty {
                    Text("\(pinned.count)")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            if pinned.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    LocalizedText(.popoverPinnedEmptyTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    LocalizedText(.popoverPinnedEmptySubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            } else {
                VStack(spacing: 2) {
                    ForEach(pinned) { job in
                        PopoverPinnedRow(
                            job: job,
                            store: store,
                            onOpen: { openPalette(route: "job:\(job.label)") }
                        )
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 6)
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 2) {
            PopoverActionStripRow(
                symbol: "magnifyingglass",
                title: L(host, .popoverOpenPalette),
                shortcutText: "⌥Space",
                tint: .primary,
                action: { openPalette(route: nil) }
            )
            PopoverActionStripRow(
                symbol: "plus.circle",
                title: L(host, .popoverNewTask),
                shortcutText: "⌘N",
                tint: .primary,
                action: { openPalette(route: "create") }
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }

    private func openPalette(route: String?) {
        context.dismissPopover()
        context.closePanel()
        host?.openPalettePage(for: .launchdManager, route: route)
    }
}

private struct PopoverBrokenRow: View {
    let job: LaunchdJob
    let store: LaunchdStore
    let onOpen: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.red.opacity(0.14))
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text(job.displayName)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(badgeText)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.red.opacity(0.14))
                    )
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHovered ? Color.red.opacity(0.10) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHoverSafe { isHovered = $0 }
    }

    private var subtitle: String {
        if let firstDiag = job.diagnostics.first {
            return store.diagnosticTitle(for: firstDiag)
        }
        return job.label
    }

    private var badgeText: String {
        if let firstDiag = job.diagnostics.first {
            return firstDiag.code.rawValue
        }
        if let code = job.lastExitCode, code != 0 {
            return "Exit \(code)"
        }
        return "ERR"
    }
}

private struct PopoverPinnedRow: View {
    @Environment(\.pluginHostContext) private var host
    let job: LaunchdJob
    @Bindable var store: LaunchdStore
    let onOpen: () -> Void
    @State private var isHovered = false

    private var isInFlight: Bool {
        store.inFlightJobIDs.contains(job.id)
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    LaunchdStatusIconTile(status: job.status, size: 24)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(job.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if job.domain.isReadOnly {
                                Image(systemName: "lock.shield")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(metaLine)
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isInFlight {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 20, height: 20)
            } else {
                Button {
                    store.kickstartFromPopover(for: job)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(job.domain.isReadOnly ? .tertiary : .secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(isHovered && !job.domain.isReadOnly ? 0.08 : 0.04))
                        )
                }
                .buttonStyle(.plain)
                .disabled(job.domain.isReadOnly)
                .help(L(host, .popoverKickstartHelp))
            }

            Toggle(
                "",
                isOn: Binding(
                    get: { job.loaded },
                    set: { store.toggleLoadFromPopover(for: job, targetLoaded: $0) }
                )
            )
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .disabled(job.domain.isReadOnly || isInFlight)
            .help(L(host, .popoverToggleLoadHelp))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
        )
        .onHoverSafe { isHovered = $0 }
    }

    private var metaLine: String {
        if let pid = job.pid, pid > 0 {
            return "\(store.statusTitle(for: job.status)) · PID \(pid)"
        }
        return "\(store.statusTitle(for: job.status)) · \(store.scheduleSummary(for: job))"
    }
}

private struct PopoverActionStripRow: View {
    let symbol: String
    let title: String
    let shortcutText: String?
    let tint: Color
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(tint == .primary ? .secondary : tint)
                    .frame(width: 18)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(tint)
                Spacer()
                if let shortcutText {
                    LaunchdKeyCap(shortcutText)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.06) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHoverSafe { isHovered = $0 }
    }
}
