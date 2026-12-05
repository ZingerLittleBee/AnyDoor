import ClipboardHistory
import Foundation
import Observation

@MainActor
@Observable
final class ClipboardSyncSettingsModel {
    private let module: ClipboardHistoryModule
    @ObservationIgnored private var refreshGeneration = 0
    @ObservationIgnored private var actionGeneration = 0

    private(set) var resetConfirmation: ClipboardHistoryCloudResetConfirmation?
    private(set) var missingCollectionConfirmation: ClipboardHistoryMissingCloudCollectionRecoveryConfirmation?
    private(set) var didRecoverMissingCollection = false
    private(set) var replacedCollectionConfirmation: ClipboardHistoryReplacedCloudCollectionRecoveryConfirmation?
    private(set) var didRecoverReplacedCollection = false

    private(set) var status = ClipboardHistorySyncStatus()
    private(set) var preservedEdits: [ClipboardHistoryPreservedEdit] = []
    private(set) var workingOutputRecoveries: [ClipboardHistoryWorkingOutputRecovery] = []
    private(set) var tags: [ClipboardHistorySyncTag] = []
    private(set) var operationFailed = false
    private(set) var isPerformingAction = false
    private(set) var mergePreview: ClipboardHistorySyncTagMergePreview?

    init(module: ClipboardHistoryModule) {
        self.module = module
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
            resetConfirmation = nil
            mergePreview = nil
            missingCollectionConfirmation = nil
            replacedCollectionConfirmation = nil
        }
        await performAction {
            try await module.setSyncEnabled(enabled, waitForSync: false)
        }
    }

    func selectTag(_ id: String, selected: Bool = true) async {
        guard canSelectTag, tags.contains(where: { $0.id == id }) else {
            return
        }
        await performAction {
            try await module.setSyncTagSelected(id, selected: selected, waitForSync: false)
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

    func confirmReset(_ confirmation: ClipboardHistoryCloudResetConfirmation) async {
        guard !isPerformingAction else { return }
        resetConfirmation = nil
        await performAction { try await module.clearCloudDataAndStopSync(confirmation) }
    }

    func refresh(clearingOperationFailure: Bool = false) async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let currentStatus = await module.syncStatus()
        do {
            let currentTags = try await module.syncTags()
            let currentPreservedEdits = try await module.preservedSyncEdits()
            let currentWorkingOutputRecoveries = try await module.workingOutputRecoveries()
            guard generation == refreshGeneration, !Task.isCancelled else {
                return
            }
            status = currentStatus
            if status.isEnabled {
                didRecoverMissingCollection = false
                didRecoverReplacedCollection = false
            }
            tags = currentTags
            preservedEdits = currentPreservedEdits
            workingOutputRecoveries = currentWorkingOutputRecoveries
            if clearingOperationFailure {
                operationFailed = false
            }
        } catch {
            guard generation == refreshGeneration, !Task.isCancelled else {
                return
            }
            status = currentStatus
            operationFailed = true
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
}
