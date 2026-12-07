import ClipboardHistory
import Foundation
import LocalAuthentication
import Observation

enum ClipboardSyncOwnerAuthenticationOutcome: Equatable, Sendable {
    case authenticated
    case cancelled
    case failed
}

@MainActor
@Observable
final class ClipboardSyncSettingsModel {
    private let module: ClipboardHistoryModule
    private let authenticateOwner: @Sendable (String) async -> ClipboardSyncOwnerAuthenticationOutcome
    private let copyConcealedString: @MainActor (String) -> Void
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var actionGeneration = 0
    @ObservationIgnored private var recoveryKeyExportGeneration = 0
    @ObservationIgnored private var throttledRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastTransferringRefreshAt: ContinuousClock.Instant?
    private static let transferringRefreshInterval: Duration = .milliseconds(180)

    private(set) var resetConfirmation: ClipboardHistoryCloudResetConfirmation?
    private(set) var missingCollectionConfirmation: ClipboardHistoryMissingCloudCollectionRecoveryConfirmation?
    private(set) var didRecoverMissingCollection = false
    private(set) var replacedCollectionConfirmation: ClipboardHistoryReplacedCloudCollectionRecoveryConfirmation?
    private(set) var didRecoverReplacedCollection = false
    private(set) var stoppedCollectionKeyRotationConfirmation: ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation?
    private(set) var didRotateStoppedCollectionKey = false

    private(set) var exportedRecoveryKey: String?
    private(set) var didCopyExportedRecoveryKey = false
    private(set) var recoveryKeyExportErrorKey: L10n.Key?

    private(set) var isPresentingRecoveryKeyImport = false
    private(set) var recoveryKeyInput = ""
    private(set) var recoveryKeyImportErrorKey: L10n.Key?

    private(set) var status = ClipboardHistorySyncStatus()
    private(set) var preservedEdits: [ClipboardHistoryPreservedEdit] = []
    private(set) var workingOutputRecoveries: [ClipboardHistoryWorkingOutputRecovery] = []
    private(set) var tags: [ClipboardHistorySyncTag] = []
    private(set) var operationFailed = false
    private(set) var isPerformingAction = false
    private(set) var mergePreview: ClipboardHistorySyncTagMergePreview?

    init(
        module: ClipboardHistoryModule,
        authenticateOwner: @escaping @Sendable (String) async -> ClipboardSyncOwnerAuthenticationOutcome = { reason in
            await ClipboardSyncSettingsModel.authenticateDeviceOwner(localizedReason: reason)
        },
        copyConcealedString: @escaping @MainActor (String) -> Void = { value in
            ClipboardSelfWrites.writeConcealed(string: value)
        }
    ) {
        self.module = module
        self.authenticateOwner = authenticateOwner
        self.copyConcealedString = copyConcealedString
    }

    var recoveryHelpURL: URL? {
        guard status.isEnabled else { return nil }
        switch status.phase {
        case .failed(.recoveryRequired) where status.canRecoverMissingCloudCollection || status.canRecoverReplacedCloudCollection:
            return nil
        case .waitingForKey, .keyLocked, .accessDenied, .failed(.corruptData), .failed(.recoveryRequired):
            return URL(string: "https://support.apple.com/guide/security/secure-icloud-keychain-recovery-secdeb202947/web")
        default:
            return nil
        }
    }

    var canSelectTag: Bool {
        status.isEnabled && !isPerformingAction
    }

    var canChangeEnabled: Bool {
        let dormantReset = status.cloudReset?.failure == .failed(.accountChanged)
        return (!isResetPending || dormantReset) && (!isPerformingAction || status.isEnabled)
    }

    func setEnabled(_ enabled: Bool) async {
        guard !enabled || !isPerformingAction else { return }
        if !enabled {
            cancelPendingRefresh()
            resetConfirmation = nil
            mergePreview = nil
            missingCollectionConfirmation = nil
            replacedCollectionConfirmation = nil
            stoppedCollectionKeyRotationConfirmation = nil
            didRotateStoppedCollectionKey = false
            dismissExportedRecoveryKey()
            cancelRecoveryKeyImport()
            recoveryKeyExportErrorKey = nil
        }
        await performAction {
            try await module.setSyncEnabled(enabled, waitForSync: false)
        }
    }

