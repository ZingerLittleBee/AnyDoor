import AppKit
import ClipboardHistory
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ClipboardSettingsView: View {
    @State private var model: ClipboardHistorySettingsModel
    private let module: ClipboardHistoryModule
    let presentation: SettingsPresentation
    @State private var installedApps: [InstalledApp] = []
    @State private var showsResetConfirmation = false
    @State private var isExportingLegacyTags = false
    @State private var legacyTagExportSucceeded = false
    @State private var legacyTagExportFailed = false
    /// The entry count the discard confirmation shows, and confirms.
    @State private var discardConfirmationCount: Int?

    init(
        module: ClipboardHistoryModule,
        lifecycle: ClipboardHistoryLifecycle,
        presentation: SettingsPresentation
    ) {
        self.module = module
        self.presentation = presentation
        _model = State(
            initialValue: ClipboardHistorySettingsModel(
                module: module,
                lifecycle: lifecycle,
                presentation: presentation
            )
        )
    }

    var body: some View {
        Form {
            lifecycleSection

            Section {
                Toggle(
                    isOn: Binding(
                        get: { model.monitoringEnabled },
                        set: { enabled in
                            Task {
                                await model.setMonitoringEnabled(enabled)
                            }
                        }
                    )
                ) {
                    LocalizedText(.settingsClipboardMonitoring)
                }
                Toggle(
                    isOn: Binding(
                        get: { model.copyOnly },
                        set: { model.setCopyOnly($0) }
                    )
                ) {
                    LocalizedText(.settingsClipboardCopyOnly)
                }
                Picker(
                    selection: Binding(
                        get: { model.retention },
                        set: { period in
                            Task {
                                await model.prepareRetentionChange(to: period)
                            }
                        }
                    )
                ) {
                    ForEach(
                        ClipboardHistoryRetentionPeriod.allCases,
                        id: \.rawValue
                    ) { period in
                        LocalizedText(titleKey(for: period))
                            .tag(period)
                    }
                } label: {
                    LocalizedText(.settingsClipboardRetention)
                }
                .pickerStyle(.menu)

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(
                        isOn: Binding(
                            get: {
                                model.automaticImageTextIndexingEnabled
                            },
                            set: { enabled in
                                Task {
                                    await model
                                        .setAutomaticImageTextIndexingEnabled(
                                            enabled
                                        )
                                }
                            }
                        )
                    ) {
                        LocalizedText(
                            .settingsClipboardAutomaticIndexing
                        )
                    }
                    LocalizedText(
                        .settingsClipboardAutomaticIndexingTip
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Toggle(
                        isOn: Binding(
                            get: { model.ignoresUniversalClipboard },
                            set: { ignored in
                                Task {
                                    await model.setIgnoresUniversalClipboard(
                                        ignored
                                    )
                                }
                            }
                        )
                    ) {
                        LocalizedText(.settingsClipboardIgnoreUniversal)
                    }
                    LocalizedText(
                        .settingsClipboardIgnoreUniversalTip
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                clipboardExcludedAppsEditor
            } header: {
                LocalizedText(.settingsClipboard)
            }
            .disabled(!storeIsReady)

            ClipboardSyncSettingsView(module: module, isStoreReady: storeIsReady)

            Section {
                LabeledContent {
                    Text(
                        ByteCountFormatter.string(
                            fromByteCount: Int64(model.storageBytes),
                            countStyle: .file
                        )
                    )
                    .monospacedDigit()
                } label: {
                    LocalizedText(.settingsClipboardStorageUsage)
                }

                Button(role: .destructive) {
                    Task { await model.beginClearHistory() }
                } label: {
                    Label {
                        LocalizedText(.settingsGeneralHistoryClear)
                    } icon: {
                        Image(systemName: "trash")
                    }
                }
            } header: {
                LocalizedText(.settingsGeneralHistory)
            }
            .disabled(!storeIsReady)

            if model.operationFailed {
                Section {
                    LocalizedText(.settingsClipboardOperationFailed)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .overlayScrollers()
        .task(id: presentation.showGeneration) {
            await model.refreshForSettingsPresentation()
        }
        .task {
            installedApps = await Task.detached {
                InstalledAppsScanner.scan()
            }.value
        }
        .task {
            let mutations = NotificationCenter.default.notifications(
                named: .clipboardHistoryV2DidMutate
            )
            for await _ in mutations {
                await model.refreshStorageUsage()
            }
        }
        .sheet(
            isPresented: Binding(
                get: { model.retentionConfirmation != nil },
                set: { if !$0 { model.cancelRetentionChange() } }
            )
        ) {
            retentionConfirmationSheet
        }
        .sheet(
            isPresented: Binding(
                get: { model.clearConfirmation != nil },
                set: { if !$0 { model.cancelClearHistory() } }
            )
        ) {
            clearConfirmationSheet
        }
        .alert(
            L(.settingsClipboardResetTitle),
            isPresented: $showsResetConfirmation
        ) {
            Button(L(.settingsPanelCancel), role: .cancel) {}
            Button(L(.settingsClipboardReset), role: .destructive) {
                model.resetStoreConfirmed()
            }
        } message: {
            LocalizedText(.settingsClipboardResetMessage)
        }
        .alert(
            L(.settingsClipboardDiscardAndMigrateTitle),
            isPresented: Binding(
                get: { discardConfirmationCount != nil },
                set: { if !$0 { discardConfirmationCount = nil } }
            ),
            presenting: discardConfirmationCount
        ) { entryCount in
            Button(L(.settingsPanelCancel), role: .cancel) {}
            Button(
                L(.settingsClipboardDiscardAndMigrateConfirm),
                role: .destructive
            ) {
                model.discardBlockingEntriesConfirmed(entryCount: entryCount)
            }
        } message: { entryCount in
            Text(L(.settingsClipboardDiscardAndMigrateMessage, entryCount))
        }
    }

    @ViewBuilder
    private var lifecycleSection: some View {
        switch model.lifecycle.state {
        case .preparing, .migrating:
            Section {
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    LocalizedText(.settingsClipboardMigrating)
                }
            }
        case .migrationFailed, .migrationBlocked, .storeUnavailable,
            .resetFailed, .paused:
            if let recovery = ClipboardLifecycleRecovery(
                state: model.lifecycle.state
            ) {
                recoverySection(recovery)
            }
        case .ready:
            if model.lifecycle.legacyTagRecoveryFormat != nil {
                Section {
                    LocalizedText(.settingsClipboardLegacyTagsPreserved)
                        .foregroundStyle(.secondary)
                    Button(L(.settingsClipboardLegacyTagsExport)) {
                        Task { await exportLegacyTagRecovery() }
                    }
                    .disabled(isExportingLegacyTags)
                    if legacyTagExportFailed {
                        LocalizedText(.settingsClipboardOperationFailed)
                            .foregroundStyle(.red)
                    } else if legacyTagExportSucceeded {
                        LocalizedText(.settingsClipboardLegacyTagsExported)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func exportLegacyTagRecovery() async {
        guard let format = model.lifecycle.legacyTagRecoveryFormat else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = format == .json ? [.json] : [.propertyList]
        panel.nameFieldStringValue = format == .json ? "AnyDoor-Legacy-Tags.json" : "AnyDoor-Legacy-Tags.plist"
        panel.message = L(.settingsClipboardLegacyTagsExportMessage)
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        isExportingLegacyTags = true
        legacyTagExportFailed = false
        legacyTagExportSucceeded = false
        defer { isExportingLegacyTags = false }
        do {
            try await model.lifecycle.exportLegacyTagRecovery(to: destination)
            legacyTagExportSucceeded = true
        } catch {
            legacyTagExportFailed = true
        }
    }

    private func recoverySection(
        _ recovery: ClipboardLifecycleRecovery
    ) -> some View {
        Section {
            LocalizedText(recovery.message)
                .foregroundStyle(.secondary)
            HStack {
                Button(L(.commandPaletteRetry)) {
                    model.retryLifecycle()
                }
                if recovery.includesReset {
                    Button(
                        L(.settingsClipboardReset),
                        role: .destructive
                    ) {
                        showsResetConfirmation = true
                    }
                }
                if let entryCount = recovery.discardableEntryCount {
                    Button(
                        L(.settingsClipboardDiscardAndMigrate),
                        role: .destructive
                    ) {
                        discardConfirmationCount = entryCount
                    }
                }
            }
        }
    }

    private var retentionConfirmationSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let confirmation = model.retentionConfirmation {
                Text(
                    L(
                        .settingsClipboardRetentionAffected,
                        confirmation.preview.affectedCount
                    )
                )
            }
            HStack {
                Spacer()
                Button(L(.settingsPanelCancel)) {
                    model.cancelRetentionChange()
                }
                .keyboardShortcut(.cancelAction)
                Button(L(.clipboardActionDelete), role: .destructive) {
                    Task { await model.confirmRetentionChange() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private var clearConfirmationSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let confirmation = model.clearConfirmation {
                Text(
                    L(
                        .settingsClipboardClearAffected,
                        confirmation.preview.affectedCount
                    )
                )
                if confirmation.preview.sharedAffectedCount > 0 {
                    Text(L(.settingsClipboardClearShared, confirmation.preview.sharedAffectedCount))
                        .foregroundStyle(.secondary)
                }
            }
            Toggle(
                isOn: Binding(
                    get: { model.clearIncludesProtected },
                    set: { included in
                        Task {
                            await model.setClearIncludesProtected(included)
                        }
                    }
                )
            ) {
                LocalizedText(.settingsClipboardClearProtected)
            }
            HStack {
                Spacer()
                Button(L(.settingsPanelCancel)) {
                    model.cancelClearHistory()
                }
                .keyboardShortcut(.cancelAction)
                Button(
                    L(.settingsGeneralHistoryClear),
                    role: .destructive
                ) {
                    Task { await model.confirmClearHistory() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var storeIsReady: Bool {
        model.lifecycle.state == .ready
    }

    private func titleKey(
        for period: ClipboardHistoryRetentionPeriod
    ) -> L10n.Key {
        switch period {
        case .oneDay: .settingsClipboardRetention1
        case .sevenDays: .settingsClipboardRetention7
        case .thirtyDays: .settingsClipboardRetention30
        case .ninetyDays: .settingsClipboardRetention90
        case .oneHundredEightyDays: .settingsClipboardRetention180
        case .threeHundredSixtyFiveDays: .settingsClipboardRetention365
        case .unlimited: .settingsClipboardRetentionUnlimited
        }
    }

    private var clipboardExcludedApps: [ClipboardExcludedSourceApp] {
        let appsByBundleID = Dictionary(
            uniqueKeysWithValues: installedApps.map {
                ($0.bundleID, $0)
            }
        )
        return model.excludedBundleIDs.map { bundleID in
            if let app = appsByBundleID[bundleID] {
                return ClipboardExcludedSourceApp(
                    bundleID: bundleID,
                    displayName: displayName(for: app),
                    path: app.path
                )
            }
            return ClipboardExcludedSourceApp(
                bundleID: bundleID,
                displayName: bundleID,
                path: nil
            )
        }
    }

    private func displayName(for app: InstalledApp) -> String {
        let name = app.displayName.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard name.isEmpty else { return name }
        let fileName = URL(fileURLWithPath: app.path)
            .deletingPathExtension()
            .lastPathComponent
        return fileName.isEmpty ? app.bundleID : fileName
    }

    private var clipboardExcludedAppsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label {
                    LocalizedText(.settingsClipboardExcludedApps)
                } icon: {
                    Image(systemName: "hand.raised.slash")
                }
                Spacer()
                Button {
                    showClipboardExcludedAppPicker()
                } label: {
                    Label {
                        LocalizedText(
                            .settingsClipboardExcludedAppsAdd
                        )
                    } icon: {
                        Image(systemName: "plus")
                    }
                }
            }

            LocalizedText(.settingsClipboardExcludedAppsHelp)
                .font(.caption)
                .foregroundStyle(.secondary)

            if clipboardExcludedApps.isEmpty {
                LocalizedText(.settingsClipboardExcludedAppsEmpty)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 0) {
                    ForEach(clipboardExcludedApps) { app in
                        AppListRow(
                            displayName: app.displayName,
                            bundleID: app.bundleID,
                            path: app.path,
                            removeLabel: L(.settingsClipboardExcludedAppsRemove)
                        ) {
                            Task {
                                await model.removeExcludedBundleID(
                                    app.bundleID
                                )
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func showClipboardExcludedAppPicker() {
        let apps = InstalledAppsScanner.scan()
        installedApps = apps
        SpotlightAppPickerWindowController.shared.show(
            apps: apps,
            excluded: Set(model.excludedBundleIDs)
        ) { app in
            Task {
                await model.addExcludedBundleID(app.bundleID)
            }
        }
    }
}

private struct ClipboardExcludedSourceApp: Identifiable {
    let bundleID: String
    let displayName: String
    let path: String?

    var id: String { bundleID }
}
