import CryptoKit
import Foundation
import GRDB

extension ClipboardHistoryModule {
    static func createSyncDownloadSchema(in database: Database) throws {
        try database.execute(sql: """
            CREATE TABLE clipboard_sync_file_uploads (
                record_id TEXT PRIMARY KEY NOT NULL REFERENCES clipboard_sync_outbox(record_id) ON DELETE CASCADE,
                directory TEXT NOT NULL, completed_bytes INTEGER NOT NULL DEFAULT 0, failure TEXT
            );
            CREATE TABLE clipboard_sync_file_downloads (
                account_id TEXT NOT NULL, epoch TEXT NOT NULL, object_id TEXT NOT NULL, version_id TEXT NOT NULL,
                authorized INTEGER NOT NULL DEFAULT 0, completed_chunks INTEGER NOT NULL DEFAULT 0,
                completed_bytes INTEGER NOT NULL DEFAULT 0, failure BLOB,
                PRIMARY KEY(account_id, epoch, object_id, version_id)
            ) WITHOUT ROWID;
            ALTER TABLE clipboard_sync_file_versions ADD COLUMN parents BLOB NOT NULL DEFAULT X'5B5D';
            ALTER TABLE clipboard_sync_file_versions ADD COLUMN publication_record_id TEXT;
            CREATE TABLE clipboard_sync_file_selections (
                account_id TEXT NOT NULL, epoch TEXT NOT NULL, object_id TEXT NOT NULL,
                current_version_id TEXT NOT NULL, complete_version_id TEXT,
                PRIMARY KEY(account_id, epoch, object_id)
            ) WITHOUT ROWID;
            INSERT INTO clipboard_sync_file_selections
                SELECT account_id, epoch, object_id, version_id,
                       CASE WHEN transfer_state = 'complete' THEN version_id ELSE NULL END
                FROM clipboard_sync_file_versions;
            """)
    }

    /// Passing false returns after durable consent and owned scheduling, without
    /// waiting for the current provider transfer to finish.
    public func requestSyncFileDownload(entryID: ClipboardHistoryEntryID, objectID: UUID, versionID: UUID,
        waitForSync: Bool = true) async throws {
        try await waitForWriteTurn()
        let generation = syncGeneration
        try admitSync(generation)
        try syncWrite { database in
            let settings = try syncSettings(in: database)
            guard settings.enabled, let accountID = settings.accountID,
                  let context = try syncFileContext(in: database), context.control.phase == "active",
                  let row = try Row.fetchOne(database, sql: """
                    SELECT member.epoch, version.descriptor FROM clipboard_sync_file_members AS member
                    JOIN clipboard_sync_file_selections AS choice USING(account_id, epoch, object_id)
                    JOIN clipboard_sync_file_versions AS version ON version.account_id = member.account_id
                      AND version.epoch = member.epoch AND version.object_id = member.object_id AND version.version_id = choice.current_version_id
                    JOIN clipboard_representations AS current ON current.entry_id = member.entry_id
                      AND current.item_index = member.item_index AND current.representation_index = member.representation_index
                    WHERE member.account_id = ? AND member.epoch = ? AND member.entry_id = ? AND member.object_id = ?
                      AND choice.current_version_id = ? AND current.kind = 'fileReference'
                    """, arguments: [accountID, context.control.epoch.uuidString, entryID.value.uuidString.lowercased(), objectID.uuidString, versionID.uuidString]) else {
                throw ClipboardHistoryModuleError.operationUnavailable
            }
            let descriptor = try JSONDecoder().decode(ClipboardSyncFileDescriptor.self, from: row["descriptor"])
            try validateSyncFileDescriptor(descriptor, epoch: context.control.epoch, keyID: context.control.keyID)
            guard descriptor.state == .available else { throw ClipboardHistoryModuleError.operationUnavailable }
            try database.execute(sql: """
                INSERT INTO clipboard_sync_file_downloads(account_id, epoch, object_id, version_id, authorized)
                VALUES (?, ?, ?, ?, 1)
                ON CONFLICT(account_id, epoch, object_id, version_id) DO UPDATE SET authorized = 1, failure = NULL
                """, arguments: [accountID, row["epoch"] as String, objectID.uuidString, versionID.uuidString])
        }
        prioritizedSyncFileDownloads.insert(versionID)
        await retrySync(waitForSync: waitForSync)
    }

    func syncFileDownloadAuthorized(_ descriptor: ClipboardSyncFileDescriptor,
        account: ClipboardSyncAccount, epoch: UUID) throws -> Bool {
        guard let size = descriptor.originalByteCount else { return false }
        if size <= Self.automaticSyncFileDownloadBytes { return true }
        return try requiredDatabase().read { database in
            try Bool.fetchOne(database, sql: """
                SELECT authorized FROM clipboard_sync_file_downloads
                WHERE account_id = ? AND epoch = ? AND object_id = ? AND version_id = ?
                """, arguments: [account.identifier, epoch.uuidString, descriptor.objectID.uuidString, descriptor.versionID.uuidString]) ?? false
        }
    }