    func selectTag(_ id: String, selected: Bool = true) async {
        guard canSelectTag, tags.contains(where: { $0.id == id }) else {
            return
        }
        await performAction({
            try await module.setSyncTagSelected(id, selected: selected, waitForSync: false)
        }) { _ in
            didRotateStoppedCollectionKey = false
        }
    }

    func prepareMerge(sourceID: String, targetID: String) async {
        guard canSelectTag else { return }
        mergePreview = nil
        await performAction({
            try await module.prepareSyncTagMerge(sourceID: sourceID, targetID: targetID)
        }) { preview in
            mergePreview = preview
        }
    }
    func confirmMerge(_ confirmedPreview: ClipboardHistorySyncTagMergePreview? = nil) async {
        guard let preview = confirmedPreview ?? mergePreview, canSelectTag else { return }
        mergePreview = nil
        await performAction { try await module.mergeSyncTags(preview, waitForSync: false) }
    }
    func cancelMerge() { mergePreview = nil }

    func tagTitle(_ tag: ClipboardHistorySyncTag) -> String {
        ClipboardTagLabel.title(id: tag.id, name: tag.displayName,
            among: tags.map { .init(id: $0.id, displayName: $0.displayName) })
    }

    func retry() async {
        guard !isPerformingAction else { return }
        await performAction {
            await module.retrySync(waitForSync: false)
        }
    }

    var offersRetry: Bool {
        if isResetPending { return operationFailed || status.cloudReset?.failure != nil }
        guard status.isEnabled else { return false }
        if operationFailed { return true }
        switch status.phase {
        case .disabled, .connecting, .transferring, .upToDate: return false
        default: return true
        }
    }

    var missingCollectionHelpKey: L10n.Key {
        status.isEnabled || isResetPending ? .settingsClipboardSyncMissingCollection : .settingsClipboardSyncMissingCollectionOff
    }

    var isResetPending: Bool {
        status.cloudReset?.isPending ?? false
    }

    func prepareReset() async {
        guard !isPerformingAction else { return }
        resetConfirmation = nil
        await performAction({
            try await module.prepareCloudReset()
        }) { confirmation in
            resetConfirmation = confirmation
        }
    }

    func cancelResetConfirmation() { resetConfirmation = nil }

    func prepareMissingCollectionRecovery() async {
        guard !isPerformingAction, status.canRecoverMissingCloudCollection else { return }
        missingCollectionConfirmation = nil
        didRecoverMissingCollection = false
        await performAction({
            try await module.prepareMissingCloudCollectionRecovery()
        }) { confirmation in
            missingCollectionConfirmation = confirmation
        }
    }

    func cancelMissingCollectionRecovery() { missingCollectionConfirmation = nil }

    func confirmMissingCollectionRecovery(_ confirmation: ClipboardHistoryMissingCloudCollectionRecoveryConfirmation) async {
        guard !isPerformingAction else { return }
        missingCollectionConfirmation = nil
        didRecoverMissingCollection = false
        await performAction({
            try await module.recoverMissingCloudCollection(confirmation)
        }) { _ in
            didRecoverMissingCollection = true
        }
    }

    func prepareReplacedCollectionRecovery() async {
        guard !isPerformingAction, status.canRecoverReplacedCloudCollection else { return }
        replacedCollectionConfirmation = nil
        didRecoverReplacedCollection = false
        await performAction({
            try await module.prepareReplacedCloudCollectionRecovery()
        }) { confirmation in
            replacedCollectionConfirmation = confirmation
        }
    }

    func cancelReplacedCollectionRecovery() { replacedCollectionConfirmation = nil }

    func confirmReplacedCollectionRecovery(_ confirmation: ClipboardHistoryReplacedCloudCollectionRecoveryConfirmation) async {
        guard !isPerformingAction else { return }
        replacedCollectionConfirmation = nil
        didRecoverReplacedCollection = false
        await performAction({
            try await module.recoverReplacedCloudCollection(confirmation)
        }) { _ in
            didRecoverReplacedCollection = true
        }
    }

