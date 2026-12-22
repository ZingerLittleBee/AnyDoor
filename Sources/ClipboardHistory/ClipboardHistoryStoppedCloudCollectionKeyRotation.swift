import CryptoKit
import Foundation
import GRDB

extension ClipboardHistoryModule {
    public func prepareStoppedCloudCollectionKeyRotation() async throws -> ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation {
        guard let services = syncServices else { throw ClipboardSyncServiceError.capabilityUnavailable }
        let state = try stoppedCloudCollectionRotationState()
        guard let waiting = state.rotatableStoppedControl else { throw ClipboardHistoryModuleError.operationUnavailable }
        let generation = syncGeneration
        let store = storeEpoch
        guard try await services.transport.account() == state.account else { throw ClipboardSyncServiceError.accountChanged }
        guard let liveControl = try await observedSyncControl(for: state.account, generation: generation, services: services),
              liveControl.accountID == state.account.identifier,
              liveControl.phase == "stopped",
              liveControl.serverToken != nil,
              ClipboardSyncAccountState.matchesControlIdentity(waiting, liveControl),
              state.retiredEpochs?.contains(liveControl.epoch) != true else {
            throw ClipboardHistoryModuleError.invalidConfirmation
        }
        if let previous = state.control {
            guard previous.keyID == liveControl.keyID, previous.keyCheck == liveControl.keyCheck else {
                throw ClipboardSyncServiceError.corruptData
            }
        }
        let existingKey = try await services.keys.load(account: state.account, keyID: liveControl.keyID)
        if let existingKey {
            guard existingKey.count == 32,
                  ClipboardSyncCodec.check(key: existingKey, account: state.account, keyID: liveControl.keyID) == liveControl.keyCheck else {
                throw ClipboardSyncServiceError.corruptData
            }
            try await clearObservedWaitingControl(for: state.account, generation: generation, store: store)
            throw ClipboardHistoryModuleError.invalidConfirmation
        }
        guard try await services.transport.account() == state.account else { throw ClipboardSyncServiceError.accountChanged }
        let confirmation = ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation(
            account: state.account,
            previousControl: state.control,
            stoppedControl: liveControl
        )
        try await waitForWriteTurn()
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: generation, store: store)
        return confirmation
    }

    public func rotateStoppedCloudCollectionKey(
        _ confirmation: ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation,
        waitForSync: Bool = true
    ) async throws {
        guard let services = syncServices else { throw ClipboardSyncServiceError.capabilityUnavailable }
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: syncGeneration, store: storeEpoch)
        let wasSuspended = syncSuspended
        let generation = await stopSyncTasks()
        let store = storeEpoch
        var rotated = false
        defer {
            if !rotated, generation == syncGeneration, store == storeEpoch {
                syncSuspended = wasSuspended
                if !wasSuspended { scheduleSync() }
            }
        }
        _ = try await writableDatabase()
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: generation, store: store)
        guard try await services.transport.account() == confirmation.account else { throw ClipboardSyncServiceError.accountChanged }
        guard let liveControl = try await observedSyncControl(for: confirmation.account, generation: generation, services: services),
              liveControl == confirmation.stoppedControl,
              liveControl.phase == "stopped",
              liveControl.serverToken != nil else {
            throw ClipboardHistoryModuleError.invalidConfirmation
        }
        let existingKey = try await services.keys.load(account: confirmation.account, keyID: liveControl.keyID)
        if let existingKey {
            guard existingKey.count == 32,
                  ClipboardSyncCodec.check(key: existingKey, account: confirmation.account, keyID: liveControl.keyID) == liveControl.keyCheck else {
                throw ClipboardSyncServiceError.corruptData
            }
            try await clearObservedWaitingControl(for: confirmation.account, generation: generation, store: store)
            throw ClipboardHistoryModuleError.invalidConfirmation
        }
        guard try await services.transport.account() == confirmation.account else { throw ClipboardSyncServiceError.accountChanged }
        try await waitForWriteTurn()
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: generation, store: store)
        let newKeyID = UUID()
        let newEpoch = UUID()
        guard newKeyID != liveControl.keyID, newEpoch != liveControl.epoch else {
            throw ClipboardSyncServiceError.corruptData
        }
        let newKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let persisted = try await services.keys.create(account: confirmation.account, keyID: newKeyID, key: newKey)
        guard persisted == newKey else { throw ClipboardSyncServiceError.corruptData }
        guard let verified = try await services.keys.load(account: confirmation.account, keyID: newKeyID),
              verified == newKey else {
            throw ClipboardSyncServiceError.corruptData
        }
        let newKeyCheck = ClipboardSyncCodec.check(key: newKey, account: confirmation.account, keyID: newKeyID)
        guard try await services.transport.account() == confirmation.account else { throw ClipboardSyncServiceError.accountChanged }
        try await waitForWriteTurn()
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: generation, store: store)
        let activated = try await services.transport.rotateStoppedControl(
            liveControl,
            keyID: newKeyID,
            keyCheck: newKeyCheck,
            epoch: newEpoch,
            for: confirmation.account
        )
        guard activated.accountID == confirmation.account.identifier,
              activated.phase == "active",
              activated.keyID == newKeyID,
              activated.keyCheck == newKeyCheck,
              activated.epoch == newEpoch else {
            throw ClipboardSyncServiceError.corruptData
        }
        try await waitForWriteTurn()
        try admitStoppedCloudCollectionKeyRotation(confirmation, generation: generation, store: store)
        try syncWrite { database in
            var state = try syncAccountState(confirmation.account, in: database)
            try retireLocalSyncCollection(accountID: confirmation.account.identifier, in: database)
            var retiredEpochs = state.retiredEpochs ?? []
            retiredEpochs.insert(liveControl.epoch)
            if let previousEpoch = confirmation.previousControl?.epoch {
                retiredEpochs.insert(previousEpoch)
            }
            state.retiredEpochs = retiredEpochs
            state.control = activated
            state.candidate = nil
            state.cursor = nil
            state.lastCompletedAt = nil
            state.missingControl = nil
            state.observedReplacementControl = nil
            state.observedWaitingControl = nil
            state.verifiedKeyID = activated.keyID
            try saveSyncAccount(state, in: database)
            try database.execute(sql: "DELETE FROM clipboard_sync_resets WHERE account_id = ?", arguments: [confirmation.account.identifier])
            try database.execute(sql: "UPDATE clipboard_sync_reset SET activation_authorized = 0 WHERE id = 1")
            try database.execute(sql: "UPDATE clipboard_sync_recovery SET phase = NULL, retry_not_before = NULL WHERE id = 1")
            try Self.bumpHistoryRevision(in: database)
        }
        rotated = true
        setSyncPhase(.connecting)
        publishMutation()
        do { try await resumeSyncFilePreservations() }
        catch is CancellationError { throw CancellationError() }
        catch let error as DatabaseError { throw error }
        catch {}
        guard generation == syncGeneration, store == storeEpoch, availability == .ready else { return }
        if wasSuspended {
            syncSuspended = true
            publishSyncStatus()
            return
        }
        syncSuspended = false
        if waitForSync {
            await runSync(allowAccountBinding: false, explicitRetry: true)
        } else {
            scheduleImmediateSync(allowAccountBinding: false, explicitRetry: true)
        }
    }

    private func clearObservedWaitingControl(
        for account: ClipboardSyncAccount,
        generation: UInt64,
        store: Int
    ) async throws {
        try await waitForWriteTurn()
        try Task.checkCancellation()
        guard generation == syncGeneration, store == storeEpoch, availability == .ready,
              try currentSyncAccountID() == account.identifier else { return }
        let changed = try syncWrite { database in
            var state = try syncAccountState(account, in: database)
            guard state.observedWaitingControl != nil else { return false }
            state.observedWaitingControl = nil
            try saveSyncAccount(state, in: database)
            return true
        }
        if changed { publishSyncStatus() }
    }

    private func stoppedCloudCollectionRotationState() throws -> ClipboardSyncAccountState {
        try requiredDatabase().read { database in
            let settings = try syncSettings(in: database)
            let recovery = try syncRecovery(in: database)
            let phase = syncPhase == .disabled ? recovery.phase ?? .connecting : syncPhase
            guard phase != .failed(.accountChanged) else {
                throw ClipboardSyncServiceError.accountChanged
            }
            let isWaitingForKey = phase == .waitingForKey || (phase == .connecting && recovery.phase == .waitingForKey)
            guard settings.enabled,
                  isWaitingForKey,
                  let accountID = settings.accountID,
                  try cloudReset(in: database, accountID: accountID)?.status.isPending != true,
                  let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts WHERE id = ?", arguments: [accountID]) else {
                throw ClipboardHistoryModuleError.operationUnavailable
            }
            let state = try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data)
            guard state.account.identifier == accountID, state.rotatableStoppedControl != nil else {
                throw ClipboardHistoryModuleError.operationUnavailable
            }
            return state
        }
    }

    private func admitStoppedCloudCollectionKeyRotation(
        _ confirmation: ClipboardHistoryStoppedCloudCollectionKeyRotationConfirmation,
        generation: UInt64,
        store: Int
    ) throws {
        try Task.checkCancellation()
        guard generation == syncGeneration, store == storeEpoch, availability == .ready else { throw CancellationError() }
        guard try currentSyncAccountID() == confirmation.account.identifier else { throw ClipboardSyncServiceError.accountChanged }
        let current = try stoppedCloudCollectionRotationState()
        guard current.account == confirmation.account,
              current.control == confirmation.previousControl,
              let waiting = current.rotatableStoppedControl,
              ClipboardSyncAccountState.matchesControlIdentity(waiting, confirmation.stoppedControl) else {
            throw ClipboardHistoryModuleError.invalidConfirmation
        }
    }
}