    func receiveSegmentedSyncFile(_ descriptor: ClipboardSyncFileDescriptor, account: ClipboardSyncAccount,
        control: ClipboardSyncControl, key: Data, services: ClipboardSyncServices, generation: UInt64
    ) async throws -> ClipboardSyncPublishedFile? {
        guard let body = descriptor.body, let size = descriptor.streamByteCount else { throw ClipboardSyncServiceError.corruptData }
        let directory = storeRoot.appendingPathComponent("SyncTransfers/Downloads/\(account.identifier)/\(control.epoch.uuidString)/\(descriptor.versionID.uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        var plainDigest = SHA256()
        var encryptedDigest = SHA256()
        var plainBytes: Int64 = 0
        var encryptedBytes: Int64 = 0
        let segmentBatchSize = 4
        var index = 0
        while index < body.chunkCount {
            try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
            guard try syncFileIsReferenced(descriptor, account: account, epoch: control.epoch),
                  try syncFileDownloadAuthorized(descriptor, account: account, epoch: control.epoch) else { return nil }
            let batchLimit = index == 0 ? 1 : segmentBatchSize
            let batchEnd = min(body.chunkCount, index + batchLimit)
            var cachedSegments: [Int: (encrypted: Data, plaintext: Data)] = [:]
            var missingIndices: [Int] = []
            for segmentIndex in index..<batchEnd {
                let url = ClipboardSyncFileTransfer.segmentURL(in: directory, index: segmentIndex)
                if FileManager.default.fileExists(atPath: url.path) {
                    do {
                        let bytes = try ClipboardSyncFileTransfer.readSegment(in: directory, index: segmentIndex)
                        let plaintext = try ClipboardSyncCodec.openFileSegment(bytes, descriptor: descriptor,
                            account: account, control: control, key: key, index: segmentIndex)
                        cachedSegments[segmentIndex] = (bytes, plaintext)
                    } catch {
                        try ClipboardSyncFileTransfer.removeSegment(in: directory, index: segmentIndex)
                        missingIndices.append(segmentIndex)
                    }
                } else {
                    missingIndices.append(segmentIndex)
                }
            }
            var decryptedDownloaded: [Int: (encrypted: Data, plaintext: Data)] = [:]
            if !missingIndices.isEmpty {
                let downloaded = try await services.transport.downloadFileSegments(body, indices: missingIndices, for: account)
                try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
                decryptedDownloaded = try await withThrowingTaskGroup(of: (Int, Data, Data).self) { group in
                    for segmentIndex in missingIndices {
                        guard let encrypted = downloaded[segmentIndex] else {
                            throw ClipboardSyncServiceError.recordUnavailable
                        }
                        group.addTask {
                            let decryption = Task.detached(priority: .utility) {
                                try Task.checkCancellation()
                                let plaintext = try ClipboardSyncCodec.openFileSegment(encrypted, descriptor: descriptor,
                                    account: account, control: control, key: key, index: segmentIndex)
                                return (segmentIndex, encrypted, plaintext)
                            }
                            return try await withTaskCancellationHandler {
                                try await decryption.value
                            } onCancel: {
                                decryption.cancel()
                            }
                        }
                    }
                    var opened: [Int: (Data, Data)] = [:]
                    opened.reserveCapacity(missingIndices.count)
                    for try await (segmentIndex, encrypted, plaintext) in group {
                        opened[segmentIndex] = (encrypted, plaintext)
                    }
                    return opened
                }
            }
            var persistedAny = false
            for segmentIndex in index..<batchEnd {
                let encrypted: Data
                let plaintext: Data
                let needsPersist: Bool
                if let cached = cachedSegments[segmentIndex] {
                    (encrypted, plaintext) = cached
                    needsPersist = false
                } else if let downloaded = decryptedDownloaded[segmentIndex] {
                    (encrypted, plaintext) = downloaded
                    needsPersist = true
                } else {
                    throw ClipboardSyncServiceError.recordUnavailable
                }
                guard plaintext.count == Int(min(Int64(ClipboardSyncCodec.chunkByteCount), size - plainBytes)) else {
                    throw ClipboardSyncServiceError.corruptData
                }
                if needsPersist {
                    try ClipboardSyncFileTransfer.persistSegment(encrypted, in: directory, index: segmentIndex)
                    persistedAny = true
                }
                plainDigest.update(data: plaintext)
                encryptedDigest.update(data: encrypted)
                plainBytes += Int64(plaintext.count)
                encryptedBytes += Int64(encrypted.count)
            }
            if persistedAny {
                try ClipboardSyncFileTransfer.syncDirectory(directory)
            }
            try await waitForWriteTurn()
            try admitSync(generation)
            try syncWrite { database in
                try database.execute(sql: """
                    INSERT INTO clipboard_sync_file_downloads(account_id, epoch, object_id, version_id, completed_chunks, completed_bytes)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(account_id, epoch, object_id, version_id) DO UPDATE SET
                        completed_chunks = excluded.completed_chunks, completed_bytes = excluded.completed_bytes, failure = NULL
                    """, arguments: [account.identifier, control.epoch.uuidString, descriptor.objectID.uuidString,
                        descriptor.versionID.uuidString, batchEnd, plainBytes])
                try Self.bumpHistoryRevision(in: database)
            }
            publishMutation()
            index = batchEnd
        }
        guard plainBytes == size, encryptedBytes == body.encryptedByteCount,
              Data(plainDigest.finalize()) == descriptor.contentDigest,
              Data(encryptedDigest.finalize()) == body.digest else { throw ClipboardSyncServiceError.corruptData }
        let publicationRoot = try syncFilePublicationRoot(descriptor, account: account, epoch: control.epoch)
        let candidate = try await ClipboardSyncFilePublication.construct(descriptor: descriptor,
            encryptedDirectory: directory, root: publicationRoot, account: account, control: control, key: key,
            ownership: workingOutputJournal(), faults: faultInjector)
        do {
            try await admitSyncFilePublication(generation, account: account, control: control, services: services)
            try await waitForWriteTurn()
            try admitSync(generation)
            guard try syncFileIsReferenced(descriptor, account: account, epoch: control.epoch) else {
                await ClipboardSyncFilePublication.discard(candidate)
                return nil
            }
            let published = try ClipboardSyncFilePublication.publish(candidate, descriptor: descriptor, root: publicationRoot,
                accountID: account.identifier, faults: faultInjector)
            try await ClipboardSyncFilePublication.verifyPublished(published, candidate: candidate, faults: faultInjector)
            await ClipboardSyncFilePublication.discard(candidate)
            try await admitSyncFilePublication(generation, account: account, control: control, services: services)
            guard try syncFileIsReferenced(descriptor, account: account, epoch: control.epoch),
                  try syncFileDownloadAuthorized(descriptor, account: account, epoch: control.epoch) else {
                return nil
            }
            return published
        } catch { await ClipboardSyncFilePublication.discard(candidate); throw error }
    }

    func admitSyncLocalFileContext(_ generation: UInt64, account: ClipboardSyncAccount,
        control: ClipboardSyncControl, services: ClipboardSyncServices) async throws {
        try await admitSync(generation, account: account, services: services, allowCachedAccount: true)
        guard let local = try syncFileRead({ try syncFileContext(in: $0) }),
              local.control.epoch == control.epoch, local.control.keyID == control.keyID,
              local.control.phase == "active" else { throw ClipboardSyncServiceError.missingRemoteState }
    }

    func admitSyncFilePublication(_ generation: UInt64, account: ClipboardSyncAccount,
        control: ClipboardSyncControl, services: ClipboardSyncServices) async throws {
        try await admitSync(generation, account: account, services: services)
        let observed: ClipboardSyncControl?
        do { observed = try await services.transport.control(for: account) }
        catch ClipboardSyncServiceError.corruptData { throw ClipboardSyncServiceError.corruptAuthority }
        guard let current = observed, current.phase == "active",
              current.epoch == control.epoch, current.keyID == control.keyID else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        try await admitSync(generation, account: account, services: services)
        guard let local = try syncFileRead({ try syncFileContext(in: $0) }),
              local.control.epoch == control.epoch, local.control.keyID == control.keyID,
              local.control.phase == "active" else { throw ClipboardSyncServiceError.missingRemoteState }
    }

    func storeSyncFileUpload(_ upload: ClipboardSyncFileUpload, objectID: UUID,
        account: ClipboardSyncAccount, in database: Database) throws {
        try database.execute(sql: """
            INSERT INTO clipboard_sync_outbox(record_id, account_id, epoch, subject_id, kind, metadata)
            VALUES (?, ?, ?, ?, ?, ?)
            """, arguments: [upload.record.recordID, account.identifier, upload.record.epoch.uuidString,
                objectID.uuidString, upload.record.kind.rawValue, try JSONEncoder().encode(upload.record)])
        try database.execute(sql: "INSERT INTO clipboard_sync_file_uploads(record_id, directory) VALUES (?, ?)",
            arguments: [upload.record.recordID, upload.directory.path])
    }

    func recordSyncFileUploadProgress(_ bytes: Int64, record: ClipboardSyncRemoteRecord,
        generation: UInt64) async throws {
        try await waitForWriteTurn()
        try admitSync(generation)
        try syncWrite { database in
            guard let context = try syncFileContext(in: database), context.control.epoch == record.epoch,
                  context.control.keyID == record.keyID, context.control.phase == "active",
                  try Bool.fetchOne(database, SQLRequest<Bool>(literal: """
                    SELECT EXISTS(SELECT 1 FROM clipboard_sync_outbox AS outbox
                      WHERE outbox.record_id = \(record.recordID) AND outbox.account_id = \(context.account.identifier)
                        AND (\(Self.syncFileOutboxAuthority(accountID: context.account.identifier))))
                    """)) == true else { throw ClipboardSyncServiceError.accessDenied }
            try database.execute(sql: "UPDATE clipboard_sync_file_uploads SET completed_bytes = MAX(completed_bytes, ?), failure = NULL WHERE record_id = ?",
                arguments: [bytes, record.recordID])
            try Self.bumpHistoryRevision(in: database)
        }
        publishMutation()
    }
}