    func prepareStoppedCollectionKeyRotation() async {
        guard !isPerformingAction, status.canRotateStoppedCloudCollectionKey else { return }
        stoppedCollectionKeyRotationConfirmation = nil
        didRotateStoppedCollectionKey = false
        await performAction({
            try await module.prepareStoppedCloudCollectionKeyRotation()
        }) { confirmation in
            stoppedCollectionKeyRotationConfirmation = confirmation
        }
    }

    func cancelStoppedCollectionKeyRotation() {
        stoppedCollectionKeyRotationConfirmation = nil
    }

    func confirmStoppedCollectionKeyRotation(
        _ confirmation: ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation
    ) async {
        guard !isPerformingAction else { return }
        stoppedCollectionKeyRotationConfirmation = nil
        didRotateStoppedCollectionKey = false
        await performAction({
            try await module.rotateStoppedCloudCollectionKey(confirmation, waitForSync: false)
        }) { _ in
            didRotateStoppedCollectionKey = true
            recoveryKeyExportErrorKey = nil
        }
    }

    func requestRecoveryKeyExport(localizedReason: String) async {
        guard !isPerformingAction, status.canExportSyncRecoveryKey else { return }
        actionGeneration += 1
        recoveryKeyExportGeneration += 1
        let generation = actionGeneration
        let exportGeneration = recoveryKeyExportGeneration
        isPerformingAction = true
        operationFailed = false
        recoveryKeyExportErrorKey = nil
        exportedRecoveryKey = nil
        didCopyExportedRecoveryKey = false
        defer {
            if generation == actionGeneration { isPerformingAction = false }
        }
        let outcome = await authenticateOwner(localizedReason)
        guard generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration else {
            return
        }
        switch outcome {
        case .authenticated:
            break
        case .cancelled:
            return
        case .failed:
            recoveryKeyExportErrorKey = .settingsClipboardSyncRecoveryKeyAuthFailed
            return
        }
        do {
            let key = try await module.exportSyncRecoveryKey()
            guard generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration else {
                return
            }
            exportedRecoveryKey = key
            await refresh(clearingOperationFailure: true)
        } catch let error as ClipboardHistorySyncRecoveryKeyError {
            guard generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration else {
                return
            }
            await refresh(clearingOperationFailure: false)
            if generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration {
                recoveryKeyExportErrorKey = error.presentationMessageKey
            }
        } catch {
            guard generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration else {
                return
            }
            await refresh(clearingOperationFailure: false)
            if generation == actionGeneration, exportGeneration == recoveryKeyExportGeneration {
                recoveryKeyExportErrorKey = .settingsClipboardSyncOperationFailed
            }
        }
    }

    func copyExportedRecoveryKey() {
        guard let key = exportedRecoveryKey, !key.isEmpty else { return }
        copyConcealedString(key)
        didCopyExportedRecoveryKey = true
    }

    func dismissExportedRecoveryKey() {
        recoveryKeyExportGeneration += 1
        exportedRecoveryKey = nil
        didCopyExportedRecoveryKey = false
    }

    func beginRecoveryKeyImport() {
        guard !isPerformingAction, status.canImportSyncRecoveryKey else { return }
        recoveryKeyInput = ""
        recoveryKeyImportErrorKey = nil
        isPresentingRecoveryKeyImport = true
    }

    func updateRecoveryKeyInput(_ value: String) {
        recoveryKeyInput = value
        if recoveryKeyImportErrorKey != nil {
            recoveryKeyImportErrorKey = nil
        }
    }

    func cancelRecoveryKeyImport() {
        isPresentingRecoveryKeyImport = false
        recoveryKeyInput = ""
        recoveryKeyImportErrorKey = nil
    }

