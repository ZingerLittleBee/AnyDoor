import CryptoKit
import Foundation
import GRDB

private enum ClipboardSyncOpenedRecord: Sendable {
    case opened(Int, ClipboardSyncRemoteRecord, ClipboardSyncContent)
    case recordUnavailable(Int, ClipboardSyncRemoteRecord)
    case corruptData(Int, ClipboardSyncRemoteRecord)

    var order: Int {
        switch self {
        case .opened(let order, _, _): order
        case .recordUnavailable(let order, _): order
        case .corruptData(let order, _): order
        }
    }
}

extension ClipboardHistoryModule {
    public func syncStatus() -> ClipboardHistorySyncStatus {
        guard let database, availability == .ready else { return ClipboardHistorySyncStatus() }
        do {
            return try database.read { database in
                let settings = try syncSettings(in: database)
                let recovery = try syncRecovery(in: database)
                var reset = try cloudReset(in: database)?.status
                if let current = reset, current.isPending, syncPhase == .failed(.localStorage) {
                    reset = .init(stage: current.stage, deletedRecordCount: current.deletedRecordCount, failure: syncPhase)
                }
                let phase = syncPhase == .disabled ? recovery.phase ?? .connecting : syncPhase
                let accountID = settings.accountID ?? ""
                let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts WHERE id = ?", arguments: [accountID])
                let state = try data.map { try JSONDecoder().decode(ClipboardSyncAccountState.self, from: $0) }
                let hasPendingReset = reset?.isPending == true
                let canRecoverMissing = state?.control != nil && state?.missingControl == true
                let canRecoverReplaced = state?.recoverableReplacementControl != nil
                let accountChanged = phase == .failed(.accountChanged)
                guard settings.enabled else {
                    let canExport = !hasPendingReset && !accountChanged && state?.hasVerifiedActiveKey == true
                    return ClipboardHistorySyncStatus(
                        phase: accountChanged ? phase : .disabled,
                        cloudReset: reset,
                        canClearCloudData: state?.control != nil,
                        canRecoverMissingCloudCollection: canRecoverMissing,
                        canRecoverReplacedCloudCollection: canRecoverReplaced,
                        canRotateStoppedCloudCollectionKey: false,
                        canExportSyncRecoveryKey: canExport,
                        canImportSyncRecoveryKey: false
                    )
                }
                let activeEpoch = state?.control?.phase == "active" ? state?.control?.epoch.uuidString : nil
                let uploaded: Int
                let received: Int
                let pendingUpload: Int
                if let activeEpoch {
                    uploaded = try Int.fetchOne(database, sql: """
                        SELECT COUNT(DISTINCT subject_id) FROM clipboard_sync_outbox WHERE account_id = ? AND epoch = ? AND kind = 'entry' AND acknowledged = 1
                        """, arguments: [accountID, activeEpoch]) ?? 0
                    received = try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM clipboard_sync_entries WHERE account_id = ? AND epoch = ? AND origin = 'remote'",
                        arguments: [accountID, activeEpoch]) ?? 0
                    let unacknowledged = try Int.fetchOne(database, SQLRequest<Int>(literal: """
                        SELECT COUNT(*) FROM clipboard_sync_outbox AS outbox
                        WHERE outbox.account_id = \(accountID) AND outbox.epoch = \(activeEpoch) AND outbox.acknowledged = 0
                          AND (\(Self.syncFileOutboxAuthority(accountID: accountID)))
                        """)) ?? 0
                    let unstaged = try Int.fetchOne(database, SQLRequest<Int>(literal: """
                        SELECT COUNT(DISTINCT entry.id) FROM clipboard_sync_tags AS selected
                        JOIN clipboard_entry_tags AS membership ON membership.tag_id = selected.tag_id
                        JOIN clipboard_entries AS entry ON entry.id = membership.entry_id
                        WHERE selected.account_id = \(accountID) AND selected.selected = 1
                          AND \(sql: Self.syncEntryEligibility)
                          AND (\(Self.syncEntryPublicationAuthority(accountID: accountID)))
                          AND NOT EXISTS (SELECT 1 FROM clipboard_sync_entries AS shared
                            WHERE shared.account_id = \(accountID) AND shared.epoch = \(activeEpoch)
                              AND shared.local_entry_id = entry.id)
                        """)) ?? 0
                    pendingUpload = unacknowledged + unstaged
                } else {
                    uploaded = 0
                    received = 0
                    pendingUpload = 0
                }
                let keyHealthyForExport: Bool = switch phase {
                case .waitingForKey, .keyLocked, .accessDenied, .capabilityUnavailable,
                     .failed(.corruptData), .failed(.recoveryRequired), .failed(.accountChanged):
                    false
                default:
                    true
                }
                let waitingForKeyPhase = (phase == .waitingForKey || (phase == .connecting && recovery.phase == .waitingForKey))
                    ? ClipboardHistorySyncPhase.waitingForKey
                    : phase
                let canRotate = !hasPendingReset && waitingForKeyPhase == .waitingForKey && state?.rotatableStoppedControl != nil
                let canExport = !hasPendingReset && keyHealthyForExport && state?.hasVerifiedActiveKey == true
                let canImport = !hasPendingReset && state?.importableWaitingControl(phase: waitingForKeyPhase) != nil
                return ClipboardHistorySyncStatus(
                    isEnabled: true,
                    phase: phase,
                    uploadedEntryCount: uploaded,
                    receivedEntryCount: received,
                    withdrawnEntryCount: try syncWithdrawnCount(accountID: accountID, in: database),
                    pendingUploadCount: pendingUpload,
                    lastCompletedAt: state?.lastCompletedAt,
                    cloudReset: reset,
                    canClearCloudData: state?.control != nil,
                    canRecoverMissingCloudCollection: canRecoverMissing,
                    canRecoverReplacedCloudCollection: canRecoverReplaced,
                    canRotateStoppedCloudCollectionKey: canRotate,
                    canExportSyncRecoveryKey: canExport,
                    canImportSyncRecoveryKey: canImport
                )
            }
        } catch {
            return ClipboardHistorySyncStatus(isEnabled: true, phase: .failed(.localStorage))
        }
    }

    /// Passing false returns after durable intent and queues owned sync work.
    /// Disabling always revokes and drains active work before returning.
    public func setSyncEnabled(_ enabled: Bool, waitForSync: Bool = true) async throws {
        let generation = await stopSyncTasks()
        guard generation == syncGeneration else { return }
        var completed = false
        defer { if !completed { restoreSyncSuspensionIfNeeded(generation: generation) } }
        _ = try await writableDatabase()
        guard generation == syncGeneration else { completed = true; return }
        if enabled, let reset = try currentCloudReset(), reset.status.isPending {
            guard let services = syncServices else { throw ClipboardSyncServiceError.capabilityUnavailable }
            let account = try await services.transport.account()
            try await waitForWriteTurn()
            guard generation == syncGeneration else { completed = true; return }
            if account == reset.account {
                completed = true
                syncSuspended = false
                await retrySync(waitForSync: waitForSync)
                return
            }
        }
        try syncWrite { database in
            try database.execute(sql: "UPDATE clipboard_sync_reset SET activation_authorized = ? WHERE id = 1", arguments: [enabled])
            try database.execute(sql: "UPDATE clipboard_sync_settings SET enabled = ? WHERE id = 1", arguments: [enabled])
            try database.execute(sql: "UPDATE clipboard_sync_recovery SET phase = NULL WHERE id = 1")
        }
        completed = true
        setSyncPhase(enabled ? .connecting : .disabled)
        let pendingReset = (try? hasPendingCloudResets()) ?? false
        guard enabled || pendingReset else { return }
        syncSuspended = false
        if waitForSync { await runSync(allowAccountBinding: enabled, explicitRetry: true) }
        else { scheduleImmediateSync(allowAccountBinding: enabled, explicitRetry: true) }
    }

    func restoreSyncSuspensionIfNeeded(generation: UInt64) {
        guard generation == syncGeneration, syncSuspended, availability == .ready else { return }
        let enabled = (try? requiredDatabase().read { try syncSettings(in: $0).enabled }) ?? false
        let pendingReset = (try? hasPendingCloudResets()) ?? false
        guard enabled || pendingReset else { return }
        syncSuspended = false
        scheduleSync()
    }

    /// Passing false returns after the selection is durable, before transfer.
    public func setSyncTagSelected(_ tagID: String, selected: Bool, waitForSync: Bool = true) async throws {
        _ = try await writableDatabase()
        try syncWrite { database in
            guard try Bool.fetchOne(database, sql: "SELECT EXISTS(SELECT 1 FROM clipboard_tag_definitions WHERE id = ?)",
                                    arguments: [tagID]) == true else { throw ClipboardHistoryModuleError.tagDefinitionNotFound }
            let accountID = try syncSettings(in: database).accountID ?? ""
            try database.execute(sql: """
                INSERT INTO clipboard_sync_tags(account_id, tag_id, selected, locally_authorized) VALUES (?, ?, ?, 1)
                ON CONFLICT(account_id, tag_id) DO UPDATE SET selected = excluded.selected, locally_authorized = 1
                """, arguments: [accountID, tagID, selected])
            if selected {
                try database.execute(sql: """
                    DELETE FROM clipboard_sync_reset_exclusions WHERE account_id = ?
                      AND local_entry_id IN (SELECT entry_id FROM clipboard_entry_tags WHERE tag_id = ?)
                    """, arguments: [accountID, tagID])
                try database.execute(sql: """
                    DELETE FROM clipboard_sync_tag_blocked_entries WHERE account_id = ?
                      AND local_entry_id IN (SELECT entry_id FROM clipboard_entry_tags WHERE tag_id = ?)
                    """, arguments: [accountID, tagID])
            }
            if selected, let activation = try recordExplicitSyncTagActivation(tagID, in: database) {
                try authorizeSyncRejoin(tagID: tagID, revision: activation, in: database)
            }
            try recordSyncWithdrawals(in: database)
            try Self.bumpHistoryRevision(in: database)
        }
        publishSyncStatus()
        if !syncSuspended { await retrySync(waitForSync: waitForSync) }
    }

    /// Resumes only stored local consent, after the host has completed migration.
    public func resumeSync() async {
        guard availability == .ready else { return }
        let pendingReset = (try? hasPendingCloudResets()) ?? false
        guard syncStatus().isEnabled || pendingReset else { return }
        syncSuspended = false
        await retrySyncAutomatically()
    }

    /// Process shutdown/store replacement does not revoke persisted participation.
    public func suspendSync() async {
        _ = await stopSyncTasks()
    }

    func stopSyncTasks() async -> UInt64 {
        syncSuspended = true
        stopLinkedFileObservers()
        syncGeneration &+= 1
        syncAccountBindingGeneration = nil
        syncRerunRequested = false
        syncExplicitRerunRequested = false
        prioritizedSyncFileDownloads.removeAll()
        let generation = syncGeneration
        syncPollTask?.cancel()
        syncPollTask = nil
        let pending = syncTask
        syncTask = nil
        pending?.cancel()
        await syncServices?.transport.cancel()
        await pending?.value
        if availability == .ready { try? await recoverLocalLinkedFileApplications() }
        return generation
    }

    /// Passing false schedules the retry without awaiting provider transfer.
    public func retrySync(waitForSync: Bool = true) async {
        guard !syncSuspended else { return }
        let generation = syncGeneration
        do {
            try await waitForWriteTurn()
            try Task.checkCancellation()
            guard generation == syncGeneration, !syncSuspended else { return }
            try syncWrite { database in
                try database.execute(sql: """
                    UPDATE clipboard_sync_file_retries SET retry_not_before = 0
                    WHERE account_id = (SELECT account_id FROM clipboard_sync_settings WHERE id = 1)
                    """)
            }
        } catch {
            guard generation == syncGeneration, !syncSuspended, !Task.isCancelled else { return }
            setSyncPhase(.failed(.localStorage))
            return
        }
        if waitForSync { await runSync(allowAccountBinding: false, explicitRetry: true) }
        else { scheduleImmediateSync(allowAccountBinding: false, explicitRetry: true) }
    }

    func retrySyncAutomatically() async { await runSync(allowAccountBinding: false) }

    func runSync(allowAccountBinding: Bool, explicitRetry: Bool = false) async {
        guard !syncSuspended else { return }
        if let syncTask {
            syncRerunRequested = true
            syncExplicitRerunRequested = syncExplicitRerunRequested || explicitRetry
            await syncTask.value
            return
        }
        if allowAccountBinding { syncAccountBindingGeneration = syncGeneration }
        do {
            let recovery = try currentSyncRetryPolicy()
            if !explicitRetry, let phase = recovery.phase, phase.requiresExplicitRetry {
                setSyncPhase(phase)
                return
            }
            if let deadline = recovery.retryNotBefore, deadline > now() {
                setSyncPhase(.failed(.network))
                scheduleSync()
                return
            }
        } catch {
            setSyncPhase(.failed(.localStorage))
            return
        }
        let generation = syncGeneration
        let bindingAuthorized = syncAccountBindingGeneration == generation
        let pendingReset = (try? hasPendingCloudResets()) ?? false
        let task = Task {
            if pendingReset && !bindingAuthorized { await self.discoverPendingCloudReset(generation: generation, explicitRetry: explicitRetry) }
            else { await self.performSync(generation: generation, allowAccountBinding: bindingAuthorized) }
        }
        syncTask = task
        await task.value
        guard generation == syncGeneration else { return }
        syncTask = nil
        if syncRerunRequested {
            let explicitRerun = syncExplicitRerunRequested
            syncRerunRequested = false
            syncExplicitRerunRequested = false
            scheduleImmediateSync(allowAccountBinding: false, explicitRetry: explicitRerun)
        } else { scheduleSync() }
    }

    /// Intent-only commands use the same owned task slots as polling. A mutation
    /// admitted during a pass requests another pass instead of losing its wakeup.
    func scheduleImmediateSync(allowAccountBinding: Bool, explicitRetry: Bool = false) {
        guard !syncSuspended else { return }
        if allowAccountBinding { syncAccountBindingGeneration = syncGeneration }
        syncPollTask?.cancel()
        syncPollTask = nil
        if syncTask != nil {
            syncRerunRequested = true
            syncExplicitRerunRequested = syncExplicitRerunRequested || explicitRetry
            return
        }
        let generation = syncGeneration
        syncPollTask = Task { [weak self] in
            await self?.syncPollingFired(generation: generation, explicitRetry: explicitRetry)
        }
    }

    func scheduleSync() {
        guard !syncSuspended, syncTask == nil, syncPollTask == nil,
              let pollingInterval = syncServices?.pollingInterval else { return }
        let retryNotBefore: Date?
        do {
            let recovery = try currentSyncRetryPolicy()
            guard recovery.phase?.requiresExplicitRetry != true else { return }
            retryNotBefore = recovery.retryNotBefore
        }
        catch { setSyncPhase(.failed(.localStorage)); return }
        let remainingDelay = retryNotBefore.map { max(0, $0.timeIntervalSince(now())) } ?? 0
        let interval = max(pollingInterval, .seconds(remainingDelay))
        let generation = syncGeneration
        syncPollTask = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }
            guard let self else { return }
            await self.syncPollingFired(generation: generation)
        }
    }

    private func currentSyncRetryPolicy() throws -> (phase: ClipboardHistorySyncPhase?, retryNotBefore: Date?) {
        var recovery = try currentSyncRecovery()
        // Explicit activation may bind another account. Its dormant predecessor's
        // reset must not authorize requests or prevent that new account binding.
        guard syncAccountBindingGeneration != syncGeneration,
              let reset = try currentCloudReset(), reset.status.isPending else { return recovery }
        if reset.failure?.requiresExplicitRetry == true { recovery.phase = reset.failure }
        if let deadline = reset.retryNotBefore {
            recovery.retryNotBefore = max(recovery.retryNotBefore ?? deadline, deadline)
        }
        return recovery
    }

    private func syncPollingFired(generation: UInt64, explicitRetry: Bool = false) async {
        guard !Task.isCancelled, generation == syncGeneration, !syncSuspended else { return }
        syncPollTask = nil
        await runSync(allowAccountBinding: false, explicitRetry: explicitRetry)
    }

    static let maxReceiveWaveRecords = 25
    static let maxReceiveWaveChunks = 100
    static let maxReceiveWaveBytes: Int64 = 16 * 1_024 * 1_024

    static func syncDownloadWaves(
        for records: [ClipboardSyncRemoteRecord],
        maxRecords: Int = maxReceiveWaveRecords,
        maxChunks: Int = maxReceiveWaveChunks,
        maxBytes: Int64 = maxReceiveWaveBytes
    ) -> [[ClipboardSyncRemoteRecord]] {
        guard !records.isEmpty else { return [] }
        let recordLimit = max(1, maxRecords)
        let chunkLimit = max(1, maxChunks)
        let byteLimit = max(Int64(1), maxBytes)
        var waves: [[ClipboardSyncRemoteRecord]] = []
        var current: [ClipboardSyncRemoteRecord] = []
        var currentChunks = 0
        var currentBytes: Int64 = 0
        for record in records {
            let chunks = max(1, record.chunkCount)
            let bytes = max(Int64(0), record.encryptedByteCount)
            let (nextChunks, chunkOverflow) = currentChunks.addingReportingOverflow(chunks)
            let (nextBytes, byteOverflow) = currentBytes.addingReportingOverflow(bytes)
            if !current.isEmpty && (
                current.count >= recordLimit ||
                chunkOverflow || nextChunks > chunkLimit ||
                byteOverflow || nextBytes > byteLimit
            ) {
                waves.append(current)
                current = []
                currentChunks = 0
                currentBytes = 0
            }
            current.append(record)
            let updatedChunks = currentChunks.addingReportingOverflow(chunks)
            currentChunks = updatedChunks.overflow ? Int.max : updatedChunks.partialValue
            let updatedBytes = currentBytes.addingReportingOverflow(bytes)
            currentBytes = updatedBytes.overflow ? Int64.max : updatedBytes.partialValue
        }
        if !current.isEmpty {
            waves.append(current)
        }
        return waves
    }

    func receiveSyncChanges(account: ClipboardSyncAccount, control: ClipboardSyncControl, key: Data,
                                    state initial: ClipboardSyncAccountState, services: ClipboardSyncServices,
                                    generation: UInt64) async throws -> ClipboardSyncAccountState {
        var state = initial
        var more = true
        while more {
            let page = try await services.transport.changes(for: account, control: control, cursor: state.cursor)
            try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
            let epochRecords = page.records.filter { $0.epoch == control.epoch }
            if !epochRecords.isEmpty {
                try await waitForWriteTurn()
                try admitSync(generation)
                try rememberDiscoveredSyncRecords(epochRecords, account: account)
            }
            let pending = try unreceivedSyncRecords(epochRecords, account: account, control: control)
            var unavailableContent = false
            var corruptContent = false
            var toDownload: [ClipboardSyncRemoteRecord] = []
            var seenRecordIDs = Set<String>()
            for record in pending {
                guard seenRecordIDs.insert(record.recordID).inserted else { continue }
                let work = ClipboardSyncFileWork.content(record.operationID)
                if try shouldDeferSyncFileWork(work, account: account, control: control) {
                    corruptContent = true
                    continue
                }
                toDownload.append(record)
            }
            if !toDownload.isEmpty {
                // Partition downloads into bounded waves so each wave durably
                // commits its content and clipboard_sync_inbox receipts before
                // the next wave starts, while state.cursor waits for the full page.
                let waves = Self.syncDownloadWaves(for: toDownload)
                for (waveIndex, wave) in waves.enumerated() {
                    try admitSync(generation)
                    let downloaded = try await services.transport.downloadMany(wave, for: account)
                    try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                    var outcomes: [ClipboardSyncOpenedRecord] = []
                    outcomes.reserveCapacity(wave.count)
                    var toOpen: [(order: Int, record: ClipboardSyncRemoteRecord, chunks: [Data])] = []
                    toOpen.reserveCapacity(wave.count)
                    for (order, record) in wave.enumerated() {
                        switch downloaded[record.recordID] {
                        case .success(let chunks):
                            toOpen.append((order, record, chunks))
                        case .failure(ClipboardSyncServiceError.recordUnavailable), nil:
                            outcomes.append(.recordUnavailable(order, record))
                        case .failure(ClipboardSyncServiceError.corruptData):
                            outcomes.append(.corruptData(order, record))
                        case .failure(let error):
                            throw error
                        }
                    }
                    if !toOpen.isEmpty {
                        let maxConcurrency = min(6, toOpen.count)
                        let openedRecords = try await withThrowingTaskGroup(of: ClipboardSyncOpenedRecord.self) { group in
                            var nextIndex = 0
                            func enqueue(
                                _ item: (order: Int, record: ClipboardSyncRemoteRecord, chunks: [Data]),
                                into group: inout ThrowingTaskGroup<ClipboardSyncOpenedRecord, Error>
                            ) {
                                group.addTask {
                                    let decryption = Task.detached(priority: .utility) {
                                        try Task.checkCancellation()
                                        return try ClipboardSyncCodec.open(item.record, chunks: item.chunks,
                                            account: account, control: control, key: key)
                                    }
                                    do {
                                        let content = try await withTaskCancellationHandler {
                                            try await decryption.value
                                        } onCancel: {
                                            decryption.cancel()
                                        }
                                        return .opened(item.order, item.record, content)
                                    } catch ClipboardSyncServiceError.recordUnavailable {
                                        return .recordUnavailable(item.order, item.record)
                                    } catch ClipboardSyncServiceError.corruptData {
                                        return .corruptData(item.order, item.record)
                                    }
                                }
                            }
                            while nextIndex < maxConcurrency {
                                enqueue(toOpen[nextIndex], into: &group)
                                nextIndex += 1
                            }
                            var results: [ClipboardSyncOpenedRecord] = []
                            results.reserveCapacity(toOpen.count)
                            for try await outcome in group {
                                results.append(outcome)
                                if nextIndex < toOpen.count {
                                    enqueue(toOpen[nextIndex], into: &group)
                                    nextIndex += 1
                                }
                            }
                            return results
                        }
                        outcomes.append(contentsOf: openedRecords)
                    }
                    outcomes.sort { $0.order < $1.order }
                    for outcome in outcomes {
                        switch outcome {
                        case .recordUnavailable:
                            unavailableContent = true
                        case .corruptData(_, let record):
                            try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                            try deferSyncFileWork(.content(record.operationID), error: ClipboardSyncServiceError.corruptData,
                                account: account, control: control, generation: generation)
                            corruptContent = true
                        case .opened(_, let record, let content):
                            do {
                                try await waitForWriteTurn()
                                try admitSync(generation)
                                try importSyncContent(content, record: record, account: account)
                            } catch ClipboardSyncServiceError.recordUnavailable {
                                unavailableContent = true
                                continue
                            } catch ClipboardSyncServiceError.corruptData {
                                try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                                try deferSyncFileWork(.content(record.operationID), error: ClipboardSyncServiceError.corruptData,
                                    account: account, control: control, generation: generation)
                                corruptContent = true
                                continue
                            }
                            if case .deletion = content { try await resumeSyncFilePreservations() }
                        }
                    }
                    if waveIndex + 1 < waves.count {
                        publishSyncStatus()
                    }
                }
            }
            guard !corruptContent else { throw ClipboardSyncServiceError.corruptData }
            guard !unavailableContent else { throw ClipboardSyncServiceError.recordUnavailable }
            state.cursor = page.cursor
            try syncWrite { try saveSyncAccount(state, in: $0) }
            publishSyncStatus()
            more = page.hasMore
        }
        return state
    }

    func performSync(generation: UInt64, allowAccountBinding: Bool) async {
        guard let services = syncServices else {
            await finishSync(.capabilityUnavailable, generation: generation)
            return
        }
        do {
            try admitSync(generation)
            setSyncPhase(.connecting)
            let account = try await services.transport.account()
            try admitSync(generation)
            _ = try await writableDatabase()
            try admitSync(generation)
            if let reset = try currentCloudReset(accountID: account.identifier), reset.status.isPending {
                try syncWrite { database in
                    try database.execute(sql: "UPDATE clipboard_sync_settings SET account_id = ?, enabled = 0 WHERE id = 1",
                        arguments: [account.identifier])
                }
                syncAccountBindingGeneration = nil
                await performCloudReset(generation: generation)
                return
            }
            var state = try syncWrite { database in
                let previous = try syncSettings(in: database).accountID
                if let previous, previous != account.identifier, !allowAccountBinding {
                    throw ClipboardSyncServiceError.accountChanged
                }
                if previous == nil {
                    try database.execute(sql: "UPDATE clipboard_sync_tags SET account_id = ? WHERE account_id = ''", arguments: [account.identifier])
                }
                try database.execute(sql: "UPDATE clipboard_sync_settings SET account_id = ? WHERE id = 1", arguments: [account.identifier])
                return try syncAccountState(account, in: database)
            }
            syncAccountBindingGeneration = nil
            var control = try await observedSyncControl(for: account, generation: generation, services: services)
            state.missingControl = nil
            state.observedReplacementControl = nil
            if let waiting = state.observedWaitingControl {
                if let observed = control, ClipboardSyncAccountState.matchesControlIdentity(waiting, observed) {
                    state.observedWaitingControl = observed
                } else {
                    state.observedWaitingControl = nil
                }
            }
            try await admitSync(generation, account: account, services: services)
            if control == nil {
                guard state.control == nil else { throw ClipboardSyncServiceError.missingRemoteState }
                if state.candidate == nil {
                    let keyID = UUID()
                    let key = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
                    let persisted = try await services.keys.create(account: account, keyID: keyID, key: key)
                    try await admitSync(generation, account: account, services: services)
                    guard persisted == key else { throw ClipboardSyncServiceError.corruptData }
                    state.candidate = ClipboardSyncControl(accountID: account.identifier, keyID: keyID,
                        keyCheck: ClipboardSyncCodec.check(key: key, account: account, keyID: keyID),
                        epoch: UUID(), phase: "active", serverToken: nil)
                    state.observedWaitingControl = nil
                    state.verifiedKeyID = nil
                    try syncWrite { try saveSyncAccount(state, in: $0) }
                }
                guard let candidate = state.candidate else { throw ClipboardSyncServiceError.corruptData }
                let candidateKey = try await services.keys.load(account: account, keyID: candidate.keyID)
                try await admitSync(generation, account: account, services: services)
                guard let candidateKey else {
                    await finishSync(.waitingForKey, generation: generation)
                    return
                }
                guard candidateKey.count == 32,
                      ClipboardSyncCodec.check(key: candidateKey, account: account, keyID: candidate.keyID) == candidate.keyCheck else {
                    throw ClipboardSyncServiceError.corruptData
                }
                control = try await services.transport.createControl(candidate, for: account)
                try await admitSync(generation, account: account, services: services)
            }
            guard var control, control.accountID == account.identifier,
                  state.retiredEpochs?.contains(control.epoch) != true else { throw ClipboardSyncServiceError.missingRemoteState }
            var verifiedRecoveryKey: Data?
            if state.control == nil, state.retiredEpochs?.isEmpty == false,
               state.candidate.map({ $0.keyID != control.keyID || $0.keyCheck != control.keyCheck }) ?? true {
                let replacementKey = try await services.keys.load(account: account, keyID: control.keyID)
                try await admitSync(generation, account: account, services: services)
                guard let replacementKey else {
                    if control.phase == "active" || control.phase == "stopped" {
                        state.observedWaitingControl = control
                        state.verifiedKeyID = nil
                        try syncWrite { try saveSyncAccount(state, in: $0) }
                    }
                    await finishSync(.waitingForKey, generation: generation)
                    return
                }
                guard replacementKey.count == 32,
                      ClipboardSyncCodec.check(key: replacementKey, account: account, keyID: control.keyID) == control.keyCheck else {
                    throw ClipboardSyncServiceError.corruptData
                }
                verifiedRecoveryKey = replacementKey
            }
            let activationAuthorized = try cloudActivationAuthorized()
            if let previous = state.control, previous.keyID != control.keyID || previous.keyCheck != control.keyCheck {
                throw state.canRecoverReplacement(control)
                    ? ClipboardSyncServiceError.missingRemoteState : ClipboardSyncServiceError.corruptData
            }
            if control.phase == "resetting" ||
                (!activationAuthorized && (control.phase != "active" || state.control.map { $0.epoch != control.epoch } == true)) {
                try stopForRetiredCollection(control, state: &state)
                try await resumeSyncFilePreservations()
                return
            }
            if control.phase == "stopped" {
                let key = try await services.keys.load(account: account, keyID: control.keyID)
                try await admitSync(generation, account: account, services: services)
                guard let key else {
                    state.observedWaitingControl = control
                    state.verifiedKeyID = nil
                    try syncWrite { try saveSyncAccount(state, in: $0) }
                    await finishSync(.waitingForKey, generation: generation)
                    return
                }
                guard key.count == 32, ClipboardSyncCodec.check(key: key, account: account, keyID: control.keyID) == control.keyCheck else {
                    throw ClipboardSyncServiceError.corruptData
                }
                state.observedWaitingControl = nil
                if state.candidate == nil || state.candidate?.epoch == state.control?.epoch {
                    state.candidate = ClipboardSyncControl(accountID: account.identifier, keyID: control.keyID,
                        keyCheck: control.keyCheck, epoch: UUID(), phase: "active", serverToken: nil)
                    try syncWrite { try saveSyncAccount(state, in: $0) }
                }
                guard let candidate = state.candidate else { throw ClipboardSyncServiceError.corruptData }
                control = try await services.transport.transition(control, to: "active", epoch: candidate.epoch, for: account)
                try await admitSync(generation, account: account, services: services)
            }
            guard control.phase == "active", state.retiredEpochs?.contains(control.epoch) != true else {
                throw ClipboardSyncServiceError.missingRemoteState
            }
            if let previous = state.control, previous.epoch != control.epoch {
                try syncWrite { try retireLocalSyncCollection(accountID: account.identifier, in: $0) }
                try await resumeSyncFilePreservations()
                state.cursor = nil
            }
            state.candidate = nil
            try syncWrite { database in
                try database.execute(sql: "UPDATE clipboard_sync_reset SET activation_authorized = 0 WHERE id = 1")
                try database.execute(sql: "DELETE FROM clipboard_sync_resets WHERE account_id = ?", arguments: [account.identifier])
            }
            state.control = control
            state.observedReplacementControl = nil
            try syncWrite { try saveSyncAccount(state, in: $0) }
            let loadedKey: Data?
            if let verifiedRecoveryKey { loadedKey = verifiedRecoveryKey }
            else { loadedKey = try await services.keys.load(account: account, keyID: control.keyID) }
            try await admitSync(generation, account: account, services: services)
            guard let key = loadedKey else {
                state.observedWaitingControl = control
                state.verifiedKeyID = nil
                try syncWrite { try saveSyncAccount(state, in: $0) }
                await finishSync(.waitingForKey, generation: generation)
                return
            }
            guard key.count == 32, ClipboardSyncCodec.check(key: key, account: account, keyID: control.keyID) == control.keyCheck else {
                throw ClipboardSyncServiceError.corruptData
            }
            if state.observedWaitingControl != nil || state.verifiedKeyID != control.keyID {
                state.observedWaitingControl = nil
                state.verifiedKeyID = control.keyID
                try syncWrite { try saveSyncAccount(state, in: $0) }
            }
            setSyncPhase(.transferring)
            deferredSyncFileFailure = nil
            if try needsSyncTextRootReplay(account: account, control: control) {
                state.cursor = nil
            }
            state = try await receiveSyncChanges(account: account, control: control, key: key,
                state: state, services: services, generation: generation)
            try syncWrite { try Self.seedInitialLinkedFileLocations(in: $0) }
            try await resumeFileConflictResolutions(account: account, control: control)
            try await reconcileLinkedFileObservations(account: account, control: control, generation: generation)
            try await receivePendingSyncFiles(account: account, control: control, key: key,
                services: services, generation: generation)
            try await prepareSyncFiles(account: account, control: control, key: key, generation: generation)
            try syncWrite { try Self.seedInitialLinkedFileLocations(in: $0) }
            try await reconcileLinkedFileObservations(account: account, control: control, generation: generation, onlyUnproven: true)
            try await reconcileLinkedFileVersions(account: account, control: control, generation: generation)
            // A location processed earlier in this pass also receives a version
            // just frozen from another local association, independent of ID order.
            try await reconcileLinkedFileVersions(account: account, control: control, generation: generation, canPublish: false)
            try refreshLinkedFileObservers(account: account, control: control, generation: generation)
            try await waitForWriteTurn()
            try admitSync(generation)
            var conflicts = 0
            var stagedRevision: Int64?
            var hasMoreBackfill = false
            var unavailableRestorations: Set<ClipboardSyncFileRestorationIdentity> = []
            let maxUploadItems = services.transport.supportsBatchedCommits ? 40 : 1
            let maxPurgeItems = services.transport.supportsBatchedPurges ? Self.maxPurgeBatchRecords : 1
            while true {
                if !prioritizedSyncFileDownloads.isEmpty {
                    let requested = prioritizedSyncFileDownloads
                    prioritizedSyncFileDownloads.removeAll()
                    try await receivePendingSyncFiles(account: account, control: control, key: key,
                        services: services, generation: generation, requestedVersions: requested)
                    try await waitForWriteTurn()
                    try admitSync(generation)
                }
                let revision = try syncFileRead { try Self.historyRevision(in: $0) }
                if stagedRevision != revision {
                    let staged = try await stageSyncBackfill(account: account, control: control, key: key,
                        generation: generation)
                    stagedRevision = staged.revision
                    hasMoreBackfill = staged.hasMore
                }
                var ordinary = try nextSyncUploadBatch(account: account, control: control, maxItems: maxUploadItems)
                if ordinary == nil && hasMoreBackfill {
                    let staged = try await stageSyncBackfill(account: account, control: control, key: key,
                        generation: generation)
                    stagedRevision = staged.revision
                    hasMoreBackfill = staged.hasMore
                    ordinary = try nextSyncUploadBatch(account: account, control: control, maxItems: maxUploadItems)
                }
                let preparedRestoration = ordinary == nil ? try await nextSyncFileRestoration(account: account,
                    control: control, key: key, generation: generation, excluding: unavailableRestorations) : nil
                if let preparedRestoration, preparedRestoration.upload == nil {
                    unavailableRestorations.insert(preparedRestoration.identity)
                    continue
                }
                let restoration = preparedRestoration?.upload
                if ordinary == nil, restoration == nil,
                   stagedRevision != (try syncFileRead { try Self.historyRevision(in: $0) }) { continue }
                let singleUpload: ClipboardSyncPendingUpload?
                if case .file(let value) = ordinary { singleUpload = .file(value) }
                else { singleUpload = restoration }
                if case .inline(let batchUploads) = ordinary {
                    var failedRecords: [ClipboardSyncRemoteRecord] = batchUploads.map(\.record)
                    do {
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        let authorizedUploads: [ClipboardSyncUpload] = try syncWrite { database in
                            let ids = batchUploads.map(\.record.recordID)
                            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                            let validIDs = Set(try String.fetchAll(database, SQLRequest<String>(literal: """
                                SELECT outbox.record_id FROM clipboard_sync_outbox AS outbox
                                WHERE outbox.record_id IN (\(SQL(sql: placeholders, arguments: StatementArguments(ids))))
                                  AND outbox.account_id = \(account.identifier)
                                  AND outbox.acknowledged = 0
                                  AND (\(Self.syncFileOutboxAuthority(accountID: account.identifier)))
                                """)))
                            return batchUploads.filter { validIDs.contains($0.record.recordID) }
                        }
                        guard !authorizedUploads.isEmpty else { continue }
                        failedRecords = authorizedUploads.map(\.record)
                        let committed = try await services.transport.commitMany(authorizedUploads, for: account, control: control)
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        guard committed.epoch == control.epoch, committed.keyID == control.keyID else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        control = committed
                        state.control = committed
                        _ = try await writableDatabase()
                        try admitSync(generation)
                        let hasFileBody = authorizedUploads.contains { $0.record.kind == .fileBody }
                        try syncWrite { database in
                            let ids = authorizedUploads.map(\.record.recordID)
                            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                            let arguments = StatementArguments(ids)
                            try database.execute(
                                sql: "UPDATE clipboard_sync_outbox SET acknowledged = 1 WHERE record_id IN (\(placeholders))",
                                arguments: arguments
                            )
                            try database.execute(
                                sql: "DELETE FROM clipboard_sync_chunks WHERE record_id IN (\(placeholders))",
                                arguments: arguments
                            )
                            for upload in authorizedUploads where upload.record.kind == .fileBody {
                                try recordSyncFileRestorationAcknowledged(upload.record, account: account, in: database)
                            }
                            try saveSyncAccount(state, in: database)
                            if hasFileBody { try Self.bumpHistoryRevision(in: database) }
                        }
                        if hasFileBody { publishMutation() }
                        publishSyncStatus()
                        conflicts = 0
                    } catch ClipboardSyncServiceError.conflict {
                        conflicts += 1
                        guard conflicts <= 8 else { throw ClipboardSyncServiceError.network(retryAfter: nil) }
                        try await Task.sleep(for: .milliseconds(Int.random(in: 100...500)))
                        try await admitSync(generation, account: account, services: services)
                        guard let refreshed = try await services.transport.control(for: account),
                              refreshed.epoch == control.epoch, refreshed.keyID == control.keyID, refreshed.phase == "active" else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        try await admitSync(generation, account: account, services: services)
                        control = refreshed
                        state.control = refreshed
                        state = try await receiveSyncChanges(account: account, control: control, key: key,
                            state: state, services: services, generation: generation)
                    } catch {
                        for record in failedRecords {
                            try recordSyncFileUploadFailure(error, record: record, generation: generation)
                        }
                        throw error
                    }
                } else if let upload = singleUpload {
                    let restoring = restoration != nil
                    do {
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        guard try syncWrite({ database in
                            if restoring {
                                guard try syncFileRestorationIsPending(upload.record, account: account, control: control,
                                    identity: preparedRestoration?.identity, in: database) else { return false }
                                try database.execute(sql: "UPDATE clipboard_sync_subject_records SET purged = 0 WHERE account_id = ? AND epoch = ? AND record_id = ?",
                                    arguments: [account.identifier, control.epoch.uuidString, upload.record.recordID])
                                return true
                            }
                            return try Bool.fetchOne(database, SQLRequest<Bool>(literal: """
                                SELECT EXISTS(SELECT 1 FROM clipboard_sync_outbox AS outbox
                                  WHERE outbox.record_id = \(upload.record.recordID) AND outbox.account_id = \(account.identifier)
                                    AND outbox.acknowledged = 0 AND (\(Self.syncFileOutboxAuthority(accountID: account.identifier))))
                                """)) ?? false
                        }) else { continue }
                        let committed: ClipboardSyncControl
                        switch upload {
                        case .inline(let value):
                            committed = try await services.transport.commitMany([value], for: account, control: control)
                        case .file(let value):
                            committed = try await services.transport.commitFile(value, for: account, control: control) { bytes in
                                if restoring {
                                    try await self.recordSyncFileRestorationProgress(bytes, record: value.record, account: account, generation: generation)
                                } else {
                                    try await self.recordSyncFileUploadProgress(bytes, record: value.record, generation: generation)
                                }
                            }
                        }
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        guard committed.epoch == control.epoch, committed.keyID == control.keyID else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        control = committed
                        state.control = committed
                        _ = try await writableDatabase()
                        try admitSync(generation)
                        try syncWrite { database in
                            if restoring {
                                try recordSyncFileRestorationAcknowledged(upload.record, account: account, in: database)
                            } else {
                                try database.execute(sql: "UPDATE clipboard_sync_outbox SET acknowledged = 1 WHERE record_id = ?",
                                    arguments: [upload.record.recordID])
                                try database.execute(sql: "DELETE FROM clipboard_sync_chunks WHERE record_id = ?", arguments: [upload.record.recordID])
                                if upload.record.kind == .fileBody {
                                    try recordSyncFileRestorationAcknowledged(upload.record, account: account, in: database)
                                }
                            }
                            try saveSyncAccount(state, in: database)
                            if upload.record.kind == .fileBody { try Self.bumpHistoryRevision(in: database) }
                        }
                        if upload.record.kind == .fileBody { publishMutation() }
                        publishSyncStatus()
                        conflicts = 0
                    } catch ClipboardSyncServiceError.conflict {
                        conflicts += 1
                        guard conflicts <= 8 else { throw ClipboardSyncServiceError.network(retryAfter: nil) }
                        try await Task.sleep(for: .milliseconds(Int.random(in: 100...500)))
                        try await admitSync(generation, account: account, services: services)
                        guard let refreshed = try await services.transport.control(for: account),
                              refreshed.epoch == control.epoch, refreshed.keyID == control.keyID, refreshed.phase == "active" else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        try await admitSync(generation, account: account, services: services)
                        control = refreshed
                        state.control = refreshed
                        state = try await receiveSyncChanges(account: account, control: control, key: key,
                            state: state, services: services, generation: generation)
                    } catch {
                        try recordSyncFileUploadFailure(error, record: upload.record, generation: generation)
                        throw error
                    }
                } else if let retiredBatch = try nextDeletedSyncContentBatch(
                    account: account,
                    control: control,
                    maxRecords: maxPurgeItems
                ) {
                    do {
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        let cleaned = try await services.transport.purgeMany(retiredBatch, for: account, control: control)
                        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                        guard cleaned.epoch == control.epoch, cleaned.keyID == control.keyID, cleaned.phase == "active" else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        control = cleaned
                        state.control = cleaned
                        _ = try await writableDatabase()
                        try admitSync(generation)
                        try syncWrite { database in
                            let ids = retiredBatch.map(\.recordID)
                            let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                            try database.execute(
                                sql: "UPDATE clipboard_sync_subject_records SET purged = 1 WHERE account_id = ? AND epoch = ? AND record_id IN (\(placeholders))",
                                arguments: StatementArguments([account.identifier, control.epoch.uuidString] + ids)
                            )
                            try saveSyncAccount(state, in: database)
                        }
                        conflicts = 0
                    } catch ClipboardSyncServiceError.conflict {
                        conflicts += 1
                        guard conflicts <= 8 else { throw ClipboardSyncServiceError.network(retryAfter: nil) }
                        try await Task.sleep(for: .milliseconds(Int.random(in: 100...500)))
                        try await admitSync(generation, account: account, services: services)
                        guard let refreshed = try await services.transport.control(for: account),
                              refreshed.epoch == control.epoch, refreshed.keyID == control.keyID, refreshed.phase == "active" else {
                            throw ClipboardSyncServiceError.missingRemoteState
                        }
                        try await admitSync(generation, account: account, services: services)
                        control = refreshed
                        state.control = refreshed
                        state = try await receiveSyncChanges(account: account, control: control, key: key,
                            state: state, services: services, generation: generation)
                    }
                } else {
                    break
                }
            }
            state.lastCompletedAt = now()
            try await resumeSyncFilePreservations()
            try acknowledgeLinkedFileVersions(account: account, control: control)
            try completeFileConflictResolutions(account: account, control: control)
            try syncWrite { try saveSyncAccount(state, in: $0) }
            await finishSync(deferredSyncFileFailure ?? .upToDate, generation: generation)
        } catch is CancellationError {
            return
        } catch {
            guard generation == syncGeneration, !syncSuspended else { return }
            var retryAfter: TimeInterval?
            if case .network(let delay) = error as? ClipboardSyncServiceError { retryAfter = delay }
            await finishSync(syncFailurePhase(error), generation: generation, retryAfter: retryAfter)
        }
    }

    func finishSync(_ phase: ClipboardHistorySyncPhase, generation: UInt64,
                            retryAfter: TimeInterval? = nil) async {
        do {
            try await waitForWriteTurn()
            try admitSync(generation)
            let deadline = retryAfter.flatMap { delay in
                delay.isFinite && delay > 0 ? now().addingTimeInterval(delay) : nil
            }
            try syncWrite { database in
                let data = phase == .upToDate ? nil : try JSONEncoder().encode(phase)
                try database.execute(sql: "UPDATE clipboard_sync_recovery SET phase = ?, retry_not_before = ? WHERE id = 1",
                    arguments: [data, deadline?.timeIntervalSince1970])
                if phase == .failed(.accountChanged) {
                    try database.execute(sql: "UPDATE clipboard_sync_settings SET enabled = 0 WHERE id = 1")
                }
            }
            if phase == .failed(.accountChanged) {
                syncSuspended = true
                stopLinkedFileObservers()
                syncAccountBindingGeneration = nil
                syncPollTask?.cancel()
                syncPollTask = nil
            }
            setSyncPhase(phase)
        } catch is CancellationError {
            return
        } catch {
            guard generation == syncGeneration, !syncSuspended else { return }
            syncSuspended = true
            stopLinkedFileObservers()
            setSyncPhase(.failed(.localStorage))
        }
    }

    func admitSync(_ generation: UInt64) throws {
        try Task.checkCancellation()
        guard generation == syncGeneration, !syncSuspended, availability == .ready,
              try requiredDatabase().read({ try syncSettings(in: $0).enabled }) else { throw CancellationError() }
    }

    func admitSync(_ generation: UInt64, account: ClipboardSyncAccount, services: ClipboardSyncServices,
                   allowCachedAccount: Bool = false) async throws {
        try admitSync(generation)
        let observed: ClipboardSyncAccount
        do {
            observed = allowCachedAccount
                ? try await services.transport.cachedAccount()
                : try await services.transport.account()
        }
        catch ClipboardSyncServiceError.corruptData { throw ClipboardSyncServiceError.corruptAuthority }
        guard observed == account else { throw ClipboardSyncServiceError.accountChanged }
        try await waitForWriteTurn()
        try admitSync(generation)
    }

    func admitSyncFileObservation(_ generation: UInt64, account: ClipboardSyncAccount, epoch: UUID,
        services: ClipboardSyncServices, automatic: Bool) async throws {
        let recovery = try currentSyncRecovery()
        let waitsForProvider = recovery.retryNotBefore.map { $0 > now() } ?? false
        guard automatic, recovery.phase?.requiresExplicitRetry == true || waitsForProvider else {
            try await admitSync(generation, account: account, services: services)
            return
        }
        // Local saved-byte observation does not authorize provider access. Keep
        // its account/epoch and generation fences while automatic retries pause.
        try await waitForWriteTurn()
        try admitSync(generation)
        guard let context = try syncFileRead({ try syncFileContext(in: $0) }),
              context.account == account, context.control.epoch == epoch, context.control.phase == "active" else {
            throw ClipboardSyncServiceError.accountChanged
        }
    }

    func syncFailurePhase(_ error: Error) -> ClipboardHistorySyncPhase {
        if ClipboardSyncFileErrors.isAccessDenied(error) { return .failed(.localFileAccessDenied) }
        if ClipboardSyncFileErrors.isSourceChanged(error) { return .failed(.sourceChanged) }
        guard let error = error as? ClipboardSyncServiceError else { return .failed(.localStorage) }
        switch error {
        case .accountUnavailable: return .waitingForAccount
        case .accountChanged: return .failed(.accountChanged)
        case .capabilityUnavailable: return .capabilityUnavailable
        case .keyLocked: return .keyLocked
        case .keyUnavailable: return .waitingForKey
        case .accessDenied: return .accessDenied
        case .network, .conflict: return .failed(.network)
        case .quota: return .failed(.quota)
        case .localStorage: return .failed(.localStorage)
        case .localFileAccessDenied: return .failed(.localFileAccessDenied)
        case .recordUnavailable: return .failed(.network)
        case .missingRemoteState: return .failed(.recoveryRequired)
        case .corruptData, .corruptAuthority: return .failed(.corruptData)
        case .unsupportedVersion: return .failed(.unsupportedVersion)
        case .providerRejected: return .failed(.providerRejected)
        }
    }

    func setSyncPhase(_ phase: ClipboardHistorySyncPhase) {
        syncPhase = phase
        publishSyncStatus()
    }

    func publishSyncStatus() {
        notificationCenter.post(name: .clipboardHistorySyncDidChange, object: nil)
    }
}

extension ClipboardHistorySyncPhase {
    var requiresExplicitRetry: Bool {
        self == .failed(.providerRejected) || self == .failed(.unsupportedVersion)
    }
}
