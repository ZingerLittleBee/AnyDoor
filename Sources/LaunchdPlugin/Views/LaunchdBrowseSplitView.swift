import PluginInterface
import PluginSupport
import SwiftUI

struct LaunchdBrowseSplitView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var store: LaunchdStore
    let pageContext: PluginPalettePageContext
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            LaunchdDivider()
            splitBody
            LaunchdDivider()
            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            isSearchFocused = true
        }
        .onChange(of: store.isActionMenuOpen) { _, open in
            if !open && store.pendingConfirmation == nil {
                isSearchFocused = true
            }
        }
        .onChange(of: store.pendingConfirmation?.id) { _, pendingID in
            if pendingID == nil && !store.isActionMenuOpen {
                isSearchFocused = true
            }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                breadcrumbPill

                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(.secondary)
                    TextField(L(host, .searchPlaceholder), text: $store.searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14))
                        .focused($isSearchFocused)
                    if !store.searchQuery.isEmpty {
                        Button {
                            store.searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                )

                Text(L(host, .resultsCount, store.orderedVisibleJobs.count, store.jobs.count))
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .fixedSize()

                Button {
                    Task { await store.refresh(force: true) }
                } label: {
                    Group {
                        if store.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .help(L(host, .refreshHelp))
            }

            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        let counts = store.chipCounts
                        ForEach(LaunchdStore.FilterChip.allCases) { chip in
                            FilterChipButton(
                                title: store.filterChipTitle(for: chip),
                                count: counts[chip] ?? 0,
                                isActive: store.activeChip == chip,
                                isCritical: chip == .broken && (counts[.broken] ?? 0) > 0,
                                action: { store.activeChip = chip }
                            )
                        }
                    }
                }
                Spacer(minLength: 4)
                LocalizedText(.searchPrefixHint)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var breadcrumbPill: some View {
        HStack(spacing: 4) {
            Button {
                pageContext.popPage()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                    LocalizedText(.breadcrumbRoot)
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text("›")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)

            HStack(spacing: 4) {
                Image(systemName: "gearshape.2")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                LocalizedText(.pageTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
        .fixedSize()
    }

    private var splitBody: some View {
        HStack(spacing: 0) {
            listPane
                .frame(width: 412)
            LaunchdVerticalDivider()
            previewPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var listPane: some View {
        let items = store.browseListItems
        return Group {
            if !store.hasLoadedOnce && store.isLoading {
                VStack(spacing: 10) {
                    Spacer()
                    ProgressView()
                    LocalizedText(.loadingServices)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if items.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    LocalizedText(.emptyListTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                    LocalizedText(.emptyListSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    if !store.searchQuery.isEmpty || store.activeChip != .all {
                        Button {
                            store.clearFilters()
                        } label: {
                            LocalizedText(.clearFilters)
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                    Spacer()
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    let selectedID = store.selectedJob?.id
                    let pinnedSet = Set(store.pinStore.pinnedLabels)
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            Color.clear
                                .frame(height: 0)
                                .id("launchd-list-top")

                            ForEach(items) { item in
                                switch item {
                                case .header(let section, let count):
                                    HStack(spacing: 6) {
                                        LocalizedText(section.titleKey)
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .textCase(.uppercase)
                                            .tracking(0.5)
                                            .foregroundStyle(section == .needsAttention ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                                        Text("\(count)")
                                            .font(.system(size: 10, weight: .semibold))
                                            .monospacedDigit()
                                            .foregroundStyle(section == .needsAttention ? AnyShapeStyle(.red.opacity(0.8)) : AnyShapeStyle(.tertiary))
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.top, 9)
                                    .padding(.bottom, 4)

                                case .job(let job):
                                    BrowseJobRow(
                                        job: job,
                                        store: store,
                                        isSelected: job.id == selectedID,
                                        isPinned: pinnedSet.contains(job.label),
                                        isInFlight: store.inFlightJobIDs.contains(job.id),
                                        onSelect: { store.selectJob(job, immediate: false) },
                                        onInspect: {
                                            store.selectJob(job, immediate: true)
                                            store.openDetail(tab: .plistXML)
                                        }
                                    )
                                    .id(job.id)
                                }
                            }
                        }
                        .padding(.bottom, 8)
                        .launchdOverlayScrollers()
                    }
                    .onChange(of: store.selectedJobID) { _, newID in
                        guard let newID else { return }
                        if newID == store.orderedVisibleJobs.first?.id {
                            proxy.scrollTo("launchd-list-top")
                        } else {
                            proxy.scrollTo(newID)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var previewPane: some View {
        if let job = store.selectedJob {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    previewHeader(for: job)

                    if job.domain.isReadOnly {
                        sipReadOnlyBanner
                    }

                    if !job.diagnostics.isEmpty {
                        VStack(spacing: 8) {
                            ForEach(job.diagnostics) { diagnostic in
                                LaunchdDiagnosticCard(
                                    diagnostic: diagnostic,
                                    job: job,
                                    store: store
                                )
                            }
                        }
                    }

                    metadataGrid(for: job)
                    executableStrip(for: job)
                    recentLogsPreview(for: job)
                    commandStrip(for: job)
                }
                .padding(14)
                .launchdOverlayScrollers()
            }
        } else {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "gearshape.2")
                    .font(.system(size: 28))
                    .foregroundStyle(.tertiary)
                LocalizedText(.emptySelection)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func previewHeader(for job: LaunchdJob) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                LaunchdStatusIconTile(status: job.status, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(job.displayName)
                            .font(.system(size: 15, weight: .semibold))
                            .lineLimit(1)
                        if store.inFlightJobIDs.contains(job.id) {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Spacer(minLength: 4)
                        Button {
                            store.requestAction(.togglePin, for: job)
                        } label: {
                            Image(systemName: store.pinStore.isPinned(job.label) ? "pin.fill" : "pin")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(store.pinStore.isPinned(job.label) ? Color.accentColor : .secondary)
                                .frame(width: 24, height: 24)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.primary.opacity(0.06))
                                )
                        }
                        .buttonStyle(.plain)
                        .help(L(host, store.pinStore.isPinned(job.label) ? .actionUnpin : .actionPin))
                    }
                    Text(job.label)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                }
            }

            HStack(spacing: 6) {
                LaunchdStatusPill(status: job.status, title: store.statusTitle(for: job.status))
                LaunchdPrivilegeBadge(domain: job.domain, title: store.privilegeTitle(for: job.domain))
                Text(job.domainTarget)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                if !job.vendor.isEmpty {
                    Text(job.vendor)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var sipReadOnlyBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                LocalizedText(.previewSipTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                LocalizedText(.previewSipBody)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
    }

    private func metadataGrid(for job: LaunchdJob) -> some View {
        let pidExitValue: String = {
            var parts: [String] = []
            if let pid = job.pid, pid > 0 {
                parts.append(L(host, .previewPidLabel, Int(pid)))
            }
            if let code = job.lastExitCode {
                parts.append(L(host, .previewExitLabel, Int(code)))
            }
            return parts.isEmpty ? "—" : parts.joined(separator: " · ")
        }()

        return LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
            spacing: 8
        ) {
            metaCell(titleKey: .previewMetaSchedule, value: store.scheduleSummary(for: job), monospaced: false)
            metaCell(titleKey: .previewMetaNextRun, value: store.nextRunFormatted(for: job.nextRunAt), monospaced: false)
            metaCell(titleKey: .previewMetaPidExit, value: pidExitValue, monospaced: true)
            metaCell(titleKey: .previewMetaOwnerMode, value: "\(job.fileOwner) · \(job.filePermissions)", monospaced: true)
        }
    }

    private func metaCell(titleKey: L10n.Key, value: String, monospaced: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            LocalizedText(titleKey)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(size: 11.5, weight: .medium, design: .monospaced) : .system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
        )
    }

    private func executableStrip(for job: LaunchdJob) -> some View {
        let commandLine = job.programArguments.isEmpty
            ? "—"
            : job.programArguments.joined(separator: " ")
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                LocalizedText(.previewExecutable)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !job.programArguments.isEmpty {
                    Button {
                        store.copyToClipboard(commandLine)
                    } label: {
                        LocalizedText(.actionCopy)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            Text(commandLine)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.9))
                .textSelection(.enabled)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                )
        }
    }

    private func recentLogsPreview(for job: LaunchdJob) -> some View {
        let previewEntries = Array(store.logEntries.suffix(5))
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                LocalizedText(.previewRecentLogs)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                if store.isLoadingDetail && store.detailJobID == job.id {
                    ProgressView()
                        .controlSize(.mini)
                }
                Spacer()
                Button {
                    store.openDetail(tab: .logs)
                } label: {
                    HStack(spacing: 3) {
                        LocalizedText(.previewFullLogsButton)
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 3) {
                if previewEntries.isEmpty {
                    LocalizedText(.previewNoLogs)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(previewEntries) { entry in
                        Text(entry.text)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(entry.stream == .stderr ? .red : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
        }
    }

    private func commandStrip(for job: LaunchdJob) -> some View {
        let cmd = store.primaryCommand(for: job)
        return VStack(alignment: .leading, spacing: 5) {
            LocalizedText(.previewCommand)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(cmd)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 4)
                Button {
                    store.copyToClipboard(cmd)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                        LocalizedText(.actionCopy)
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
            )
        }
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button {
                store.enterQuickCreate()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    LocalizedText(.footerNewJob)
                        .font(.system(size: 12, weight: .medium))
                    LaunchdKeyCap("⌘N")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
            }
            .buttonStyle(.plain)

            if let job = store.selectedJob {
                Text("\(job.domainTarget)/\(job.label)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            footerButton(
                titleKey: .footerInspectDetail,
                keyText: nil,
                keySymbol: "return",
                enabled: store.selectedJob != nil,
                action: { store.openDetail(tab: .plistXML) }
            )

            footerButton(
                titleKey: .footerRunNow,
                keyText: "⌘R",
                keySymbol: nil,
                enabled: store.selectedJob.map { !$0.domain.isReadOnly } ?? false,
                action: {
                    if let job = store.selectedJob {
                        store.requestAction(.kickstart, for: job)
                    }
                }
            )

            footerButton(
                titleKey: .footerActions,
                keyText: "⌘K",
                keySymbol: nil,
                enabled: store.selectedJob != nil,
                action: { store.toggleActionMenu() }
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func footerButton(
        titleKey: L10n.Key,
        keyText: String?,
        keySymbol: String?,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                LocalizedText(titleKey)
                    .font(.system(size: 12, weight: .medium))
                if let keySymbol {
                    LaunchdKeyCap(symbol: keySymbol)
                } else if let keyText {
                    LaunchdKeyCap(keyText)
                }
            }
            .foregroundStyle(enabled ? .secondary : .tertiary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .opacity(enabled ? 1 : 0.5)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

private struct FilterChipButton: View {
    let title: String
    let count: Int
    let isActive: Bool
    let isCritical: Bool
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isCritical {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 5.5, height: 5.5)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(countColor)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .onHoverSafe { isHovered = $0 }
    }

    private var foregroundColor: Color {
        if isActive {
            return isCritical ? .red : Color.accentColor
        }
        if isCritical {
            return .red
        }
        return isHovered ? .primary : .secondary
    }

    private var countColor: Color {
        if isActive {
            return isCritical ? .red.opacity(0.85) : Color.accentColor.opacity(0.85)
        }
        return isCritical ? .red.opacity(0.8) : .secondary.opacity(0.75)
    }

    private var backgroundColor: Color {
        if isActive {
            return (isCritical ? Color.red : Color.accentColor).opacity(0.15)
        }
        if isHovered {
            return Color.primary.opacity(0.08)
        }
        return Color.primary.opacity(0.045)
    }

    private var borderColor: Color {
        if isActive {
            return (isCritical ? Color.red : Color.accentColor).opacity(0.32)
        }
        return Color.primary.opacity(0.07)
    }
}

private struct BrowseJobRow: View {
    let job: LaunchdJob
    let store: LaunchdStore
    let isSelected: Bool
    let isPinned: Bool
    let isInFlight: Bool
    let onSelect: () -> Void
    let onInspect: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 10) {
            LaunchdStatusIconTile(status: job.status, size: 26, isSelected: isSelected)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(job.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.88))
                        .lineLimit(1)
                    if isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color.accentColor)
                    }
                    if job.domain.isReadOnly {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    } else if job.domain.requiresAdminForLifecycle || job.domain.requiresAdminForPlistWrite {
                        Image(systemName: "key.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.orange.opacity(0.85))
                    }
                    if isInFlight {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                Text(job.label)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            VStack(alignment: .trailing, spacing: 2) {
                LaunchdStatusPill(status: job.status, title: store.statusTitle(for: job.status))
                Text(store.compactMetaTag(for: job))
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(job.lastExitCode.map { $0 != 0 } == true ? .red : .secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
        .onHoverSafe { isHovered = $0 }
        .onTapGesture(count: 2) { onInspect() }
        .onTapGesture(count: 1) { onSelect() }
    }

    private var rowBackground: Color {
        if isSelected { return Color.primary.opacity(0.11) }
        if isHovered { return Color.primary.opacity(0.05) }
        return .clear
    }
}

struct LaunchdDiagnosticCard: View {
    let diagnostic: LaunchdDiagnostic
    let job: LaunchdJob
    let store: LaunchdStore

    private var accent: Color {
        diagnostic.severity == .error ? .red : .orange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: diagnostic.severity == .error ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(accent)
                Text(store.diagnosticTitle(for: diagnostic))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                Spacer(minLength: 4)
                Text(diagnostic.code.rawValue)
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule(style: .continuous)
                            .fill(accent.opacity(0.14))
                    )
            }

            if !diagnostic.detail.isEmpty {
                Text(diagnostic.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let cliFix = diagnostic.cliFix, !cliFix.isEmpty {
                Text(cliFix)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.055))
                    )
            }

            if diagnostic.fix != .none || diagnostic.cliFix != nil {
                HStack(spacing: 8) {
                    if diagnostic.fix != .none && !job.domain.isReadOnly {
                        Button {
                            store.requestAction(.applyFix(diagnostic), for: job)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "wrench.and.screwdriver.fill")
                                    .font(.system(size: 10))
                                LocalizedText(.previewFixNow)
                                    .font(.system(size: 11, weight: .semibold))
                                LaunchdKeyCap("⌘⇧F")
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(accent)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    if let cliFix = diagnostic.cliFix, !cliFix.isEmpty {
                        Button {
                            store.copyToClipboard(cliFix)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.on.doc")
                                    .font(.system(size: 10))
                                LocalizedText(.previewCopyCliFix)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(accent.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(accent.opacity(0.24), lineWidth: 0.75)
        )
    }
}
