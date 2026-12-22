import PluginInterface
import PluginSupport
import SwiftUI

struct LaunchdDetailView: View {
    @Environment(\.pluginHostContext) private var host
    @Bindable var store: LaunchdStore
    let activeTab: LaunchdStore.DetailTab

    var body: some View {
        VStack(spacing: 0) {
            headerSection
            LaunchdDivider()
            tabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var headerSection: some View {
        if let job = store.selectedJob {
            VStack(spacing: 9) {
                HStack(spacing: 10) {
                    Button {
                        store.returnToBrowse()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            LocalizedText(.detailBackToList)
                                .font(.system(size: 12, weight: .medium))
                            LaunchdKeyCap("Esc")
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(job.displayName)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                            LaunchdStatusPill(status: job.status, title: store.statusTitle(for: job.status))
                            LaunchdPrivilegeBadge(domain: job.domain, title: store.privilegeTitle(for: job.domain))
                        }
                        Text(job.plistPath)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: 6)

                    Button {
                        store.copyToClipboard(LaunchdCommandBuilder.command(for: .print, job: job))
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "terminal")
                                .font(.system(size: 10.5))
                            LocalizedText(.detailCopyPrint)
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)

                    Button {
                        store.requestAction(.kickstart, for: job)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 10))
                            LocalizedText(.footerRunNow)
                                .font(.system(size: 11.5, weight: .medium))
                            LaunchdKeyCap("⌘R")
                        }
                        .foregroundStyle(job.domain.isReadOnly ? .tertiary : .primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(job.domain.isReadOnly)

                    Button {
                        store.toggleActionMenu()
                    } label: {
                        HStack(spacing: 4) {
                            LocalizedText(.footerActions)
                                .font(.system(size: 11.5, weight: .medium))
                            LaunchdKeyCap("⌘K")
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 6) {
                    detailTabButton(tab: .plistXML, titleKey: .detailTabPlist, shortcut: "⌘1", symbol: "chevron.left.forwardslash.chevron.right")
                    detailTabButton(tab: .logs, titleKey: .detailTabLogs, shortcut: "⌘2", symbol: "doc.text.magnifyingglass")
                    detailTabButton(tab: .envAndDiagnostics, titleKey: .detailTabEnvDiagnostics, shortcut: "⌘3", symbol: "stethoscope")
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func detailTabButton(
        tab: LaunchdStore.DetailTab,
        titleKey: L10n.Key,
        shortcut: String,
        symbol: String
    ) -> some View {
        let isActive = activeTab == tab
        return Button {
            store.switchDetailTab(tab)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                LocalizedText(titleKey)
                    .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                LaunchdKeyCap(shortcut, lit: isActive)
            }
            .foregroundStyle(isActive ? Color.accentColor : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.045))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isActive ? Color.accentColor.opacity(0.3) : Color.primary.opacity(0.06), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var tabContent: some View {
        if let job = store.selectedJob {
            switch activeTab {
            case .plistXML:
                plistXMLTab(for: job)
            case .logs:
                logsTab(for: job)
            case .envAndDiagnostics:
                envAndDiagnosticsTab(for: job)
            }
        }
    }

    private func plistXMLTab(for job: LaunchdJob) -> some View {
        let canSave = !job.domain.isReadOnly && store.isPlistDirty && (store.lintResult?.isValid ?? true) && !store.isValidatingXML
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                lintBadge

                if job.domain.isReadOnly {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10))
                        LocalizedText(.detailReadOnlyHint)
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    store.copyToClipboard(store.editablePlistXML)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5))
                        LocalizedText(.detailCopyXml)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)

                if !job.domain.isReadOnly && store.isPlistDirty {
                    Button {
                        store.revertEditablePlistXML()
                    } label: {
                        LocalizedText(.detailRevert)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                            )
                    }
                    .buttonStyle(.plain)
                }

                if !job.domain.isReadOnly {
                    Button {
                        store.applyEditedPlistXML()
                    } label: {
                        HStack(spacing: 5) {
                            LocalizedText(.detailApplyReload)
                                .font(.system(size: 11.5, weight: .semibold))
                            LaunchdKeyCap("⌘S", lit: canSave)
                        }
                        .foregroundStyle(canSave ? .white : .secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(canSave ? Color.accentColor : Color.primary.opacity(0.07))
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSave)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            if let lint = store.lintResult, !lint.isValid, !lint.errors.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lint.errors, id: \.self) { err in
                        Text(err)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.red.opacity(0.09))
            }

            LaunchdDivider()

            PlainTextEditor(
                text: Binding(
                    get: { store.editablePlistXML },
                    set: { store.updateEditablePlistXML($0) }
                ),
                isEditable: !job.domain.isReadOnly
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var lintBadge: some View {
        if store.isValidatingXML {
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                LocalizedText(.detailLintValidating)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        } else if let lint = store.lintResult {
            HStack(spacing: 5) {
                Image(systemName: lint.isValid ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(lint.isValid ? .green : .red)
                LocalizedText(lint.isValid ? .detailLintValid : .detailLintInvalid)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(lint.isValid ? .green : .red)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill((lint.isValid ? Color.green : Color.red).opacity(0.13)))
        } else {
            HStack(spacing: 5) {
                Image(systemName: "doc.plaintext")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text("plutil -lint")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(Capsule().fill(Color.primary.opacity(0.06)))
        }
    }

    private func logsTab(for job: LaunchdJob) -> some View {
        let entries = store.filteredLogEntries
        let logsCmd = store.logsCommand(for: job)
        let hasFileLogs = job.stdoutPath != nil || job.stderrPath != nil

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    streamFilterChip(.all, titleKey: .detailLogsAll)
                    streamFilterChip(.stdout, titleKey: .detailLogsStdout)
                    streamFilterChip(.stderr, titleKey: .detailLogsStderr)
                }
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )

                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField(L(host, .detailLogsFilterPlaceholder), text: $store.logSearchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                    if !store.logSearchQuery.isEmpty {
                        Button {
                            store.logSearchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(0.055))
                )

                Button {
                    store.toggleLiveLogStreaming()
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(store.isLiveStreamingLogs ? Color.green : Color.secondary.opacity(0.5))
                            .frame(width: 6.5, height: 6.5)
                        LocalizedText(store.isLiveStreamingLogs ? .detailLogsStreaming : .detailLogsLiveStream)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(store.isLiveStreamingLogs ? .green : .secondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(store.isLiveStreamingLogs ? Color.green.opacity(0.14) : Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!hasFileLogs)
                .opacity(hasFileLogs ? 1 : 0.45)

                Button {
                    let combined = entries.map(\.text).joined(separator: "\n")
                    store.copyToClipboard(combined)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5))
                        LocalizedText(.detailLogsCopy)
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .buttonStyle(.plain)
                .disabled(entries.isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(logsCmd)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer()
                Button {
                    store.copyToClipboard(logsCmd)
                } label: {
                    LocalizedText(.actionCopy)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.035))

            LaunchdDivider()

            if entries.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    LocalizedText(.detailLogsEmpty)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(entries) { entry in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(entry.stream == .stderr ? "ERR" : "OUT")
                                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(entry.stream == .stderr ? .red : .secondary)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(
                                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                                .fill(entry.stream == .stderr ? Color.red.opacity(0.14) : Color.primary.opacity(0.06))
                                        )
                                    Text(entry.text)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(entry.stream == .stderr ? .red : .primary.opacity(0.9))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 2)
                                .id(entry.id)
                            }
                        }
                        .padding(.vertical, 8)
                        .launchdOverlayScrollers()
                    }
                    .onChange(of: entries.count) { _, _ in
                        if store.isLiveStreamingLogs, let lastID = entries.last?.id {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    private func streamFilterChip(_ filter: LaunchdStore.LogStreamFilter, titleKey: L10n.Key) -> some View {
        let isActive = store.logStreamFilter == filter
        return Button {
            store.logStreamFilter = filter
        } label: {
            LocalizedText(titleKey)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .foregroundStyle(isActive ? .primary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActive ? Color.primary.opacity(0.11) : Color.clear)
                )
        }
        .buttonStyle(.plain)
    }

    private func envAndDiagnosticsTab(for job: LaunchdJob) -> some View {
        let snapshot = store.detailSnapshot
        var mergedEnv = job.environmentVariables
        if let runtimeEnv = snapshot?.runtimeEnvironment {
            for (k, v) in runtimeEnv where mergedEnv[k] == nil {
                mergedEnv[k] = v
            }
        }
        let sortedEnv = mergedEnv.sorted { $0.key < $1.key }

        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if job.diagnostics.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 18))
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            LocalizedText(.diagnosticHealthyTitle)
                                .font(.system(size: 12.5, weight: .semibold))
                            LocalizedText(.diagnosticHealthyBody)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(11)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.green.opacity(0.09))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.green.opacity(0.24), lineWidth: 0.75)
                    )
                } else {
                    VStack(spacing: 8) {
                        ForEach(job.diagnostics) { diagnostic in
                            LaunchdDiagnosticCard(diagnostic: diagnostic, job: job, store: store)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    LocalizedText(.detailRuntimeMetadata)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)

                    VStack(spacing: 0) {
                        kvRow(.detailMetaLabel, value: job.label)
                        LaunchdDivider()
                        kvRow(.detailMetaDomainTarget, value: "\(job.domainTarget) (\(store.domainTitle(for: job.domain)))")
                        LaunchdDivider()
                        kvRow(.detailMetaPlistPath, value: job.plistPath)
                        LaunchdDivider()
                        kvRow(.detailMetaOwnerPerms, value: "\(job.fileOwner) · \(job.filePermissions)")
                        LaunchdDivider()
                        kvRow(.detailMetaRuntimeState, value: snapshot?.runtimeState ?? store.statusTitle(for: job.status))
                        LaunchdDivider()
                        kvRow(.detailMetaBlameReason, value: snapshot?.blameReason ?? "—")
                        LaunchdDivider()
                        kvRow(.detailMetaSpawnCount, value: snapshot?.spawnCount.map(String.init) ?? "—")
                        LaunchdDivider()
                        kvRow(.detailMetaWorkingDir, value: job.workingDirectory ?? "—")
                        LaunchdDivider()
                        kvRow(.detailMetaProgramArgs, value: job.programArguments.isEmpty ? "—" : job.programArguments.joined(separator: " "))
                        LaunchdDivider()
                        kvRow(.detailMetaStdoutPath, value: job.stdoutPath ?? "—")
                        LaunchdDivider()
                        kvRow(.detailMetaStderrPath, value: job.stderrPath ?? "—")
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        LocalizedText(.detailEnvVariables)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)
                        Text("\(sortedEnv.count)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }

                    if sortedEnv.isEmpty {
                        LocalizedText(.detailEnvEmpty)
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.04))
                            )
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(sortedEnv.enumerated()), id: \.element.key) { idx, pair in
                                if idx > 0 { LaunchdDivider() }
                                HStack(alignment: .top, spacing: 12) {
                                    Text(pair.key)
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .frame(width: 190, alignment: .leading)
                                        .textSelection(.enabled)
                                    Text(pair.value)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                        )
                    }
                }
            }
            .padding(14)
            .launchdOverlayScrollers()
        }
    }

    private func kvRow(_ key: L10n.Key, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            LocalizedText(key)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 150, alignment: .leading)
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.92))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}
