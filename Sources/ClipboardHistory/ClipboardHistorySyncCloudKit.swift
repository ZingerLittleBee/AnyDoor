import CloudKit
import CryptoKit
import Foundation
import os

/// CloudKit only sees opaque metadata and encrypted assets. Domain decisions,
/// keys, retry journals, and account consent remain in ClipboardHistoryModule.
actor ClipboardSyncCloudKit: ClipboardSyncTransport {
    /// Replaces only the external, account-scoped record read. Native callers
    /// retain the checked database and owned CloudKit operation lifecycle.
    typealias RecordReader = @Sendable (ClipboardSyncAccount, [CKRecord.ID], [String]) async throws
        -> [CKRecord.ID: Result<CKRecord, Error>]
    private typealias RecordFetch = @Sendable ([CKRecord.ID], [String]) async throws
        -> [CKRecord.ID: Result<CKRecord, Error>]

    /// External native account and operation submission, kept together so an
    /// isolated adapter fixture never falls through to the signed live service.
    struct NativeOperations: Sendable {
        let accountOwner: @Sendable () async throws -> String
        let add: @Sendable (CKDatabaseOperation) -> Void
    }

    private struct Database: Sendable {
        let account: ClipboardSyncAccount
        let add: @Sendable (CKDatabaseOperation) -> Void
    }

    private struct CachedAccount: Sendable {
        let account: ClipboardSyncAccount
        let expiresAt: ContinuousClock.Instant
    }

    private final class AccountChangeObserver: @unchecked Sendable {
        private let token: NSObjectProtocol

        init(onChange: @escaping @Sendable () -> Void) {
            self.token = NotificationCenter.default.addObserver(
                forName: .CKAccountChanged,
                object: nil,
                queue: nil
            ) { _ in
                onChange()
            }
        }

        deinit {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private enum AdaptiveBatchSignal: Error {
        case limitExceeded
    }

    private struct PreparedInlineUpload {
        let upload: ClipboardSyncUpload
        let chunkRecords: [CKRecord]
        let manifestRecord: CKRecord
    }

    private struct StagedFileChunk {
        let index: Int
        let id: CKRecord.ID
        let digest: Data
        let url: URL
    }

    private static let controlName = "control.v1"
    private static let controlType = "ClipboardSyncControlV1"
    private static let objectType = "ClipboardSyncObjectV1"
    private static let chunkType = "ClipboardSyncChunkV1"
    private static let controlKeys = [
        "protocolVersion", "accountID", "keyID", "keyCheck", "epoch", "phase", "commitMarker",
    ]
    private static let chunkMetadataKeys = ["operationID", "epoch", "keyID", "chunkIndex", "chunkDigest"]
    private static let metadataKeys = controlKeys + chunkMetadataKeys + ["metadata"]
    private static let maxBatchRecords = 100
    private static let maxContentBatchRecords = 99
    private static let maxBatchAssetBytes: Int64 = 16 * 1_024 * 1_024
    private static let changeResultsLimit = 200
    private static let maxConcurrentDownloadBatches = 3
    private static let accountCacheTTL: Duration = .seconds(15)

    nonisolated var supportsBatchedCommits: Bool { true }
    nonisolated var supportsBatchedPurges: Bool { true }

    private var container: CKContainer?
    private var cancellationGeneration = 0
    private var operations: [UUID: CKDatabaseOperation] = [:]
    private let accountCache = OSAllocatedUnfairLock<CachedAccount?>(initialState: nil)
    private var accountChangeObserver: AccountChangeObserver?
    private let recordReader: RecordReader?
    private let nativeOperations: NativeOperations?

    init(recordReader: RecordReader? = nil, nativeOperations: NativeOperations? = nil) {
        self.recordReader = recordReader
        self.nativeOperations = nativeOperations
    }

    func account() async throws -> ClipboardSyncAccount {
        let generation = cancellationGeneration
        do {
            let owner: String
            if let nativeOperations {
                owner = try await nativeOperations.accountOwner()
            } else {
                let container = try checkedContainer()
                let status = try await container.accountStatus()
                try checkCancellation(generation)
                guard status == .available else {
                    throw ClipboardSyncServiceError.accountUnavailable
                }
                owner = try await container.userRecordID().recordName
            }
            try checkCancellation(generation)
            let account = ClipboardSyncAccount(
                container: ClipboardSyncNativeConfiguration.container,
                environment: ClipboardSyncNativeConfiguration.environment,
                owner: owner
            )
            try ClipboardSyncNativeConfiguration.validate(account)
            if nativeOperations == nil {
                ensureAccountChangeObserver()
                let expiresAt = ContinuousClock.now.advanced(by: Self.accountCacheTTL)
                accountCache.withLock { $0 = CachedAccount(account: account, expiresAt: expiresAt) }
            }
            return account
        } catch {
            invalidateAccountCache()
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func cachedAccount() async throws -> ClipboardSyncAccount {
        if nativeOperations != nil {
            return try await account()
        }
        let generation = cancellationGeneration
        try checkCancellation(generation)
        if let cached = accountCache.withLock({ $0 }), ContinuousClock.now < cached.expiresAt {
            return cached.account
        }
        return try await account()
    }

    func control(for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl? {
        let generation = cancellationGeneration
        let fetch = try await recordFetcher(for: account)
        try checkCancellation(generation)
        do {
            let record = try await fetchOptionalRecord(
                controlID(account), desiredKeys: Self.controlKeys, fetch: fetch
            )
            try checkCancellation(generation)
            return try record.map { try decodeControl($0, account: account) }
        } catch {
            try checkCancellation(generation)
            // The module still requires explicit recovery for an established
            // collection. After retirement, absence permits its fresh candidate.
            if Self.hasCode(error, .zoneNotFound) || Self.hasCode(error, .userDeletedZone) { return nil }
            throw Self.failure(error)
        }
    }

    func createControl(
        _ candidate: ClipboardSyncControl, for account: ClipboardSyncAccount
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account, requireFreshAccount: true)
        try checkCancellation(generation)
        guard candidate.accountID == account.identifier, candidate.serverToken == nil,
              candidate.phase == "active", candidate.keyCheck.count == 32
        else { throw ClipboardSyncServiceError.corruptData }
        do {
            try await ensureZone(zoneID(account), database: database)
            try checkCancellation(generation)
            if let current = try await control(for: account) {
                try checkCancellation(generation)
                return current
            }
            try checkCancellation(generation)
            let record = try controlRecord(candidate, account: account)
            let saved = try await saveAtomically([record], database: database)
            try checkCancellation(generation)
            guard let authoritative = saved[record.recordID] else {
                throw ClipboardSyncServiceError.corruptData
            }
            return try decodeControl(authoritative, account: account)
        } catch {
            // A conflicting initializer or a lost successful response chooses
            // the server's immutable key identity, never the local candidate.
            try checkCancellation(generation)
            let mapped = Self.failure(error)
            if let identityFailure = mapped as? ClipboardSyncServiceError,
               identityFailure == .accountChanged || identityFailure == .corruptData {
                throw identityFailure
            }
            if let authoritative = try? await control(for: account) {
                try checkCancellation(generation)
                return authoritative
            }
            try checkCancellation(generation)
            throw mapped
        }
    }

    func changes(
        for account: ClipboardSyncAccount, control: ClipboardSyncControl, cursor: Data?
    ) async throws -> ClipboardSyncChanges {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account)
        try checkCancellation(generation)
        try validateControl(control, account: account)
        let token = try cursor.map(Self.decodeChangeToken)
        let fetched: NativeChanges
        do {
            fetched = try await fetchChanges(
                zoneID(account), token: token, database: database
            )
        } catch {
            try checkCancellation(generation)
            guard Self.hasCode(error, .changeTokenExpired) else {
                throw Self.failure(error)
            }
            // The module's durable inbox makes a full replay safe; an expired
            // provider cursor is not a reason to discard locally retained data.
            do {
                fetched = try await fetchChanges(
                    zoneID(account), token: nil, database: database
                )
            } catch {
                try checkCancellation(generation)
                throw Self.failure(error)
            }
        }
        try checkCancellation(generation)
        guard fetched.deletedRecordIDs.allSatisfy({ Self.ownsZone($0.zoneID, account: account) }) else {
            throw ClipboardSyncServiceError.accountChanged
        }
        guard !fetched.deletedRecordIDs.contains(where: { Self.sameRecord($0, controlID(account), account: account) }) else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        // A retained zone includes deletion history from completed resets. A
        // content deletion is not the loss of the permanent authority record.
        var requiresAuthorityRefresh = !fetched.deletedRecordIDs.isEmpty
        var records: [ClipboardSyncRemoteRecord] = []
        for record in fetched.records {
            guard Self.ownsZone(record.recordID.zoneID, account: account) else {
                throw ClipboardSyncServiceError.accountChanged
            }
            switch record.recordType {
            case Self.objectType:
                let remote = try decodeMetadata(record)
                if remote.epoch == control.epoch, remote.keyID == control.keyID {
                    records.append(remote)
                }
            case Self.controlType:
                let observed = try decodeControl(record, account: account)
                if observed.epoch != control.epoch || observed.keyID != control.keyID || observed.phase != "active" {
                    requiresAuthorityRefresh = true
                }
            case Self.chunkType:
                // Unpublished immutable chunks are not complete history.
                break
            default:
                throw ClipboardSyncServiceError.unsupportedVersion
            }
        }
        if requiresAuthorityRefresh {
            let authoritative = try await self.control(for: account)
            try checkCancellation(generation)
            guard let authoritative, authoritative.epoch == control.epoch,
                  authoritative.keyID == control.keyID, authoritative.keyCheck == control.keyCheck,
                  authoritative.phase == "active" else { throw ClipboardSyncServiceError.missingRemoteState }
        }
        return ClipboardSyncChanges(
            records: records.sorted { $0.recordID < $1.recordID },
            cursor: try NSKeyedArchiver.archivedData(
                withRootObject: fetched.token, requiringSecureCoding: true
            ),
            hasMore: fetched.moreComing
        )
    }

    func download(
        _ record: ClipboardSyncRemoteRecord, for account: ClipboardSyncAccount
    ) async throws -> [Data] {
        let generation = cancellationGeneration
        let fetch = try await recordFetcher(for: account)
        try checkCancellation(generation)
        try validateMetadata(record)
        var chunks: [Data] = []
        var byteCount: Int64 = 0
        var digest = SHA256()
        let estimatedChunkBytes = Self.estimatedChunkBytes(for: record)
        let indexBatches = Self.indexBatches(
            Array(0..<record.chunkCount),
            estimatedBytesPerItem: estimatedChunkBytes,
            maxRecords: Self.maxBatchRecords,
            maxBytes: Self.maxBatchAssetBytes
        )
        for batchIndices in indexBatches {
            try checkCancellation(generation)
            let ids = batchIndices.map { chunkID(record, index: $0, account: account) }
            let fetched: [CKRecord.ID: Result<CKRecord, Error>]
            do {
                fetched = try await fetchRecordsAdaptive(
                    ids,
                    desiredKeys: Self.chunkMetadataKeys + ["asset"],
                    fetch: fetch,
                    generation: generation
                )
            } catch {
                try checkCancellation(generation)
                throw Self.failure(error)
            }
            try checkCancellation(generation)
            for (offset, index) in batchIndices.enumerated() {
                let id = ids[offset]
                guard let result = fetched[id] else { throw ClipboardSyncServiceError.corruptData }
                let chunk = try Self.requiredChunk(result)
                try Self.validateChunk(chunk, remote: record, index: index)
                guard let asset = chunk["asset"] as? CKAsset, let url = asset.fileURL else {
                    throw ClipboardSyncServiceError.corruptData
                }
                let data: Data
                do { data = try Data(contentsOf: url) }
                catch { throw ClipboardSyncServiceError.localStorage }
                guard chunk["chunkDigest"] as? Data == Data(SHA256.hash(data: data)) else {
                    throw ClipboardSyncServiceError.corruptData
                }
                let addition = byteCount.addingReportingOverflow(Int64(data.count))
                guard !addition.overflow, addition.partialValue <= record.encryptedByteCount else {
                    throw ClipboardSyncServiceError.corruptData
                }
                byteCount = addition.partialValue
                digest.update(data: data)
                chunks.append(data)
            }
        }
        guard byteCount == record.encryptedByteCount, Data(digest.finalize()) == record.digest else {
            throw ClipboardSyncServiceError.corruptData
        }
        return chunks
    }

    func downloadMany(
        _ records: [ClipboardSyncRemoteRecord], for account: ClipboardSyncAccount
    ) async throws -> [String: Result<[Data], Error>] {
        guard !records.isEmpty else { return [:] }
        let generation = cancellationGeneration
        let fetch = try await recordFetcher(for: account)
        try checkCancellation(generation)

        var output: [String: Result<[Data], Error>] = [:]
        output.reserveCapacity(records.count)
        var validRecords: [ClipboardSyncRemoteRecord] = []
        var seenRecordIDs: [String: ClipboardSyncRemoteRecord] = [:]

        for record in records {
            if let existing = seenRecordIDs[record.recordID] {
                if existing != record {
                    output[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                }
                continue
            }
            do {
                try validateMetadata(record)
                seenRecordIDs[record.recordID] = record
                validRecords.append(record)
            } catch {
                output[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
            }
        }
        validRecords.removeAll { output[$0.recordID] != nil }
        guard !validRecords.isEmpty else { return output }

        var targetsByChunkID: [CKRecord.ID: [(record: ClipboardSyncRemoteRecord, index: Int)]] = [:]
        var batches: [[CKRecord.ID]] = []
        var currentBatch: [CKRecord.ID] = []
        var currentBytes: Int64 = 0
        var scheduledChunkIDs: Set<CKRecord.ID> = []

        for record in validRecords {
            let chunkBytes = Self.estimatedChunkBytes(for: record)
            for index in 0..<record.chunkCount {
                let id = chunkID(record, index: index, account: account)
                targetsByChunkID[id, default: []].append((record: record, index: index))
                if scheduledChunkIDs.insert(id).inserted {
                    if !currentBatch.isEmpty && (
                        currentBatch.count >= Self.maxBatchRecords ||
                        currentBytes + chunkBytes > Self.maxBatchAssetBytes
                    ) {
                        batches.append(currentBatch)
                        currentBatch = []
                        currentBytes = 0
                    }
                    currentBatch.append(id)
                    currentBytes += chunkBytes
                }
            }
        }
        if !currentBatch.isEmpty {
            batches.append(currentBatch)
        }

        var chunksByRecordID: [String: [Int: Data]] = [:]
        chunksByRecordID.reserveCapacity(validRecords.count)
        let desiredKeys = Self.chunkMetadataKeys + ["asset"]

        do {
            if batches.count == 1 {
                let batch = batches[0]
                let fetched = try await fetchRecordsAdaptive(
                    batch,
                    desiredKeys: desiredKeys,
                    fetch: fetch,
                    generation: generation
                )
                try checkCancellation(generation)
                try Self.absorbDownloadBatch(
                    batch,
                    fetched: fetched,
                    targetsByChunkID: targetsByChunkID,
                    output: &output,
                    chunksByRecordID: &chunksByRecordID
                )
            } else {
                try await withThrowingTaskGroup(
                    of: ([CKRecord.ID], [CKRecord.ID: Result<CKRecord, Error>]).self
                ) { group in
                    var nextIndex = 0
                    let initialCount = min(Self.maxConcurrentDownloadBatches, batches.count)
                    for _ in 0..<initialCount {
                        let batch = batches[nextIndex]
                        nextIndex += 1
                        group.addTask {
                            let fetched = try await self.fetchRecordsAdaptive(
                                batch,
                                desiredKeys: desiredKeys,
                                fetch: fetch,
                                generation: generation
                            )
                            return (batch, fetched)
                        }
                    }
                    while let (batch, fetched) = try await group.next() {
                        try checkCancellation(generation)
                        try Self.absorbDownloadBatch(
                            batch,
                            fetched: fetched,
                            targetsByChunkID: targetsByChunkID,
                            output: &output,
                            chunksByRecordID: &chunksByRecordID
                        )
                        if nextIndex < batches.count {
                            let nextBatch = batches[nextIndex]
                            nextIndex += 1
                            group.addTask {
                                let fetched = try await self.fetchRecordsAdaptive(
                                    nextBatch,
                                    desiredKeys: desiredKeys,
                                    fetch: fetch,
                                    generation: generation
                                )
                                return (nextBatch, fetched)
                            }
                        }
                    }
                }
            }
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
        try checkCancellation(generation)

        for record in validRecords where output[record.recordID] == nil {
            guard let recordChunks = chunksByRecordID.removeValue(forKey: record.recordID),
                  recordChunks.count == record.chunkCount else {
                output[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                continue
            }
            var ordered: [Data] = []
            ordered.reserveCapacity(record.chunkCount)
            var byteCount: Int64 = 0
            var digest = SHA256()
            var valid = true
            for index in 0..<record.chunkCount {
                guard let data = recordChunks[index] else {
                    valid = false
                    break
                }
                let addition = byteCount.addingReportingOverflow(Int64(data.count))
                guard !addition.overflow, addition.partialValue <= record.encryptedByteCount else {
                    valid = false
                    break
                }
                byteCount = addition.partialValue
                digest.update(data: data)
                ordered.append(data)
            }
            if valid && byteCount == record.encryptedByteCount && Data(digest.finalize()) == record.digest {
                output[record.recordID] = .success(ordered)
            } else {
                output[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
            }
        }
        return output
    }

    func commit(
        _ upload: ClipboardSyncUpload,
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account)
        try checkCancellation(generation)
        try validateControl(control, account: account)
        try validateUpload(upload, control: control)
        do {
            if let completed = try await completedCommit(
                upload.record, account: account, database: database
            ) {
                try checkCancellation(generation)
                return completed
            }
            try checkCancellation(generation)
            let staging = try makeStagingDirectory()
            defer { try? FileManager.default.removeItem(at: staging) }
            let result = try await commitReconciledUpload(
                upload,
                control: control,
                account: account,
                database: database,
                staging: staging,
                generation: generation
            )
            try checkCancellation(generation)
            return result
        } catch {
            try checkCancellation(generation)
            let mapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(mapped) {
                throw mapped
            }
            if let completed = try? await completedCommit(
                upload.record, account: account, database: database
            ) {
                try checkCancellation(generation)
                return completed
            }
            try checkCancellation(generation)
            throw mapped
        }
    }

    func commitMany(
        _ uploads: [ClipboardSyncUpload],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account)
        try checkCancellation(generation)
        try validateControl(control, account: account)
        guard !uploads.isEmpty else { return control }

        var seenRecordIDs: Set<String> = []
        var seenOperationIDs: Set<UUID> = []
        for upload in uploads {
            try validateUpload(upload, control: control)
            guard seenRecordIDs.insert(upload.record.recordID).inserted,
                  seenOperationIDs.insert(upload.record.operationID).inserted else {
                throw ClipboardSyncServiceError.corruptData
            }
        }

        let staging = try makeStagingDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }

        var currentControl = control
        var pendingGroup: [ClipboardSyncUpload] = []
        var pendingRecordCount = 0
        var pendingAssetBytes: Int64 = 0

        for upload in uploads {
            try checkCancellation(generation)
            let uploadRecordCount = upload.chunks.count + 1
            let uploadAssetBytes = upload.record.encryptedByteCount
            if uploadRecordCount <= Self.maxContentBatchRecords && uploadAssetBytes <= Self.maxBatchAssetBytes {
                if !pendingGroup.isEmpty && (
                    pendingRecordCount + uploadRecordCount > Self.maxContentBatchRecords ||
                    pendingAssetBytes + uploadAssetBytes > Self.maxBatchAssetBytes
                ) {
                    currentControl = try await commitUploadGroup(
                        pendingGroup,
                        control: currentControl,
                        account: account,
                        database: database,
                        staging: staging,
                        generation: generation
                    )
                    pendingGroup.removeAll(keepingCapacity: true)
                    pendingRecordCount = 0
                    pendingAssetBytes = 0
                }
                pendingGroup.append(upload)
                pendingRecordCount += uploadRecordCount
                pendingAssetBytes += uploadAssetBytes
            } else {
                if !pendingGroup.isEmpty {
                    currentControl = try await commitUploadGroup(
                        pendingGroup,
                        control: currentControl,
                        account: account,
                        database: database,
                        staging: staging,
                        generation: generation
                    )
                    pendingGroup.removeAll(keepingCapacity: true)
                    pendingRecordCount = 0
                    pendingAssetBytes = 0
                }
                currentControl = try await commitLargeInlineUpload(
                    upload,
                    control: currentControl,
                    account: account,
                    database: database,
                    staging: staging,
                    generation: generation
                )
            }
        }
        if !pendingGroup.isEmpty {
            currentControl = try await commitUploadGroup(
                pendingGroup,
                control: currentControl,
                account: account,
                database: database,
                staging: staging,
                generation: generation
            )
        }
        try checkCancellation(generation)
        return currentControl
    }

    func transition(_ control: ClipboardSyncControl, to phase: String, epoch: UUID,
                    for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account, requireFreshAccount: true)
        try checkCancellation(generation)
        let allowed = (control.phase == "active" && phase == "resetting" && epoch != control.epoch)
            || (control.phase == "resetting" && phase == "stopped" && epoch == control.epoch)
            || (control.phase == "stopped" && phase == "active" && epoch != control.epoch)
        guard allowed, control.accountID == account.identifier, control.serverToken != nil else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        let next = ClipboardSyncControl(accountID: control.accountID, keyID: control.keyID,
            keyCheck: control.keyCheck, epoch: epoch, phase: phase, serverToken: control.serverToken)
        do {
            let record = try controlRecord(next, account: account)
            let saved = try await saveAtomically([record], database: database)
            try checkCancellation(generation)
            guard let result = saved[record.recordID] else { throw ClipboardSyncServiceError.corruptData }
            return try decodeControl(result, account: account)
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func rotateStoppedControl(_ control: ClipboardSyncControl, keyID: UUID, keyCheck: Data, epoch: UUID,
                              for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account, requireFreshAccount: true)
        try checkCancellation(generation)
        guard control.phase == "stopped",
              control.accountID == account.identifier,
              control.serverToken != nil,
              keyID != control.keyID,
              keyCheck.count == 32,
              epoch != control.epoch
        else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        let next = ClipboardSyncControl(accountID: control.accountID, keyID: keyID,
            keyCheck: keyCheck, epoch: epoch, phase: "active", serverToken: control.serverToken)
        do {
            let record = try controlRecord(next, account: account)
            let saved = try await saveAtomically([record], database: database)
            try checkCancellation(generation)
            guard let result = saved[record.recordID] else { throw ClipboardSyncServiceError.corruptData }
            return try decodeControl(result, account: account)
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func clearPage(for account: ClipboardSyncAccount, control: ClipboardSyncControl,
                   cursor: Data?) async throws -> ClipboardSyncCleanupPage {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account, requireFreshAccount: true)
        try checkCancellation(generation)
        do {
            guard let current = try await self.control(for: account), current.phase == "resetting",
                  control.phase == "resetting", current.epoch == control.epoch,
                  current.keyID == control.keyID, current.keyCheck == control.keyCheck else {
                throw ClipboardSyncServiceError.missingRemoteState
            }
            try checkCancellation(generation)
            let fetched: NativeChanges
            do {
                fetched = try await fetchChanges(zoneID(account), token: try cursor.map(Self.decodeChangeToken), database: database)
            } catch {
                try checkCancellation(generation)
                guard Self.hasCode(error, .changeTokenExpired) else { throw error }
                fetched = try await fetchChanges(zoneID(account), token: nil, database: database)
            }
            try checkCancellation(generation)
            var ids: [CKRecord.ID] = []
            for record in fetched.records {
                guard Self.ownsZone(record.recordID.zoneID, account: account) else { throw ClipboardSyncServiceError.accountChanged }
                switch record.recordType {
                case Self.controlType:
                    _ = try decodeControl(record, account: account)
                case Self.objectType:
                    let metadata = try decodeMetadata(record)
                    guard metadata.epoch != current.epoch else { throw ClipboardSyncServiceError.corruptData }
                    ids.append(record.recordID)
                case Self.chunkType:
                    guard let value = record["epoch"] as? String, let epoch = UUID(uuidString: value), epoch != current.epoch,
                          let operation = record["operationID"] as? String, let operationID = UUID(uuidString: operation),
                          let key = record["keyID"] as? String, UUID(uuidString: key) != nil,
                          let index = record["chunkIndex"] as? NSNumber, index.intValue >= 0,
                          record.recordID.recordName == "chunk.\(operationID.uuidString.lowercased()).\(index.intValue)",
                          (record["chunkDigest"] as? Data)?.count == 32 else { throw ClipboardSyncServiceError.corruptData }
                    ids.append(record.recordID)
                default: throw ClipboardSyncServiceError.unsupportedVersion
                }
            }
            if !ids.isEmpty {
                var live: [CKRecord.ID: Result<CKRecord, Error>] = [:]
                live.reserveCapacity(ids.count)
                for start in stride(from: 0, to: ids.count, by: Self.maxBatchRecords) {
                    try checkCancellation(generation)
                    let end = min(start + Self.maxBatchRecords, ids.count)
                    let batchIDs = Array(ids[start..<end])
                    let fetchedLive = try await fetchRecordsAdaptive(
                        batchIDs,
                        desiredKeys: Self.metadataKeys,
                        database: database,
                        generation: generation
                    )
                    for (id, result) in fetchedLive {
                        live[id] = result
                    }
                }
                try checkCancellation(generation)
                ids = try ids.filter { id in
                    guard let result = live[id] else { throw ClipboardSyncServiceError.corruptData }
                    switch result {
                    case .success: return true
                    case .failure(let error):
                        if Self.hasCode(error, .unknownItem) { return false }
                        throw error
                    }
                }
            }
            var advanced = current
            if !ids.isEmpty {
                for start in stride(from: 0, to: ids.count, by: Self.maxContentBatchRecords) {
                    try checkCancellation(generation)
                    let end = min(start + Self.maxContentBatchRecords, ids.count)
                    let batchIDs = Array(ids[start..<end])
                    advanced = try await deleteBatchAdaptive(
                        batchIDs,
                        control: advanced,
                        account: account,
                        database: database,
                        generation: generation,
                        requireActivePhase: false
                    )
                    try checkCancellation(generation)
                }
            }
            let token = try NSKeyedArchiver.archivedData(withRootObject: fetched.token, requiringSecureCoding: true)
            return ClipboardSyncCleanupPage(control: advanced, cursor: token, deletedRecordCount: ids.count,
                hasMore: fetched.moreComing || !ids.isEmpty)
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func purge(_ record: ClipboardSyncRemoteRecord, for account: ClipboardSyncAccount,
               control: ClipboardSyncControl) async throws -> ClipboardSyncControl {
        try await purgeMany([record], for: account, control: control)
    }

    func purgeMany(
        _ records: [ClipboardSyncRemoteRecord],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account)
        try checkCancellation(generation)
        try validateControl(control, account: account)
        guard !records.isEmpty else { return control }

        var seenRecordIDs: Set<String> = []
        var seenOperationIDs: Set<UUID> = []
        var totalChunks = 0
        for record in records {
            try validateMetadata(record)
            guard record.epoch == control.epoch, record.keyID == control.keyID,
                  seenRecordIDs.insert(record.recordID).inserted,
                  seenOperationIDs.insert(record.operationID).inserted else {
                throw ClipboardSyncServiceError.corruptData
            }
            let (nextTotal, overflow) = totalChunks.addingReportingOverflow(record.chunkCount)
            guard !overflow else { throw ClipboardSyncServiceError.corruptData }
            totalChunks = nextTotal
        }

        let zone = zoneID(account)
        var chunkTargets: [(record: ClipboardSyncRemoteRecord, index: Int, id: CKRecord.ID)] = []
        chunkTargets.reserveCapacity(totalChunks)
        for record in records {
            for index in 0..<record.chunkCount {
                chunkTargets.append((
                    record: record,
                    index: index,
                    id: chunkID(record, index: index, account: account)
                ))
            }
        }

        var current = control
        do {
            // Phase 1: fetch and delete every present chunk across the wave
            // before touching any manifest record.
            var pendingChunkDeletions: [CKRecord.ID] = []
            pendingChunkDeletions.reserveCapacity(min(totalChunks, Self.maxContentBatchRecords))
            for start in stride(from: 0, to: chunkTargets.count, by: Self.maxContentBatchRecords) {
                try checkCancellation(generation)
                let end = min(start + Self.maxContentBatchRecords, chunkTargets.count)
                let slice = chunkTargets[start..<end]
                let ids = slice.map { $0.id }
                let fetched = try await fetchRecordsAdaptive(
                    ids,
                    desiredKeys: Self.chunkMetadataKeys,
                    database: database,
                    generation: generation
                )
                try checkCancellation(generation)
                var slicePresent: [CKRecord.ID] = []
                slicePresent.reserveCapacity(ids.count)
                for target in slice {
                    guard let result = fetched[target.id] else { throw ClipboardSyncServiceError.corruptData }
                    switch result {
                    case .success(let chunk):
                        try Self.validateChunk(chunk, remote: target.record, index: target.index)
                        slicePresent.append(target.id)
                    case .failure(let error):
                        guard Self.hasCode(error, .unknownItem) else { throw error }
                    }
                }
                if !pendingChunkDeletions.isEmpty &&
                    pendingChunkDeletions.count + slicePresent.count > Self.maxContentBatchRecords {
                    current = try await deleteBatchAdaptive(
                        pendingChunkDeletions,
                        control: current,
                        account: account,
                        database: database,
                        generation: generation,
                        requireActivePhase: true
                    )
                    try checkCancellation(generation)
                    pendingChunkDeletions.removeAll(keepingCapacity: true)
                }
                pendingChunkDeletions.append(contentsOf: slicePresent)
            }
            if !pendingChunkDeletions.isEmpty {
                current = try await deleteBatchAdaptive(
                    pendingChunkDeletions,
                    control: current,
                    account: account,
                    database: database,
                    generation: generation,
                    requireActivePhase: true
                )
                try checkCancellation(generation)
            }

            // Phase 2: only after all chunks in the wave are gone, fetch and
            // delete present manifest records with active control CAS.
            let manifestTargets: [(record: ClipboardSyncRemoteRecord, id: CKRecord.ID)] = records.map { record in
                (record: record, id: CKRecord.ID(recordName: record.recordID, zoneID: zone))
            }
            var pendingManifestDeletions: [CKRecord.ID] = []
            pendingManifestDeletions.reserveCapacity(min(manifestTargets.count, Self.maxContentBatchRecords))
            for start in stride(from: 0, to: manifestTargets.count, by: Self.maxContentBatchRecords) {
                try checkCancellation(generation)
                let end = min(start + Self.maxContentBatchRecords, manifestTargets.count)
                let slice = manifestTargets[start..<end]
                let ids = slice.map { $0.id }
                let fetched = try await fetchRecordsAdaptive(
                    ids,
                    desiredKeys: ["metadata"],
                    database: database,
                    generation: generation
                )
                try checkCancellation(generation)
                var slicePresent: [CKRecord.ID] = []
                slicePresent.reserveCapacity(ids.count)
                for target in slice {
                    guard let result = fetched[target.id] else { throw ClipboardSyncServiceError.corruptData }
                    switch result {
                    case .success(let manifest):
                        guard try decodeMetadata(manifest) == target.record else {
                            throw ClipboardSyncServiceError.corruptData
                        }
                        slicePresent.append(target.id)
                    case .failure(let error):
                        guard Self.hasCode(error, .unknownItem) else { throw error }
                    }
                }
                if !pendingManifestDeletions.isEmpty &&
                    pendingManifestDeletions.count + slicePresent.count > Self.maxContentBatchRecords {
                    current = try await deleteBatchAdaptive(
                        pendingManifestDeletions,
                        control: current,
                        account: account,
                        database: database,
                        generation: generation,
                        requireActivePhase: true
                    )
                    try checkCancellation(generation)
                    pendingManifestDeletions.removeAll(keepingCapacity: true)
                }
                pendingManifestDeletions.append(contentsOf: slicePresent)
            }
            if !pendingManifestDeletions.isEmpty {
                current = try await deleteBatchAdaptive(
                    pendingManifestDeletions,
                    control: current,
                    account: account,
                    database: database,
                    generation: generation,
                    requireActivePhase: true
                )
                try checkCancellation(generation)
            }
            return current
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func commitFile(_ upload: ClipboardSyncFileUpload, for account: ClipboardSyncAccount,
        control: ClipboardSyncControl, progress: @Sendable (Int64) async throws -> Void
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        let database = try await checkedDatabase(for: account)
        try checkCancellation(generation)
        try validateControl(control, account: account)
        try validateMetadata(upload.record)
        guard upload.record.epoch == control.epoch, upload.record.keyID == control.keyID else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        try await progress(0)
        do {
            if let completed = try await completedCommit(upload.record, account: account, database: database) {
                try checkCancellation(generation)
                try await progress(upload.record.encryptedByteCount)
                return completed
            }
            var current = control
            var digest = SHA256()
            var byteCount: Int64 = 0
            var staged: [StagedFileChunk] = []
            var stagedBytes: Int64 = 0

            for index in 0..<upload.record.chunkCount {
                try checkCancellation(generation)
                let bytes = try ClipboardSyncFileTransfer.readSegment(in: upload.directory, index: index)
                let chunkSize = Int64(bytes.count)
                if !staged.isEmpty && (
                    staged.count >= Self.maxContentBatchRecords ||
                    stagedBytes + chunkSize > Self.maxBatchAssetBytes
                ) {
                    current = try await flushStagedFileBatch(
                        staged,
                        upload: upload,
                        control: current,
                        account: account,
                        database: database,
                        generation: generation
                    )
                    staged.removeAll(keepingCapacity: true)
                    stagedBytes = 0
                    try checkCancellation(generation)
                    try await progress(byteCount)
                    try checkCancellation(generation)
                }
                let chunkDigest = Data(SHA256.hash(data: bytes))
                digest.update(data: bytes)
                let addition = byteCount.addingReportingOverflow(chunkSize)
                guard !addition.overflow, addition.partialValue <= upload.record.encryptedByteCount else {
                    throw ClipboardSyncServiceError.corruptData
                }
                byteCount = addition.partialValue
                staged.append(StagedFileChunk(
                    index: index,
                    id: chunkID(upload.record, index: index, account: account),
                    digest: chunkDigest,
                    url: ClipboardSyncFileTransfer.segmentURL(in: upload.directory, index: index)
                ))
                stagedBytes += chunkSize
            }
            if !staged.isEmpty {
                current = try await flushStagedFileBatch(
                    staged,
                    upload: upload,
                    control: current,
                    account: account,
                    database: database,
                    generation: generation
                )
                staged.removeAll(keepingCapacity: true)
                stagedBytes = 0
                try checkCancellation(generation)
                try await progress(byteCount)
                try checkCancellation(generation)
            }
            guard byteCount == upload.record.encryptedByteCount, Data(digest.finalize()) == upload.record.digest else {
                throw ClipboardSyncServiceError.corruptData
            }
            let manifest = CKRecord(recordType: Self.objectType,
                recordID: .init(recordName: upload.record.recordID, zoneID: zoneID(account)))
            manifest["metadata"] = try JSONEncoder().encode(upload.record) as NSData
            let completed = try await commitBatch([manifest], control: current, account: account, database: database)
            try checkCancellation(generation)
            return completed
        } catch {
            try checkCancellation(generation)
            let mapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(mapped) {
                throw mapped
            }
            if let completed = try? await completedCommit(upload.record, account: account, database: database) {
                try checkCancellation(generation)
                try await progress(upload.record.encryptedByteCount)
                try checkCancellation(generation)
                return completed
            }
            try checkCancellation(generation)
            throw mapped
        }
    }

    func downloadFileSegment(_ record: ClipboardSyncRemoteRecord, index: Int,
        for account: ClipboardSyncAccount) async throws -> Data {
        let generation = cancellationGeneration
        let fetch = try await recordFetcher(for: account)
        try checkCancellation(generation)
        try validateMetadata(record)
        guard index >= 0, index < record.chunkCount else { throw ClipboardSyncServiceError.corruptData }
        let id = chunkID(record, index: index, account: account)
        do {
            let results = try await fetch([id], Self.chunkMetadataKeys + ["asset"])
            try checkCancellation(generation)
            guard let result = results[id] else { throw ClipboardSyncServiceError.corruptData }
            let chunk = try Self.requiredChunk(result)
            try Self.validateChunk(chunk, remote: record, index: index)
            guard let url = (chunk["asset"] as? CKAsset)?.fileURL else {
                throw ClipboardSyncServiceError.corruptData
            }
            let bytes = try ClipboardSyncFileTransfer.readAsset(at: url)
            guard chunk["chunkDigest"] as? Data == Data(SHA256.hash(data: bytes)) else {
                throw ClipboardSyncServiceError.corruptData
            }
            try checkCancellation(generation)
            return bytes
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func downloadFileSegments(
        _ record: ClipboardSyncRemoteRecord, indices: [Int], for account: ClipboardSyncAccount
    ) async throws -> [Int: Data] {
        guard !indices.isEmpty else { return [:] }
        let generation = cancellationGeneration
        let fetch = try await recordFetcher(for: account)
        try checkCancellation(generation)
        try validateMetadata(record)

        var uniqueIndices: [Int] = []
        uniqueIndices.reserveCapacity(indices.count)
        var seen: Set<Int> = []
        for index in indices {
            guard index >= 0, index < record.chunkCount else { throw ClipboardSyncServiceError.corruptData }
            if seen.insert(index).inserted {
                uniqueIndices.append(index)
            }
        }

        let estimatedSegmentBytes = min(
            Int64(ClipboardSyncCodec.chunkByteCount),
            Self.estimatedChunkBytes(for: record)
        )
        let batches = Self.indexBatches(
            uniqueIndices,
            estimatedBytesPerItem: estimatedSegmentBytes,
            maxRecords: Self.maxBatchRecords,
            maxBytes: Self.maxBatchAssetBytes
        )
        var output: [Int: Data] = [:]
        output.reserveCapacity(uniqueIndices.count)

        do {
            for batchIndices in batches {
                try checkCancellation(generation)
                let ids = batchIndices.map { chunkID(record, index: $0, account: account) }
                let results = try await fetchRecordsAdaptive(
                    ids,
                    desiredKeys: Self.chunkMetadataKeys + ["asset"],
                    fetch: fetch,
                    generation: generation
                )
                try checkCancellation(generation)
                for (offset, index) in batchIndices.enumerated() {
                    let id = ids[offset]
                    guard let result = results[id] else { throw ClipboardSyncServiceError.corruptData }
                    let chunk = try Self.requiredChunk(result)
                    try Self.validateChunk(chunk, remote: record, index: index)
                    guard let url = (chunk["asset"] as? CKAsset)?.fileURL else {
                        throw ClipboardSyncServiceError.corruptData
                    }
                    let bytes = try ClipboardSyncFileTransfer.readAsset(at: url)
                    guard chunk["chunkDigest"] as? Data == Data(SHA256.hash(data: bytes)) else {
                        throw ClipboardSyncServiceError.corruptData
                    }
                    output[index] = bytes
                }
            }
            try checkCancellation(generation)
            return output
        } catch {
            try checkCancellation(generation)
            throw Self.failure(error)
        }
    }

    func cancel() {
        invalidateAccountCache()
        cancellationGeneration += 1
        for operation in operations.values { operation.cancel() }
    }

    private func ensureAccountChangeObserver() {
        guard nativeOperations == nil, accountChangeObserver == nil else { return }
        let cache = accountCache
        accountChangeObserver = AccountChangeObserver {
            cache.withLock { $0 = nil }
        }
    }

    private func invalidateAccountCache() {
        accountCache.withLock { $0 = nil }
    }

    private func checkedContainer() throws -> CKContainer {
        try Task.checkCancellation()
        try ClipboardSyncNativeConfiguration.requireCapabilities()
        if let container { return container }
        let created = CKContainer(identifier: ClipboardSyncNativeConfiguration.container)
        container = created
        return created
    }

    private func checkedDatabase(
        for expected: ClipboardSyncAccount, requireFreshAccount: Bool = false
    ) async throws -> Database {
        let generation = cancellationGeneration
        try ClipboardSyncNativeConfiguration.validate(expected)
        let observed = requireFreshAccount ? try await account() : try await cachedAccount()
        try checkCancellation(generation)
        guard observed == expected else {
            invalidateAccountCache()
            throw ClipboardSyncServiceError.accountChanged
        }
        if let nativeOperations { return Database(account: expected, add: nativeOperations.add) }
        let database = try checkedContainer().privateCloudDatabase
        return Database(account: expected, add: { database.add($0) })
    }

    private func recordFetcher(for account: ClipboardSyncAccount) async throws -> RecordFetch {
        try Task.checkCancellation()
        try ClipboardSyncNativeConfiguration.validate(account)
        if let recordReader {
            return { ids, keys in
                try Self.normalizedRecords(try await recordReader(account, ids, keys), requested: ids, account: account)
            }
        }
        // Bind once per entry point, as before, rather than repeating native
        // account discovery for every bounded batch in an ordinary download.
        let database = try await checkedDatabase(for: account)
        return { ids, keys in try await self.fetchRecords(ids, desiredKeys: keys, database: database) }
    }

    private func checkCancellation(_ generation: Int) throws {
        try Task.checkCancellation()
        guard generation == cancellationGeneration else { throw CancellationError() }
    }

    private func zoneID(_ account: ClipboardSyncAccount) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "ClipboardSyncV1-\(account.identifier)", ownerName: account.owner)
    }

    /// CloudKit accepts both names for the checked private-database owner. The
    /// concrete account identity remains part of the zone and domain authority.
    private nonisolated static func ownsZone(_ zone: CKRecordZone.ID, account: ClipboardSyncAccount) -> Bool {
        zone.zoneName == "ClipboardSyncV1-\(account.identifier)"
            && (zone.ownerName == account.owner || zone.ownerName == CKCurrentUserDefaultName)
    }

    private nonisolated static func sameRecord(_ lhs: CKRecord.ID, _ rhs: CKRecord.ID,
        account: ClipboardSyncAccount) -> Bool {
        lhs.recordName == rhs.recordName && ownsZone(lhs.zoneID, account: account) && ownsZone(rhs.zoneID, account: account)
    }

    /// Index callbacks by the requested identity, accepting only the known
    /// current-owner alias. Never rewrite a returned record's CAS system fields.
    private nonisolated static func normalizedResults<Value>(_ results: [CKRecord.ID: Value],
        requested: [CKRecord.ID], account: ClipboardSyncAccount, allowIncomplete: Bool = false) throws -> [CKRecord.ID: Value] {
        guard requested.allSatisfy({ ownsZone($0.zoneID, account: account) }) else {
            throw ClipboardSyncServiceError.accountChanged
        }
        let byName = Dictionary(grouping: requested, by: \.recordName)
        guard byName.values.allSatisfy({ $0.count == 1 }) else {
            throw ClipboardSyncServiceError.corruptData
        }
        var normalized: [CKRecord.ID: Value] = [:]
        for (id, value) in results {
            guard ownsZone(id.zoneID, account: account) else { throw ClipboardSyncServiceError.accountChanged }
            guard let target = byName[id.recordName]?.first, normalized[target] == nil else {
                throw ClipboardSyncServiceError.corruptData
            }
            normalized[target] = value
        }
        guard allowIncomplete || normalized.count == requested.count else { throw ClipboardSyncServiceError.corruptData }
        return normalized
    }

    private nonisolated static func normalizedRecords(_ results: [CKRecord.ID: Result<CKRecord, Error>],
        requested: [CKRecord.ID], account: ClipboardSyncAccount,
        allowIncomplete: Bool = false) throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        let normalized = try normalizedResults(results, requested: requested, account: account, allowIncomplete: allowIncomplete)
        for (id, result) in normalized {
            if case .success(let record) = result {
                guard ownsZone(record.recordID.zoneID, account: account) else { throw ClipboardSyncServiceError.accountChanged }
                guard sameRecord(record.recordID, id, account: account) else { throw ClipboardSyncServiceError.corruptData }
            }
        }
        return normalized
    }

    private nonisolated static func callbackFailure(_ incoming: Error, after previous: Error?) -> Error {
        guard let previous else { return incoming }
        let old = previous as? ClipboardSyncServiceError
        let new = incoming as? ClipboardSyncServiceError
        // Continue checking callback identities after an ordinary failure, and
        // never replace an already observed identity failure with later events.
        if (new == .accountChanged || new == .corruptData) && old != .accountChanged && old != .corruptData {
            return incoming
        }
        return previous
    }

    private func controlID(_ account: ClipboardSyncAccount) -> CKRecord.ID {
        CKRecord.ID(recordName: Self.controlName, zoneID: zoneID(account))
    }

    private func chunkID(
        _ record: ClipboardSyncRemoteRecord, index: Int, account: ClipboardSyncAccount
    ) -> CKRecord.ID {
        CKRecord.ID(
            recordName: "chunk.\(record.operationID.uuidString.lowercased()).\(index)",
            zoneID: zoneID(account)
        )
    }

    private func validateControl(_ control: ClipboardSyncControl, account: ClipboardSyncAccount) throws {
        guard control.accountID == account.identifier, control.phase == "active",
              control.keyCheck.count == 32, control.serverToken != nil
        else { throw ClipboardSyncServiceError.missingRemoteState }
    }

    private func validateMetadata(_ record: ClipboardSyncRemoteRecord) throws {
        guard !record.recordID.isEmpty, record.recordID.utf8.count <= 255,
              record.recordID != Self.controlName, !record.recordID.hasPrefix("chunk."),
              record.chunkCount > 0, record.encryptedByteCount > 0,
              Int64(record.chunkCount) <= record.encryptedByteCount,
              record.digest.count == 32
        else { throw ClipboardSyncServiceError.corruptData }
    }

    private func validateUpload(_ upload: ClipboardSyncUpload, control: ClipboardSyncControl) throws {
        try validateMetadata(upload.record)
        guard upload.record.epoch == control.epoch, upload.record.keyID == control.keyID,
              upload.chunks.count == upload.record.chunkCount
        else { throw ClipboardSyncServiceError.corruptData }
        var digest = SHA256()
        var count: Int64 = 0
        for chunk in upload.chunks {
            // The domain codec produces 4 MiB units. This provider guard is
            // per asset, not an application-level maximum object size.
            guard !chunk.isEmpty, chunk.count <= 50_000_000 else {
                throw ClipboardSyncServiceError.corruptData
            }
            let addition = count.addingReportingOverflow(Int64(chunk.count))
            guard !addition.overflow else { throw ClipboardSyncServiceError.corruptData }
            count = addition.partialValue
            digest.update(data: chunk)
        }
        guard count == upload.record.encryptedByteCount,
              Data(digest.finalize()) == upload.record.digest
        else { throw ClipboardSyncServiceError.corruptData }
    }

    private nonisolated static func validateChunk(_ chunk: CKRecord, remote: ClipboardSyncRemoteRecord, index: Int) throws {
        guard chunk.recordType == Self.chunkType,
              chunk["operationID"] as? String == remote.operationID.uuidString,
              chunk["epoch"] as? String == remote.epoch.uuidString,
              chunk["keyID"] as? String == remote.keyID.uuidString,
              (chunk["chunkIndex"] as? NSNumber)?.intValue == index,
              (chunk["chunkDigest"] as? Data)?.count == 32
        else { throw ClipboardSyncServiceError.corruptData }
    }

    private func decodeMetadata(_ record: CKRecord) throws -> ClipboardSyncRemoteRecord {
        guard record.recordType == Self.objectType, let data = record["metadata"] as? Data else {
            throw ClipboardSyncServiceError.corruptData
        }
        let metadata: ClipboardSyncRemoteRecord
        do { metadata = try JSONDecoder().decode(ClipboardSyncRemoteRecord.self, from: data) }
        catch { throw ClipboardSyncServiceError.unsupportedVersion }
        try validateMetadata(metadata)
        guard metadata.recordID == record.recordID.recordName else {
            throw ClipboardSyncServiceError.corruptData
        }
        return metadata
    }

    private func decodeControl(_ record: CKRecord, account: ClipboardSyncAccount) throws -> ClipboardSyncControl {
        guard record.recordType == Self.controlType, Self.sameRecord(record.recordID, controlID(account), account: account),
              record["accountID"] as? String == account.identifier,
              let protocolVersion = record["protocolVersion"] as? NSNumber else {
            throw ClipboardSyncServiceError.corruptData
        }
        guard protocolVersion == 1 else { throw ClipboardSyncServiceError.unsupportedVersion }
        guard let key = record["keyID"] as? String, let keyID = UUID(uuidString: key),
              let keyCheck = record["keyCheck"] as? Data, keyCheck.count == 32,
              let epochValue = record["epoch"] as? String, let epoch = UUID(uuidString: epochValue),
              let phase = record["phase"] as? String,
              ["active", "resetting", "stopped"].contains(phase)
        else { throw ClipboardSyncServiceError.corruptData }
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return ClipboardSyncControl(
            accountID: account.identifier, keyID: keyID, keyCheck: keyCheck,
            epoch: epoch, phase: phase, serverToken: archiver.encodedData
        )
    }

    private func controlRecord(_ control: ClipboardSyncControl, account: ClipboardSyncAccount) throws -> CKRecord {
        let record: CKRecord
        if let token = control.serverToken {
            let unarchiver = try NSKeyedUnarchiver(forReadingFrom: token)
            unarchiver.requiresSecureCoding = true
            defer { unarchiver.finishDecoding() }
            guard let decoded = CKRecord(coder: unarchiver),
                  Self.sameRecord(decoded.recordID, controlID(account), account: account), decoded.recordType == Self.controlType
            else { throw ClipboardSyncServiceError.corruptData }
            record = decoded
        } else {
            record = CKRecord(recordType: Self.controlType, recordID: controlID(account))
        }
        record["protocolVersion"] = 1 as NSNumber
        record["accountID"] = account.identifier as NSString
        record["keyID"] = control.keyID.uuidString as NSString
        record["keyCheck"] = control.keyCheck as NSData
        record["epoch"] = control.epoch.uuidString as NSString
        record["phase"] = control.phase as NSString
        record["commitMarker"] = UUID().uuidString as NSString
        return record
    }

    private func commitUploadGroup(
        _ group: [ClipboardSyncUpload],
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        staging: URL,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        let prepared = try group.map { try prepareInlineUpload($0, account: account, staging: staging) }
        do {
            let committed = try await commitPreparedGroupAdaptive(
                prepared,
                control: control,
                account: account,
                database: database,
                generation: generation
            )
            try checkCancellation(generation)
            return committed
        } catch {
            try checkCancellation(generation)
            let mapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(mapped) {
                throw mapped
            }
            return try await reconcileFailedUploadGroup(
                group,
                initialControl: control,
                mappedError: mapped,
                account: account,
                database: database,
                staging: staging,
                generation: generation
            )
        }
    }

    private func commitPreparedGroupAdaptive(
        _ prepared: [PreparedInlineUpload],
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        guard !prepared.isEmpty else { return control }
        try checkCancellation(generation)
        let allRecords = prepared.flatMap { $0.chunkRecords + [$0.manifestRecord] }
        do {
            return try await commitBatch(
                allRecords,
                control: control,
                account: account,
                database: database,
                allowLimitSplit: allRecords.count > 1
            )
        } catch AdaptiveBatchSignal.limitExceeded {
            try checkCancellation(generation)
            if prepared.count > 1 {
                let mid = prepared.count / 2
                let nextControl = try await commitPreparedGroupAdaptive(
                    Array(prepared[..<mid]),
                    control: control,
                    account: account,
                    database: database,
                    generation: generation
                )
                return try await commitPreparedGroupAdaptive(
                    Array(prepared[mid...]),
                    control: nextControl,
                    account: account,
                    database: database,
                    generation: generation
                )
            }
            guard let single = prepared.first else { return control }
            var current = control
            if !single.chunkRecords.isEmpty {
                current = try await commitBatchAdaptive(
                    single.chunkRecords,
                    control: current,
                    account: account,
                    database: database,
                    generation: generation
                )
            }
            return try await commitBatch(
                [single.manifestRecord],
                control: current,
                account: account,
                database: database,
                allowLimitSplit: false
            )
        }
    }

    private func commitLargeInlineUpload(
        _ upload: ClipboardSyncUpload,
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        staging: URL,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        var currentControl = control
        do {
            let chunkBatches = Self.chunkBatches(
                for: upload.chunks,
                maxRecords: Self.maxContentBatchRecords,
                maxBytes: Self.maxBatchAssetBytes
            )
            let manifest = try manifestRecord(upload.record, account: account)
            for (batchOffset, range) in chunkBatches.enumerated() {
                try checkCancellation(generation)
                let chunkRecords = try range.map { index in
                    try buildChunkRecord(
                        upload.chunks[index],
                        remote: upload.record,
                        index: index,
                        account: account,
                        staging: staging,
                        filePrefix: "direct-\(upload.record.operationID.uuidString)"
                    )
                }
                let isLastBatch = batchOffset == chunkBatches.count - 1
                if isLastBatch && chunkRecords.count + 1 <= Self.maxContentBatchRecords {
                    do {
                        currentControl = try await commitBatch(
                            chunkRecords + [manifest],
                            control: currentControl,
                            account: account,
                            database: database,
                            allowLimitSplit: true
                        )
                    } catch AdaptiveBatchSignal.limitExceeded {
                        try checkCancellation(generation)
                        currentControl = try await commitBatchAdaptive(
                            chunkRecords,
                            control: currentControl,
                            account: account,
                            database: database,
                            generation: generation
                        )
                        currentControl = try await commitBatch(
                            [manifest],
                            control: currentControl,
                            account: account,
                            database: database,
                            allowLimitSplit: false
                        )
                    }
                    try checkCancellation(generation)
                    return currentControl
                } else {
                    currentControl = try await commitBatchAdaptive(
                        chunkRecords,
                        control: currentControl,
                        account: account,
                        database: database,
                        generation: generation
                    )
                    try checkCancellation(generation)
                }
            }
            let result = try await commitBatch(
                [manifest],
                control: currentControl,
                account: account,
                database: database,
                allowLimitSplit: false
            )
            try checkCancellation(generation)
            return result
        } catch {
            try checkCancellation(generation)
            let mapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(mapped) {
                throw mapped
            }
            if let completed = try? await completedCommit(
                upload.record, account: account, database: database
            ) {
                try checkCancellation(generation)
                return completed
            }
            try checkCancellation(generation)
            if mapped as? ClipboardSyncServiceError == .conflict,
               let authoritative = try? await self.control(for: account),
               authoritative.epoch == currentControl.epoch,
               authoritative.keyID == currentControl.keyID,
               authoritative.phase == "active",
               authoritative.serverToken == currentControl.serverToken {
                try checkCancellation(generation)
                do {
                    return try await commitReconciledUpload(
                        upload,
                        control: authoritative,
                        account: account,
                        database: database,
                        staging: staging,
                        generation: generation
                    )
                } catch {
                    try checkCancellation(generation)
                    let reconciledMapped = Self.failure(error)
                    if Self.blocksCompletedCommitRecovery(reconciledMapped) {
                        throw reconciledMapped
                    }
                    if let completed = try? await completedCommit(
                        upload.record, account: account, database: database
                    ) {
                        try checkCancellation(generation)
                        return completed
                    }
                    try checkCancellation(generation)
                    throw reconciledMapped
                }
            }
            try checkCancellation(generation)
            throw mapped
        }
    }

    private func reconcileFailedUploadGroup(
        _ group: [ClipboardSyncUpload],
        initialControl: ClipboardSyncControl,
        mappedError: Error,
        account: ClipboardSyncAccount,
        database: Database,
        staging: URL,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        let manifestIDs = group.map {
            CKRecord.ID(recordName: $0.record.recordID, zoneID: zoneID(account))
        }
        let manifests: [CKRecord.ID: Result<CKRecord, Error>]
        do {
            manifests = try await fetchRecordsAdaptive(
                manifestIDs,
                desiredKeys: ["metadata"],
                database: database,
                generation: generation
            )
        } catch {
            try checkCancellation(generation)
            let fetchMapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(fetchMapped) {
                throw fetchMapped
            }
            throw mappedError
        }
        try checkCancellation(generation)
        var remaining: [ClipboardSyncUpload] = []
        for (offset, upload) in group.enumerated() {
            guard let result = manifests[manifestIDs[offset]] else {
                throw ClipboardSyncServiceError.corruptData
            }
            switch result {
            case .success(let record):
                guard try decodeMetadata(record) == upload.record else {
                    throw ClipboardSyncServiceError.corruptData
                }
            case .failure(let error):
                if Self.hasCode(error, .unknownItem) {
                    remaining.append(upload)
                } else {
                    let itemMapped = Self.failure(error)
                    if Self.blocksCompletedCommitRecovery(itemMapped) {
                        throw itemMapped
                    }
                    throw mappedError
                }
            }
        }
        let authoritative: ClipboardSyncControl?
        do {
            authoritative = try await self.control(for: account)
        } catch {
            try checkCancellation(generation)
            let controlMapped = Self.failure(error)
            if Self.blocksCompletedCommitRecovery(controlMapped) {
                throw controlMapped
            }
            throw mappedError
        }
        try checkCancellation(generation)
        if remaining.isEmpty {
            guard let current = authoritative,
                  current.epoch == initialControl.epoch,
                  current.keyID == initialControl.keyID,
                  current.phase == "active" else {
                throw ClipboardSyncServiceError.missingRemoteState
            }
            return current
        }
        guard mappedError as? ClipboardSyncServiceError == .conflict,
              let current = authoritative,
              current.epoch == initialControl.epoch,
              current.keyID == initialControl.keyID,
              current.phase == "active",
              current.serverToken == initialControl.serverToken else {
            throw mappedError
        }
        var advanced = current
        for upload in remaining {
            do {
                advanced = try await commitReconciledUpload(
                    upload,
                    control: advanced,
                    account: account,
                    database: database,
                    staging: staging,
                    generation: generation
                )
            } catch {
                try checkCancellation(generation)
                let reconciledMapped = Self.failure(error)
                if Self.blocksCompletedCommitRecovery(reconciledMapped) {
                    throw reconciledMapped
                }
                if let completed = try? await completedCommit(
                    upload.record, account: account, database: database
                ) {
                    try checkCancellation(generation)
                    advanced = completed
                    continue
                }
                try checkCancellation(generation)
                throw reconciledMapped
            }
        }
        return advanced
    }

    private func commitReconciledUpload(
        _ upload: ClipboardSyncUpload,
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        staging: URL,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        var currentControl = control
        let chunkBatches = Self.chunkBatches(
            for: upload.chunks,
            maxRecords: Self.maxContentBatchRecords,
            maxBytes: Self.maxBatchAssetBytes
        )
        let prefix = "reconcile-\(UUID().uuidString)"
        for range in chunkBatches {
            try checkCancellation(generation)
            let ids = range.map { chunkID(upload.record, index: $0, account: account) }
            let previous = try await fetchRecordsAdaptive(
                ids,
                desiredKeys: Self.chunkMetadataKeys,
                database: database,
                generation: generation
            )
            try checkCancellation(generation)
            var pending: [CKRecord] = []
            for (offset, index) in range.enumerated() {
                let id = ids[offset]
                let chunkDigest = Data(SHA256.hash(data: upload.chunks[index]))
                guard let existing = previous[id] else {
                    throw ClipboardSyncServiceError.corruptData
                }
                switch existing {
                case .success(let record):
                    try Self.validateChunk(record, remote: upload.record, index: index)
                    guard record["chunkDigest"] as? Data == chunkDigest else {
                        throw ClipboardSyncServiceError.corruptData
                    }
                case .failure(let error):
                    guard Self.hasCode(error, .unknownItem) else { throw error }
                    let record = try buildChunkRecord(
                        upload.chunks[index],
                        chunkDigest: chunkDigest,
                        remote: upload.record,
                        index: index,
                        account: account,
                        staging: staging,
                        filePrefix: prefix
                    )
                    pending.append(record)
                }
            }
            if !pending.isEmpty {
                currentControl = try await commitBatchAdaptive(
                    pending,
                    control: currentControl,
                    account: account,
                    database: database,
                    generation: generation
                )
                try checkCancellation(generation)
            }
        }
        let manifest = try manifestRecord(upload.record, account: account)
        let result = try await commitBatch(
            [manifest],
            control: currentControl,
            account: account,
            database: database,
            allowLimitSplit: false
        )
        try checkCancellation(generation)
        return result
    }

    private func prepareInlineUpload(
        _ upload: ClipboardSyncUpload,
        account: ClipboardSyncAccount,
        staging: URL
    ) throws -> PreparedInlineUpload {
        let prefix = "batch-\(upload.record.operationID.uuidString)"
        let chunkRecords = try (0..<upload.chunks.count).map { index in
            try buildChunkRecord(
                upload.chunks[index],
                remote: upload.record,
                index: index,
                account: account,
                staging: staging,
                filePrefix: prefix
            )
        }
        let manifest = try manifestRecord(upload.record, account: account)
        return PreparedInlineUpload(
            upload: upload,
            chunkRecords: chunkRecords,
            manifestRecord: manifest
        )
    }

    private func buildChunkRecord(
        _ data: Data,
        chunkDigest: Data? = nil,
        remote: ClipboardSyncRemoteRecord,
        index: Int,
        account: ClipboardSyncAccount,
        staging: URL,
        filePrefix: String
    ) throws -> CKRecord {
        let digest = chunkDigest ?? Data(SHA256.hash(data: data))
        let url = staging.appendingPathComponent("\(filePrefix)-\(index).ciphertext")
        do {
            try data.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path
            )
        } catch { throw ClipboardSyncServiceError.localStorage }
        let record = CKRecord(recordType: Self.chunkType, recordID: chunkID(remote, index: index, account: account))
        record["operationID"] = remote.operationID.uuidString as NSString
        record["epoch"] = remote.epoch.uuidString as NSString
        record["keyID"] = remote.keyID.uuidString as NSString
        record["chunkIndex"] = index as NSNumber
        record["chunkDigest"] = digest as NSData
        record["asset"] = CKAsset(fileURL: url)
        return record
    }

    private func manifestRecord(
        _ remote: ClipboardSyncRemoteRecord, account: ClipboardSyncAccount
    ) throws -> CKRecord {
        let manifest = CKRecord(
            recordType: Self.objectType,
            recordID: CKRecord.ID(recordName: remote.recordID, zoneID: zoneID(account))
        )
        manifest["metadata"] = try JSONEncoder().encode(remote) as NSData
        return manifest
    }

    private func commitBatch(
        _ content: [CKRecord], control: ClipboardSyncControl,
        account: ClipboardSyncAccount, database: Database,
        allowLimitSplit: Bool = false
    ) async throws -> ClipboardSyncControl {
        let generation = cancellationGeneration
        try validateControl(control, account: account)
        let fence = try controlRecord(control, account: account)
        let saved = try await saveAtomically(
            [fence] + content, database: database, allowLimitSplit: allowLimitSplit
        )
        try checkCancellation(generation)
        guard let authoritative = saved[fence.recordID] else {
            throw ClipboardSyncServiceError.corruptData
        }
        return try decodeControl(authoritative, account: account)
    }

    private func commitBatchAdaptive(
        _ content: [CKRecord],
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        guard !content.isEmpty else { return control }
        try checkCancellation(generation)
        do {
            return try await commitBatch(
                content,
                control: control,
                account: account,
                database: database,
                allowLimitSplit: content.count > 1
            )
        } catch AdaptiveBatchSignal.limitExceeded {
            try checkCancellation(generation)
            guard content.count > 1 else {
                throw ClipboardSyncServiceError.providerRejected
            }
            let mid = content.count / 2
            let nextControl = try await commitBatchAdaptive(
                Array(content[..<mid]),
                control: control,
                account: account,
                database: database,
                generation: generation
            )
            return try await commitBatchAdaptive(
                Array(content[mid...]),
                control: nextControl,
                account: account,
                database: database,
                generation: generation
            )
        }
    }

    private func deleteBatchAdaptive(
        _ ids: [CKRecord.ID],
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        generation: Int,
        requireActivePhase: Bool
    ) async throws -> ClipboardSyncControl {
        guard !ids.isEmpty else { return control }
        try checkCancellation(generation)
        if requireActivePhase {
            try validateControl(control, account: account)
        }
        do {
            let fence = try controlRecord(control, account: account)
            let saved = try await saveAtomically(
                [fence],
                deleting: ids,
                database: database,
                allowLimitSplit: ids.count > 1
            )
            try checkCancellation(generation)
            guard let authoritative = saved[fence.recordID] else {
                throw ClipboardSyncServiceError.corruptData
            }
            return try decodeControl(authoritative, account: account)
        } catch AdaptiveBatchSignal.limitExceeded {
            try checkCancellation(generation)
            guard ids.count > 1 else {
                throw ClipboardSyncServiceError.providerRejected
            }
            let mid = ids.count / 2
            let nextControl = try await deleteBatchAdaptive(
                Array(ids[..<mid]),
                control: control,
                account: account,
                database: database,
                generation: generation,
                requireActivePhase: requireActivePhase
            )
            return try await deleteBatchAdaptive(
                Array(ids[mid...]),
                control: nextControl,
                account: account,
                database: database,
                generation: generation,
                requireActivePhase: requireActivePhase
            )
        }
    }

    private func fetchRecordsAdaptive(
        _ ids: [CKRecord.ID],
        desiredKeys: [String],
        database: Database,
        generation: Int
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        try await fetchRecordsAdaptive(
            ids,
            desiredKeys: desiredKeys,
            fetch: { requested, keys in
                try await self.fetchRecords(requested, desiredKeys: keys, database: database)
            },
            generation: generation
        )
    }

    private func fetchRecordsAdaptive(
        _ ids: [CKRecord.ID],
        desiredKeys: [String],
        fetch: RecordFetch,
        generation: Int
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        guard !ids.isEmpty else { return [:] }
        try checkCancellation(generation)
        do {
            let fetched = try await fetch(ids, desiredKeys)
            try checkCancellation(generation)
            if ids.count > 1 {
                let itemErrors = fetched.values.compactMap { result -> Error? in
                    if case .failure(let error) = result { return error }
                    return nil
                }
                if itemErrors.contains(where: Self.isSplittableLimitExceeded),
                   !itemErrors.contains(where: Self.hasOtherPermanentFailure) {
                    let mid = ids.count / 2
                    let left = try await fetchRecordsAdaptive(
                        Array(ids[..<mid]),
                        desiredKeys: desiredKeys,
                        fetch: fetch,
                        generation: generation
                    )
                    let right = try await fetchRecordsAdaptive(
                        Array(ids[mid...]),
                        desiredKeys: desiredKeys,
                        fetch: fetch,
                        generation: generation
                    )
                    return left.merging(right) { _, newer in newer }
                }
            }
            return fetched
        } catch {
            try checkCancellation(generation)
            guard ids.count > 1, Self.isSplittableLimitExceeded(error) else {
                throw error
            }
            let mid = ids.count / 2
            let left = try await fetchRecordsAdaptive(
                Array(ids[..<mid]),
                desiredKeys: desiredKeys,
                fetch: fetch,
                generation: generation
            )
            let right = try await fetchRecordsAdaptive(
                Array(ids[mid...]),
                desiredKeys: desiredKeys,
                fetch: fetch,
                generation: generation
            )
            return left.merging(right) { _, newer in newer }
        }
    }

    private nonisolated static func estimatedChunkBytes(for record: ClipboardSyncRemoteRecord) -> Int64 {
        let count = Int64(max(1, record.chunkCount))
        return max(Int64(1), (record.encryptedByteCount + count - 1) / count)
    }

    private nonisolated static func indexBatches(
        _ indices: [Int],
        estimatedBytesPerItem: Int64,
        maxRecords: Int,
        maxBytes: Int64
    ) -> [[Int]] {
        guard !indices.isEmpty else { return [] }
        var batches: [[Int]] = []
        var current: [Int] = []
        var currentBytes: Int64 = 0
        for index in indices {
            if !current.isEmpty && (
                current.count >= maxRecords ||
                currentBytes + estimatedBytesPerItem > maxBytes
            ) {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(index)
            currentBytes += estimatedBytesPerItem
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    private nonisolated static func chunkBatches(
        for chunks: [Data],
        maxRecords: Int,
        maxBytes: Int64
    ) -> [Range<Int>] {
        guard !chunks.isEmpty else { return [] }
        var batches: [Range<Int>] = []
        var start = 0
        var count = 0
        var bytes: Int64 = 0
        for index in chunks.indices {
            let chunkSize = Int64(chunks[index].count)
            if count > 0 && (count >= maxRecords || bytes + chunkSize > maxBytes) {
                batches.append(start..<index)
                start = index
                count = 0
                bytes = 0
            }
            count += 1
            bytes += chunkSize
        }
        if count > 0 {
            batches.append(start..<chunks.count)
        }
        return batches
    }

    private nonisolated static func configureActiveOperation(_ operation: CKDatabaseOperation) {
        let configuration = operation.configuration ?? CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        operation.configuration = configuration
    }

    private nonisolated static func shouldInvalidateAccountCache(for error: Error) -> Bool {
        if let service = error as? ClipboardSyncServiceError {
            switch service {
            case .accountUnavailable, .accountChanged, .accessDenied, .capabilityUnavailable:
                return true
            default:
                return false
            }
        }
        guard let cloud = error as? CKError else { return false }
        let codes: [CKError.Code] = [
            .notAuthenticated, .accountTemporarilyUnavailable, .permissionFailure,
            .missingEntitlement, .badContainer, .badDatabase, .managedAccountRestricted,
        ]
        return codes.contains(where: { hasCode(cloud, $0) })
    }

    private nonisolated static func isSplittableLimitExceeded(_ error: Error) -> Bool {
        if error is AdaptiveBatchSignal { return true }
        guard hasCode(error, .limitExceeded) else { return false }
        return !hasOtherPermanentFailure(error)
    }

    private nonisolated static func isSplittableLimitExceeded(
        saveErrors: [Error], deleteErrors: [Error], operationError: Error?
    ) -> Bool {
        let allErrors = saveErrors + deleteErrors + (operationError.map { [$0] } ?? [])
        guard allErrors.contains(where: { hasCode($0, .limitExceeded) }) else { return false }
        return !allErrors.contains(where: hasOtherPermanentFailure)
    }

    private nonisolated static func hasOtherPermanentFailure(_ error: Error) -> Bool {
        if let service = error as? ClipboardSyncServiceError {
            switch service {
            case .accountChanged, .corruptData, .providerRejected, .unsupportedVersion:
                return true
            default:
                return false
            }
        }
        guard let cloud = error as? CKError else {
            if let url = error as? URLError {
                switch url.code {
                case .cancelled, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                     .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable,
                     .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                    return false
                default:
                    return true
                }
            }
            return true
        }
        if hasCode(error, .incompatibleVersion) { return true }
        if [.internalError, .serverRejectedRequest, .invalidArguments,
            .constraintViolation, .managedAccountRestricted].contains(where: { hasCode(error, $0) }) {
            return true
        }
        return cloud.partialErrorsByItemID?.values.contains(where: hasOtherPermanentFailure) ?? false
    }

    private nonisolated static func blocksCompletedCommitRecovery(_ error: Error) -> Bool {
        switch error as? ClipboardSyncServiceError {
        case .accountChanged, .corruptData, .unsupportedVersion, .providerRejected:
            return true
        default:
            return false
        }
    }

    private func completedCommit(
        _ expected: ClipboardSyncRemoteRecord, account: ClipboardSyncAccount, database: Database
    ) async throws -> ClipboardSyncControl? {
        let generation = cancellationGeneration
        let id = CKRecord.ID(recordName: expected.recordID, zoneID: zoneID(account))
        let observed = try await fetchOptionalRecord(id, desiredKeys: ["metadata"], database: database)
        try checkCancellation(generation)
        guard let record = observed else { return nil }
        guard try decodeMetadata(record) == expected else { throw ClipboardSyncServiceError.corruptData }
        let authoritative = try await control(for: account)
        try checkCancellation(generation)
        guard let current = authoritative, current.epoch == expected.epoch,
              current.keyID == expected.keyID, current.phase == "active"
        else { throw ClipboardSyncServiceError.missingRemoteState }
        return current
    }

    private func makeStagingDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnyDoorClipboardSync-\(UUID())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
            return url
        } catch { throw ClipboardSyncServiceError.localStorage }
    }

    private static func decodeChangeToken(_ data: Data) throws -> CKServerChangeToken {
        guard let token = try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: data) else {
            throw ClipboardSyncServiceError.corruptData
        }
        return token
    }

    private func fetchOptionalRecord(
        _ id: CKRecord.ID, desiredKeys: [String], database: Database
    ) async throws -> CKRecord? {
        try await fetchOptionalRecord(id, desiredKeys: desiredKeys) { ids, keys in
            try await self.fetchRecords(ids, desiredKeys: keys, database: database)
        }
    }

    private func fetchOptionalRecord(
        _ id: CKRecord.ID, desiredKeys: [String], fetch: RecordFetch
    ) async throws -> CKRecord? {
        let generation = cancellationGeneration
        let results = try await fetch([id], desiredKeys)
        try checkCancellation(generation)
        guard let result = results[id] else { throw ClipboardSyncServiceError.corruptData }
        switch result {
        case .success(let record): return record
        case .failure(let error):
            if Self.hasCode(error, .unknownItem) { return nil }
            throw error
        }
    }

    /// Only a requested immutable chunk's own missing-record result is local
    /// to that body. Operation, zone, and control failures keep their authority.
    private nonisolated static func requiredChunk(_ result: Result<CKRecord, Error>) throws -> CKRecord {
        do { return try result.get() }
        catch {
            if (error as? CKError)?.code == .unknownItem { throw ClipboardSyncServiceError.recordUnavailable }
            throw failure(error)
        }
    }

    private nonisolated static func absorbDownloadBatch(
        _ batchIDs: [CKRecord.ID],
        fetched: [CKRecord.ID: Result<CKRecord, Error>],
        targetsByChunkID: [CKRecord.ID: [(record: ClipboardSyncRemoteRecord, index: Int)]],
        output: inout [String: Result<[Data], Error>],
        chunksByRecordID: inout [String: [Int: Data]]
    ) throws {
        for id in batchIDs {
            guard let targets = targetsByChunkID[id] else { continue }
            guard let result = fetched[id] else {
                for target in targets where output[target.record.recordID] == nil {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                }
                continue
            }
            let chunk: CKRecord
            do {
                chunk = try Self.requiredChunk(result)
            } catch ClipboardSyncServiceError.recordUnavailable {
                for target in targets where output[target.record.recordID] == nil {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.recordUnavailable)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                }
                continue
            } catch ClipboardSyncServiceError.corruptData {
                for target in targets where output[target.record.recordID] == nil {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                }
                continue
            }
            guard let asset = chunk["asset"] as? CKAsset, let url = asset.fileURL else {
                for target in targets where output[target.record.recordID] == nil {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                }
                continue
            }
            let data: Data
            do { data = try Data(contentsOf: url) }
            catch { throw ClipboardSyncServiceError.localStorage }
            let computedDigest = Data(SHA256.hash(data: data))
            let digestMatches = (chunk["chunkDigest"] as? Data) == computedDigest
            for target in targets where output[target.record.recordID] == nil {
                guard digestMatches else {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                    continue
                }
                do {
                    try Self.validateChunk(chunk, remote: target.record, index: target.index)
                    chunksByRecordID[target.record.recordID, default: [:]][target.index] = data
                } catch {
                    output[target.record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
                    chunksByRecordID.removeValue(forKey: target.record.recordID)
                }
            }
        }
    }

    private func flushStagedFileBatch(
        _ staged: [StagedFileChunk],
        upload: ClipboardSyncFileUpload,
        control: ClipboardSyncControl,
        account: ClipboardSyncAccount,
        database: Database,
        generation: Int
    ) async throws -> ClipboardSyncControl {
        guard !staged.isEmpty else { return control }
        try checkCancellation(generation)
        let ids = staged.map(\.id)
        let existing = try await fetchRecordsAdaptive(
            ids,
            desiredKeys: Self.chunkMetadataKeys,
            database: database,
            generation: generation
        )
        try checkCancellation(generation)
        var pending: [CKRecord] = []
        for item in staged {
            guard let previous = existing[item.id] else { throw ClipboardSyncServiceError.corruptData }
            switch previous {
            case .success(let record):
                try Self.validateChunk(record, remote: upload.record, index: item.index)
                guard record["chunkDigest"] as? Data == item.digest else {
                    throw ClipboardSyncServiceError.corruptData
                }
            case .failure(let error):
                guard Self.hasCode(error, .unknownItem) else { throw error }
                let record = CKRecord(recordType: Self.chunkType, recordID: item.id)
                record["operationID"] = upload.record.operationID.uuidString as NSString
                record["epoch"] = upload.record.epoch.uuidString as NSString
                record["keyID"] = upload.record.keyID.uuidString as NSString
                record["chunkIndex"] = item.index as NSNumber
                record["chunkDigest"] = item.digest as NSData
                record["asset"] = CKAsset(fileURL: item.url)
                pending.append(record)
            }
        }
        guard !pending.isEmpty else { return control }
        return try await commitBatchAdaptive(
            pending,
            control: control,
            account: account,
            database: database,
            generation: generation
        )
    }

    private func fetchRecords(
        _ ids: [CKRecord.ID], desiredKeys: [String], database: Database
    ) async throws -> [CKRecord.ID: Result<CKRecord, Error>] {
        let operation = CKFetchRecordsOperation(recordIDs: ids)
        Self.configureActiveOperation(operation)
        operation.desiredKeys = desiredKeys
        let results = OSAllocatedUnfairLock(initialState: [CKRecord.ID: Result<CKRecord, Error>]())
        operation.perRecordResultBlock = { id, result in results.withLock { $0[id] = result } }
        let fetched: [CKRecord.ID: Result<CKRecord, Error>] = try await run(operation, database: database) { continuation in
            operation.fetchRecordsResultBlock = { outcome in
                do {
                    let collected = try Self.normalizedRecords(results.withLock { $0 }, requested: ids,
                        account: database.account, allowIncomplete: true)
                    if collected.count == ids.count {
                        continuation.resume(returning: collected)
                    } else {
                        try outcome.get()
                        throw ClipboardSyncServiceError.corruptData
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
        let normalized = try Self.normalizedRecords(fetched, requested: ids, account: database.account)
        for result in normalized.values {
            if case .failure(let error) = result, Self.shouldInvalidateAccountCache(for: error) {
                invalidateAccountCache()
                break
            }
        }
        return normalized
    }

    private func saveAtomically(
        _ records: [CKRecord],
        deleting ids: [CKRecord.ID] = [],
        database: Database,
        allowLimitSplit: Bool = false
    ) async throws -> [CKRecord.ID: CKRecord] {
        let operation = CKModifyRecordsOperation(recordsToSave: records, recordIDsToDelete: ids)
        Self.configureActiveOperation(operation)
        operation.savePolicy = .ifServerRecordUnchanged
        operation.isAtomic = true
        let results = OSAllocatedUnfairLock(initialState: [CKRecord.ID: Result<CKRecord, Error>]())
        operation.perRecordSaveBlock = { id, result in results.withLock { $0[id] = result } }
        let deletions = OSAllocatedUnfairLock(initialState: [CKRecord.ID: Result<Void, Error>]())
        operation.perRecordDeleteBlock = { id, result in deletions.withLock { $0[id] = result } }
        return try await run(operation, database: database) { continuation in
            operation.modifyRecordsResultBlock = { outcome in
                do {
                    let collected = try Self.normalizedRecords(results.withLock { $0 }, requested: records.map(\.recordID),
                        account: database.account, allowIncomplete: true)
                    let deleted = try Self.normalizedResults(deletions.withLock { $0 }, requested: ids,
                        account: database.account, allowIncomplete: true)
                    let deleteErrors = deleted.values.compactMap { result -> Error? in
                        if case .failure(let error) = result { return error }; return nil
                    }
                    let saveErrors = collected.values.compactMap { result -> Error? in
                        if case .failure(let error) = result { return error }
                        return nil
                    }
                    let operationError: Error?
                    if case .failure(let error) = outcome { operationError = error } else { operationError = nil }
                    if allowLimitSplit,
                       Self.isSplittableLimitExceeded(
                           saveErrors: saveErrors,
                           deleteErrors: deleteErrors,
                           operationError: operationError
                       ) {
                        throw AdaptiveBatchSignal.limitExceeded
                    }
                    if let error = Self.atomicModificationFailure(saveErrors: saveErrors, deleteErrors: deleteErrors,
                        operationError: operationError) { throw error }
                    try outcome.get()
                    guard collected.count == records.count, deleted.count == ids.count else { throw ClipboardSyncServiceError.corruptData }
                    continuation.resume(returning: try collected.mapValues { try $0.get() })
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func ensureZone(_ id: CKRecordZone.ID, database: Database) async throws {
        let generation = cancellationGeneration
        let operation = CKModifyRecordZonesOperation(recordZonesToSave: [CKRecordZone(zoneID: id)])
        let zone = OSAllocatedUnfairLock<Result<CKRecordZone, Error>?>(initialState: nil)
        operation.perRecordZoneSaveBlock = { returnedID, result in
            zone.withLock { current in
                let previous: Error?
                if case .failure(let error)? = current { previous = error } else { previous = nil }
                guard Self.ownsZone(returnedID, account: database.account) else {
                    current = .failure(Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: previous))
                    return
                }
                if case .success(let saved) = result, !Self.ownsZone(saved.zoneID, account: database.account) {
                    current = .failure(Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: previous))
                    return
                }
                if case .failure(let error) = result {
                    current = .failure(Self.callbackFailure(error, after: previous))
                } else if previous == nil { current = result }
            }
        }
        let saved: CKRecordZone = try await run(operation, database: database) { continuation in
            operation.modifyRecordZonesResultBlock = { outcome in
                do {
                    guard let result = zone.withLock({ $0 }) else {
                        try outcome.get()
                        throw ClipboardSyncServiceError.corruptData
                    }
                    let saved = try result.get()
                    try outcome.get()
                    continuation.resume(returning: saved)
                } catch { continuation.resume(throwing: error) }
            }
        }
        try checkCancellation(generation)
        guard Self.ownsZone(saved.zoneID, account: database.account), Self.ownsZone(id, account: database.account),
              saved.capabilities.contains(.atomic) else {
            throw ClipboardSyncServiceError.capabilityUnavailable
        }
    }

    private struct NativeChanges: Sendable {
        let records: [CKRecord]
        let deletedRecordIDs: [CKRecord.ID]
        let token: CKServerChangeToken
        let moreComing: Bool
    }

    private struct ChangeAccumulator: Sendable {
        var records: [CKRecord] = []
        var deleted: [CKRecord.ID] = []
        var error: Error?
        var token: CKServerChangeToken?
        var moreComing = false
    }

    private func fetchChanges(
        _ id: CKRecordZone.ID, token: CKServerChangeToken?, database: Database
    ) async throws -> NativeChanges {
        let configuration = CKFetchRecordZoneChangesOperation.ZoneConfiguration()
        configuration.previousServerChangeToken = token
        configuration.desiredKeys = Self.metadataKeys
        configuration.resultsLimit = Self.changeResultsLimit
        let operation = CKFetchRecordZoneChangesOperation(
            recordZoneIDs: [id], configurationsByRecordZoneID: [id: configuration]
        )
        Self.configureActiveOperation(operation)
        operation.fetchAllChanges = false
        let state = OSAllocatedUnfairLock(initialState: ChangeAccumulator())
        operation.recordWasChangedBlock = { id, result in
            state.withLock {
                guard Self.ownsZone(id.zoneID, account: database.account) else {
                    $0.error = Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: $0.error)
                    return
                }
                switch result {
                case .success(let record):
                    guard Self.ownsZone(record.recordID.zoneID, account: database.account) else {
                        $0.error = Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: $0.error)
                        return
                    }
                    guard Self.sameRecord(id, record.recordID, account: database.account) else {
                        $0.error = Self.callbackFailure(ClipboardSyncServiceError.corruptData, after: $0.error)
                        return
                    }
                    guard $0.error == nil else { return }
                    $0.records.append(record)
                case .failure(let error): $0.error = Self.callbackFailure(error, after: $0.error)
                }
            }
        }
        operation.recordWithIDWasDeletedBlock = { id, _ in
            state.withLock {
                guard Self.ownsZone(id.zoneID, account: database.account) else {
                    $0.error = Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: $0.error)
                    return
                }
                guard $0.error == nil else { return }
                $0.deleted.append(id)
            }
        }
        operation.recordZoneFetchResultBlock = { returnedID, result in
            state.withLock {
                guard Self.ownsZone(returnedID, account: database.account) else {
                    $0.error = Self.callbackFailure(ClipboardSyncServiceError.accountChanged, after: $0.error)
                    return
                }
                switch result {
                case .success(let result):
                    guard $0.error == nil else { return }
                    $0.token = result.serverChangeToken
                    $0.moreComing = result.moreComing
                case .failure(let error): $0.error = Self.callbackFailure(error, after: $0.error)
                }
            }
        }
        return try await run(operation, database: database) { continuation in
            operation.fetchRecordZoneChangesResultBlock = { outcome in
                let collected = state.withLock { $0 }
                do {
                    if let error = collected.error { throw error }
                    try outcome.get()
                    guard let token = collected.token else { throw ClipboardSyncServiceError.corruptData }
                    continuation.resume(returning: NativeChanges(
                        records: collected.records, deletedRecordIDs: collected.deleted,
                        token: token, moreComing: collected.moreComing
                    ))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// Operations are registered before submission and remain retained until
    /// their final callback. Cancellation does not release asset files early.
    private func run<Value: Sendable>(
        _ operation: CKDatabaseOperation, database: Database,
        configure: (CheckedContinuation<Value, Error>) -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        let generation = cancellationGeneration
        let id = UUID()
        operations[id] = operation
        defer { operations.removeValue(forKey: id) }
        do {
            let value: Value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    configure(continuation)
                    database.add(operation)
                }
            } onCancel: {
                operation.cancel()
            }
            try checkCancellation(generation)
            return value
        } catch {
            if Self.shouldInvalidateAccountCache(for: error) {
                invalidateAccountCache()
            }
            throw error
        }
    }

    nonisolated static func atomicModificationFailure(saveErrors: [Error], deleteErrors: [Error], operationError: Error? = nil) -> Error? {
        let allErrors = saveErrors + deleteErrors + (operationError.map { [$0] } ?? [])
        if let permanent = allErrors.compactMap(permanentFailure).first { return permanent }
        let delay = allErrors.compactMap { error -> TimeInterval? in
            if let cloud = error as? CKError { return retryAfter(cloud) }
            if case .network(let delay) = error as? ClipboardSyncServiceError { return delay }
            return nil
        }.filter { $0.isFinite && $0 > 0 }.max()
        func mapped(_ error: Error) -> Error {
            let result = Self.failure(error)
            if let delay {
                switch result as? ClipboardSyncServiceError {
                case .network, .conflict: return ClipboardSyncServiceError.network(retryAfter: delay)
                default: break
                }
            }
            return result
        }
        let saveFailures = saveErrors.filter { !hasCode($0, .batchRequestFailed) }
        let deleteFailures = deleteErrors.filter { !hasCode($0, .batchRequestFailed) }
        // Missing authority and access failures cannot be hidden by an already
        // absent deletion target. Atomic failure has not acknowledged the CAS.
        if let failure = saveFailures.first(where: { !hasCode($0, .serverRecordChanged) }) { return mapped(failure) }
        if let failure = deleteFailures.first(where: { !hasCode($0, .unknownItem) && !hasCode($0, .serverRecordChanged) }) {
            return mapped(failure)
        }
        if (saveFailures + deleteFailures).contains(where: { hasCode($0, .serverRecordChanged) }) {
            return mapped(ClipboardSyncServiceError.conflict)
        }
        if deleteFailures.contains(where: { hasCode($0, .unknownItem) }) {
            return mapped(ClipboardSyncServiceError.conflict)
        }
        return operationError.map(mapped)
    }

    private nonisolated static func hasCode(_ error: Error, _ code: CKError.Code) -> Bool {
        guard let cloud = error as? CKError else { return false }
        if cloud.code == code { return true }
        return cloud.partialErrorsByItemID?.values.contains { hasCode($0, code) } ?? false
    }

    private nonisolated static func permanentFailure(_ error: Error) -> ClipboardSyncServiceError? {
        guard let cloud = error as? CKError else {
            let mapped = failure(error) as? ClipboardSyncServiceError
            switch mapped {
            case .providerRejected, .unsupportedVersion: return mapped
            default: return nil
            }
        }
        if hasCode(error, .incompatibleVersion) { return .unsupportedVersion }
        if [.internalError, .serverRejectedRequest, .invalidArguments, .limitExceeded,
            .constraintViolation, .managedAccountRestricted].contains(where: { hasCode(error, $0) }) {
            return .providerRejected
        }
        return cloud.partialErrorsByItemID?.values.compactMap(permanentFailure).first
    }

    private nonisolated static func retryAfter(_ cloud: CKError) -> TimeInterval? {
        let nested = cloud.partialErrorsByItemID?.values.compactMap { ($0 as? CKError).flatMap(retryAfter) } ?? []
        return (nested + [cloud.retryAfterSeconds].compactMap { $0 }).filter { $0.isFinite && $0 > 0 }.max()
    }

    private nonisolated static func failure(_ error: Error) -> Error {
        if error is AdaptiveBatchSignal { return ClipboardSyncServiceError.providerRejected }
        if error is CancellationError || error is ClipboardSyncServiceError { return error }
        if ClipboardSyncFileErrors.isAccessDenied(error) { return ClipboardSyncServiceError.localFileAccessDenied }
        if case .fileOperationFailed = error as? ClipboardHistoryStorageError { return ClipboardSyncServiceError.localStorage }
        guard let cloud = error as? CKError else {
            if let url = error as? URLError {
                switch url.code {
                case .cancelled: return CancellationError()
                case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                     .networkConnectionLost, .notConnectedToInternet, .resourceUnavailable,
                     .internationalRoamingOff, .callIsActive, .dataNotAllowed:
                    return ClipboardSyncServiceError.network(retryAfter: nil)
                default: break
                }
            }
            // An unrecognized provider failure is not evidence of a transient
            // network outage. Pause until an explicit retry instead of looping.
            return ClipboardSyncServiceError.providerRejected
        }
        if let permanent = permanentFailure(error) { return permanent }
        if hasCode(error, .serverRecordChanged) { return ClipboardSyncServiceError.conflict }
        if let nested = cloud.partialErrorsByItemID?.values.first(where: {
            !hasCode($0, .batchRequestFailed)
        }) {
            let mapped = failure(nested)
            if case .network = mapped as? ClipboardSyncServiceError {
                return ClipboardSyncServiceError.network(retryAfter: retryAfter(cloud))
            }
            return mapped
        }
        switch cloud.code {
        case .notAuthenticated, .accountTemporarilyUnavailable:
            return ClipboardSyncServiceError.accountUnavailable
        case .missingEntitlement, .badContainer, .badDatabase:
            return ClipboardSyncServiceError.capabilityUnavailable
        case .permissionFailure:
            return ClipboardSyncServiceError.accessDenied
        case .quotaExceeded:
            return ClipboardSyncServiceError.quota
        case .zoneNotFound, .userDeletedZone, .unknownItem:
            return ClipboardSyncServiceError.missingRemoteState
        case .operationCancelled:
            return CancellationError()
        case .assetFileNotFound, .assetFileModified, .assetNotAvailable:
            return ClipboardSyncServiceError.localStorage
        default:
            return ClipboardSyncServiceError.network(retryAfter: retryAfter(cloud))
        }
    }
}