    func submitRecoveryKeyImport() async {
        guard !isPerformingAction else { return }
        let rawKey = recoveryKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawKey.isEmpty else {
            recoveryKeyImportErrorKey = .settingsClipboardSyncRecoveryKeyErrorInvalidFormat
            return
        }
        actionGeneration += 1
        let generation = actionGeneration
        isPerformingAction = true
        operationFailed = false
        recoveryKeyImportErrorKey = nil
        defer {
            if generation == actionGeneration { isPerformingAction = false }
        }
        do {
            try await module.importSyncRecoveryKey(rawKey, waitForSync: false)
            guard generation == actionGeneration else { return }
            recoveryKeyInput = ""
            isPresentingRecoveryKeyImport = false
            recoveryKeyImportErrorKey = nil
            didRotateStoppedCollectionKey = false
            await refresh(clearingOperationFailure: true)
        } catch let error as ClipboardHistorySyncRecoveryKeyError {
            guard generation == actionGeneration else { return }
            await refresh(clearingOperationFailure: false)
            if generation == actionGeneration {
                recoveryKeyImportErrorKey = error.presentationMessageKey
            }
        } catch {
            guard generation == actionGeneration else { return }
            await refresh(clearingOperationFailure: false)
            if generation == actionGeneration {
                recoveryKeyImportErrorKey = .settingsClipboardSyncOperationFailed
            }
        }
    }

    func confirmReset(_ confirmation: ClipboardHistoryCloudResetConfirmation) async {
        guard !isPerformingAction else { return }
        resetConfirmation = nil
        await performAction { try await module.clearCloudDataAndStopSync(confirmation) }
    }

    func cancelPendingRefresh() {
        throttledRefreshTask?.cancel()
        throttledRefreshTask = nil
    }

    func handleSyncNotification() async {
        guard status.phase == .transferring else {
            await refresh()
            return
        }
        let generationBeforeCheck = refreshGeneration
        let currentStatus = await module.syncStatus()
        guard !Task.isCancelled else { return }
        if refreshGeneration != generationBeforeCheck {
            if status.phase != .transferring || currentStatus.phase != .transferring {
                await refresh()
            } else if let lastRefresh = lastTransferringRefreshAt {
                let elapsed = lastRefresh.duration(to: .now)
                if elapsed < Self.transferringRefreshInterval {
                    scheduleThrottledRefresh(after: Self.transferringRefreshInterval - elapsed)
                } else {
                    await refresh()
                }
            } else {
                await refresh()
            }
            return
        }
        let phaseChanged = currentStatus.phase != status.phase
            || currentStatus.isEnabled != status.isEnabled
            || currentStatus.cloudReset != status.cloudReset
        if phaseChanged {
            await refresh(clearingOperationFailure: false, prefetchedStatus: currentStatus)
            return
        }
        if let lastRefresh = lastTransferringRefreshAt {
            let elapsed = lastRefresh.duration(to: .now)
            if elapsed < Self.transferringRefreshInterval {
                scheduleThrottledRefresh(after: Self.transferringRefreshInterval - elapsed)
                return
            }
        }
        await refresh(clearingOperationFailure: false, prefetchedStatus: currentStatus)
    }

    func handleHistoryMutationNotification() async {
        if status.phase == .transferring, let lastRefresh = lastTransferringRefreshAt {
            let elapsed = lastRefresh.duration(to: .now)
            if elapsed < Self.transferringRefreshInterval {
                scheduleThrottledRefresh(after: Self.transferringRefreshInterval - elapsed)
                return
            }
        }
        await refresh()
    }

    func refresh(clearingOperationFailure: Bool = false) async {
        await refresh(clearingOperationFailure: clearingOperationFailure, prefetchedStatus: nil)
    }

