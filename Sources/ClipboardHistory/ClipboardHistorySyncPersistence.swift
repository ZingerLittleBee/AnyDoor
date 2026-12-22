import Foundation
import GRDB

extension ClipboardHistoryModule {
    public func syncTags() throws -> [ClipboardHistorySyncTag] {
        let database = try requiredDatabase()
        return try database.read { database in
            let accountID = try syncSettings(in: database).accountID ?? ""
            let selected = Set(try selectedSyncTags(accountID: accountID, in: database).map(\.id))
            return try Row.fetchAll(database, sql: """
                SELECT definition.id, definition.display_name,
                       (SELECT COUNT(*) FROM clipboard_entry_tags AS membership
                        JOIN clipboard_entries AS entry ON entry.id = membership.entry_id
                        WHERE membership.tag_id = definition.id
                          AND \(Self.syncEntryEligibility)) AS eligible_count
                FROM clipboard_tag_definitions AS definition
                ORDER BY definition.display_order, definition.id
                """).map { row in
                    try ClipboardHistorySyncTag(
                        id: row["id"], displayName: row["display_name"],
                        isSelected: selected.contains(row["id"]), eligibleEntryCount: row["eligible_count"],
                        withdrawalEntryCount: syncTagWithdrawalCount(row["id"], accountID: accountID, in: database),
                        rejoinEntryCount: syncWithdrawnCount(tagID: row["id"], accountID: accountID, in: database),
                        requiresLocalAuthorization: selected.contains(row["id"]) && syncTagRequiresLocalAuthorization(
                            row["id"], accountID: accountID, in: database)
                    )
                }
        }
    }

    private func syncTagRequiresLocalAuthorization(_ tagID: String, accountID: String, in database: Database) throws -> Bool {
        try Bool.fetchOne(database, sql: """
            SELECT EXISTS (SELECT 1 FROM clipboard_entry_tags AS membership
                JOIN clipboard_sync_tags AS selected ON selected.tag_id = membership.tag_id
                WHERE membership.tag_id = ? AND selected.account_id = ?
                  AND EXISTS (SELECT 1 FROM clipboard_sync_entries AS former
                      WHERE former.local_entry_id = membership.entry_id AND former.account_id != selected.account_id)
                  AND (selected.locally_authorized = 0 OR EXISTS (
                      SELECT 1 FROM clipboard_sync_tag_blocked_entries AS blocked
                      WHERE blocked.account_id = selected.account_id AND blocked.local_entry_id = membership.entry_id)))
            """, arguments: [tagID, accountID]) ?? false
    }

    static func activeSyncScope(in database: Database) throws -> (accountID: String, epoch: String)? {
        guard let accountID = try String.fetchOne(database, sql: "SELECT account_id FROM clipboard_sync_settings WHERE id = 1"),
              let epoch = try activeSyncEpoch(accountID: accountID, in: database) else { return nil }
        return (accountID, epoch)
    }

