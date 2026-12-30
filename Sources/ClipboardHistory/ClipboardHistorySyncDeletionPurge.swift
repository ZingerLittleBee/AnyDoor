import Foundation
import GRDB

extension ClipboardHistoryModule {
    static func rememberSyncContentRecord(_ record: ClipboardSyncRemoteRecord, subjectID: String,
                                          accountID: String, in database: Database) throws {
        try database.execute(sql: """
            INSERT INTO clipboard_sync_subject_records(account_id, epoch, shared_id, record_id, metadata)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(account_id, epoch, record_id) DO UPDATE SET purged = 0
            """, arguments: [accountID, record.epoch.uuidString, subjectID, record.recordID, try JSONEncoder().encode(record)])
    }

    static let maxPurgeBatchRecords = 99
    static let maxPurgeBatchChunks = 99

    func nextDeletedSyncContent(account: ClipboardSyncAccount, control: ClipboardSyncControl) throws -> ClipboardSyncRemoteRecord? {
        try nextDeletedSyncContentBatch(account: account, control: control, maxRecords: 1)?.first
    }

    func nextDeletedSyncContentBatch(
        account: ClipboardSyncAccount,
        control: ClipboardSyncControl,
        maxRecords: Int = maxPurgeBatchRecords,
        maxChunks: Int = maxPurgeBatchChunks
    ) throws -> [ClipboardSyncRemoteRecord]? {
        let recordLimit = max(1, maxRecords)
        let chunkLimit = max(1, maxChunks)
        return try requiredDatabase().read { database in
            let rows = try Data.fetchAll(database, SQLRequest<Data>(literal: """
                SELECT content.metadata FROM clipboard_sync_subject_records AS content
                LEFT JOIN clipboard_sync_deletions AS deleted ON deleted.account_id = content.account_id
                    AND deleted.epoch = content.epoch AND deleted.shared_id = content.shared_id
                LEFT JOIN clipboard_sync_withdrawals AS withdrawal ON withdrawal.account_id = content.account_id
                    AND withdrawal.epoch = content.epoch AND withdrawal.shared_id = content.shared_id
                WHERE content.account_id = \(account.identifier) AND content.epoch = \(control.epoch.uuidString) AND content.purged = 0
                  AND NOT (\(Self.syncFileRecordHasLiveOwner(accountID: account.identifier)))
                  AND ((deleted.shared_id IS NOT NULL AND (deleted.origin = 'remote' OR EXISTS (
                    SELECT 1 FROM clipboard_sync_outbox AS marker WHERE marker.record_id = deleted.record_id AND marker.acknowledged = 1)))
                    OR (withdrawal.withdrawn = 1 AND json_extract(content.metadata, '$.kind') != 'tag'
                      AND (withdrawal.origin = 'remote' OR EXISTS (
                    SELECT 1 FROM clipboard_sync_outbox AS marker WHERE marker.record_id = withdrawal.record_id AND marker.acknowledged = 1))))
                ORDER BY content.record_id LIMIT \(recordLimit)
                """))
            guard !rows.isEmpty else { return nil }
            let decoder = JSONDecoder()
            var selected: [ClipboardSyncRemoteRecord] = []
            selected.reserveCapacity(rows.count)
            var totalChunks = 0
            for data in rows {
                let record = try decoder.decode(ClipboardSyncRemoteRecord.self, from: data)
                let recordChunks = max(1, record.chunkCount)
                let (nextChunks, overflow) = totalChunks.addingReportingOverflow(recordChunks)
                if !selected.isEmpty && (overflow || nextChunks > chunkLimit) {
                    break
                }
                selected.append(record)
                totalChunks = overflow ? Int.max : nextChunks
            }
            return selected.isEmpty ? nil : selected
        }
    }
}