    private func refresh(
        clearingOperationFailure: Bool,
        prefetchedStatus: ClipboardHistorySyncStatus?
    ) async {
        cancelPendingRefresh()
        refreshGeneration += 1
        let generation = refreshGeneration
        let currentStatus: ClipboardHistorySyncStatus
        if let prefetchedStatus {
            currentStatus = prefetchedStatus
        } else {
            currentStatus = await module.syncStatus()
        }
        guard generation == refreshGeneration, !Task.isCancelled else {
            return
        }
        lastTransferringRefreshAt = currentStatus.phase == .transferring ? .now : nil
        do {
            let currentTags = try await module.syncTags()
            let currentPreservedEdits = try await module.preservedSyncEdits()
            let currentWorkingOutputRecoveries = try await module.workingOutputRecoveries()
            guard generation == refreshGeneration, !Task.isCancelled else {
                return
            }
            if status != currentStatus {
                status = currentStatus
            }
            if status.isEnabled {
                if didRecoverMissingCollection { didRecoverMissingCollection = false }
                if didRecoverReplacedCollection { didRecoverReplacedCollection = false }
            } else {
                if didRotateStoppedCollectionKey { didRotateStoppedCollectionKey = false }
            }
            if !status.canExportSyncRecoveryKey {
                if exportedRecoveryKey != nil { exportedRecoveryKey = nil }
                if didCopyExportedRecoveryKey { didCopyExportedRecoveryKey = false }
                if !isPerformingAction, recoveryKeyExportErrorKey != nil {
                    recoveryKeyExportErrorKey = nil
                }
            }
            let isTransientlySyncing = status.isEnabled && (status.phase == .connecting || status.phase == .transferring)
            if !status.canImportSyncRecoveryKey && !isPerformingAction && !isTransientlySyncing && isPresentingRecoveryKeyImport {
                cancelRecoveryKeyImport()
            }
            if !status.canRotateStoppedCloudCollectionKey && !isPerformingAction && !isTransientlySyncing {
                if stoppedCollectionKeyRotationConfirmation != nil {
                    stoppedCollectionKeyRotationConfirmation = nil
                }
            }
            if tags != currentTags {
                tags = currentTags
            }
            if preservedEdits != currentPreservedEdits {
                preservedEdits = currentPreservedEdits
            }
            if workingOutputRecoveries != currentWorkingOutputRecoveries {
                workingOutputRecoveries = currentWorkingOutputRecoveries
            }
            if clearingOperationFailure, operationFailed {
                operationFailed = false
            }
        } catch {
            guard generation == refreshGeneration, !Task.isCancelled else {
                return
            }
            if status != currentStatus {
                status = currentStatus
            }
            if !operationFailed {
                operationFailed = true
            }
        }
    }

    private func scheduleThrottledRefresh(after delay: Duration) {
        guard throttledRefreshTask == nil else { return }
        throttledRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self else { return }
            self.throttledRefreshTask = nil
            await self.refresh()
        }
    }

    func dismissPreservedEdits() async {
        guard !isPerformingAction else { return }
        let ids = preservedEdits.map(\.id)
        await performAction { try await module.dismissPreservedSyncEdits(ids) }
    }

    func keepWorkingOutput(_ id: UUID) async {
        guard !isPerformingAction else { return }
        await performAction { try await module.keepWorkingOutput(id) }
    }

    private func performAction(_ action: () async throws -> Void) async {
        await performAction(action) { _ in }
    }

    private func performAction<Result>(
        _ action: () async throws -> Result,
        commit: (Result) -> Void
    ) async {
        actionGeneration += 1
        let generation = actionGeneration
        isPerformingAction = true
        operationFailed = false
        recoveryKeyExportErrorKey = nil
        defer {
            if generation == actionGeneration { isPerformingAction = false }
        }
        do {
            let result = try await action()
            guard generation == actionGeneration else { return }
            commit(result)
            await refresh(clearingOperationFailure: true)
        } catch {
            guard generation == actionGeneration else { return }
            await refresh(clearingOperationFailure: false)
            if generation == actionGeneration { operationFailed = true }
        }
    }

    private nonisolated static func authenticateDeviceOwner(
        localizedReason: String
    ) async -> ClipboardSyncOwnerAuthenticationOutcome {
        await withCheckedContinuation { continuation in
            let context = LAContext()
            var policyError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
                continuation.resume(returning: .failed)
                return
            }
            context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: localizedReason
            ) { succeeded, error in
                if succeeded {
                    continuation.resume(returning: .authenticated)
                    return
                }
                if let laError = error as? LAError {
                    switch laError.code {
                    case .userCancel, .systemCancel, .appCancel:
                        continuation.resume(returning: .cancelled)
                    default:
                        continuation.resume(returning: .failed)
                    }
                    return
                }
                if let nsError = error as NSError?,
                   nsError.domain == LAErrorDomain,
                   let code = LAError.Code(rawValue: nsError.code),
                   code == .userCancel || code == .systemCancel || code == .appCancel
                {
                    continuation.resume(returning: .cancelled)
                    return
                }
                continuation.resume(returning: .failed)
            }
        }
    }
}