    static func activeSyncEpoch(accountID: String, in database: Database) throws -> String? {
        guard let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts WHERE id = ?", arguments: [accountID]) else {
            return nil
        }
        let state = try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data)
        guard let control = state.control, control.phase == "active" else { return nil }
        return control.epoch.uuidString
    }

    private func syncTagWithdrawalCount(_ tagID: String, accountID: String, in database: Database) throws -> Int {
        guard let epoch = try Self.activeSyncEpoch(accountID: accountID, in: database) else { return 0 }
        return try Int.fetchOne(database, SQLRequest<Int>(literal: """
            SELECT COUNT(*) FROM clipboard_entries AS entry
            WHERE (\(Self.syncEntryPublicationAuthority(accountID: accountID)))
              AND EXISTS (SELECT 1 FROM clipboard_sync_entries WHERE local_entry_id = entry.id AND account_id = \(accountID) AND epoch = \(epoch))
              AND EXISTS (SELECT 1 FROM clipboard_entry_tags WHERE entry_id = entry.id AND tag_id = \(tagID))
              AND NOT EXISTS (SELECT 1 FROM clipboard_entry_tags AS other
                JOIN clipboard_sync_tags AS selected ON selected.tag_id = other.tag_id
                WHERE other.entry_id = entry.id AND other.tag_id != \(tagID)
                  AND selected.account_id = \(accountID) AND selected.selected = 1)
            """)) ?? 0
    }

    func syncWithdrawnCount(tagID: String? = nil, accountID: String, in database: Database) throws -> Int {
        guard let epoch = try Self.activeSyncEpoch(accountID: accountID, in: database) else { return 0 }
        return try Int.fetchOne(database, sql: """
            SELECT COUNT(DISTINCT entry.id) FROM clipboard_entries AS entry
            JOIN clipboard_sync_entries AS shared ON shared.local_entry_id = entry.id
            JOIN clipboard_sync_withdrawals AS withdrawal ON withdrawal.account_id = shared.account_id
                AND withdrawal.epoch = shared.epoch AND withdrawal.shared_id = shared.shared_id
            WHERE shared.account_id = ? AND shared.epoch = ? AND withdrawal.withdrawn = 1
              AND (? IS NULL OR EXISTS (SELECT 1 FROM clipboard_entry_tags WHERE entry_id = entry.id AND tag_id = ?))
              AND NOT EXISTS (SELECT 1 FROM clipboard_sync_deletions AS deleted WHERE deleted.account_id = shared.account_id
                  AND deleted.epoch = shared.epoch AND deleted.shared_id = shared.shared_id)
            """, arguments: [accountID, epoch, tagID, tagID]) ?? 0
    }

    /// Publication authority for the fixed `entry` SQL alias. Values remain
    /// bound inside the literal so callers never manage this predicate's slots.
    static func syncEntryPublicationAuthority(accountID: String, includingWithdrawn: Bool = false) -> SQL {
        """
        NOT EXISTS (SELECT 1 FROM clipboard_sync_preserved_edits WHERE local_entry_id = entry.id)
        AND (\(includingWithdrawn) OR NOT EXISTS (SELECT 1 FROM clipboard_sync_entries AS shared
            JOIN clipboard_sync_withdrawals AS withdrawal ON withdrawal.account_id = shared.account_id
                AND withdrawal.epoch = shared.epoch AND withdrawal.shared_id = shared.shared_id
            WHERE shared.local_entry_id = entry.id AND shared.account_id = \(accountID)
              AND shared.epoch = (
                SELECT json_extract(CAST(account.state AS TEXT), '$.control.epoch')
                FROM clipboard_sync_accounts AS account
                WHERE account.id = \(accountID)
                  AND json_extract(CAST(account.state AS TEXT), '$.control.phase') = 'active'
              )
              AND withdrawal.withdrawn = 1))
        AND NOT EXISTS (SELECT 1 FROM clipboard_sync_entries AS shared
            JOIN clipboard_sync_deletions AS deleted ON deleted.account_id = shared.account_id
                AND deleted.epoch = shared.epoch AND deleted.shared_id = shared.shared_id
            WHERE shared.local_entry_id = entry.id AND shared.account_id = \(accountID)
              AND shared.epoch = (
                SELECT json_extract(CAST(account.state AS TEXT), '$.control.epoch')
                FROM clipboard_sync_accounts AS account
                WHERE account.id = \(accountID)
                  AND json_extract(CAST(account.state AS TEXT), '$.control.phase') = 'active'
              ))
        AND NOT EXISTS (SELECT 1 FROM clipboard_sync_reset_exclusions AS retired
                    WHERE retired.account_id = \(accountID) AND retired.local_entry_id = entry.id)
        AND NOT EXISTS (SELECT 1 FROM clipboard_sync_tag_blocked_entries AS blocked
                    WHERE blocked.account_id = \(accountID) AND blocked.local_entry_id = entry.id)
        AND EXISTS (SELECT 1 FROM clipboard_entry_tags AS membership
            JOIN clipboard_sync_tags AS selected ON selected.tag_id = membership.tag_id
            WHERE membership.entry_id = entry.id AND selected.account_id = \(accountID) AND selected.selected = 1
              AND (selected.locally_authorized = 1 OR NOT EXISTS (
                SELECT 1 FROM clipboard_sync_entries AS former
                WHERE former.local_entry_id = entry.id AND former.account_id != selected.account_id)))
        """
    }

    /// Admission is for the whole entry, never a filtered representation subset.
    static let syncEntryEligibility = """
        NOT EXISTS (SELECT 1 FROM clipboard_sync_preserved_edits WHERE local_entry_id = entry.id)
        AND EXISTS (SELECT 1 FROM clipboard_items WHERE entry_id = entry.id)
        AND NOT EXISTS (SELECT 1 FROM clipboard_items AS item
            WHERE item.entry_id = entry.id AND NOT EXISTS (
                SELECT 1 FROM clipboard_representations AS representation
                WHERE representation.entry_id = item.entry_id AND representation.item_index = item.item_index))
        AND NOT EXISTS (SELECT 1 FROM clipboard_representations
            WHERE entry_id = entry.id AND kind NOT IN ('text', 'richText', 'bitmap', 'color', 'fileReference'))
        """
}
