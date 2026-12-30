import ClipboardHistoryTestSupport
import Foundation
import GRDB
import XCTest

@testable import ClipboardHistory

final class ClipboardHistoryIndexAndRetentionPerformanceTests: XCTestCase {
    private static let expectedV35Indexes: [String] = [
        "clipboard_entries_thumbnail_payload",
        "clipboard_legacy_cleanup_payload",
        "clipboard_sync_reset_exclusions_entry",
        "clipboard_sync_outbox_pending",
        "clipboard_sync_outbox_subject",
        "clipboard_sync_entries_record",
        "clipboard_sync_versions_record",
        "clipboard_sync_file_versions_pub",
    ]

    func testV35PerformanceIndexesAreCreatedAndUsedByQueryPlanner() async throws {
        let fixture = try IndexPerfTemporaryStore(in: self)
        let module = fixture.makeModule()
        let database = try await module.requiredDatabase()

        let existingIndexes = try await database.read { database in
            Set(
                try String.fetchAll(
                    database,
                    sql: """
                        SELECT name
                        FROM sqlite_master
                        WHERE type = 'index'
                        """
                )
            )
        }
        for indexName in Self.expectedV35Indexes {
            XCTAssertTrue(
                existingIndexes.contains(indexName),
                "Missing expected v35 index \(indexName)"
            )
        }

        let plans: [(name: String, expectedIndex: String, forbiddenScan: String, sql: String, arguments: [String])] = [
            (
                name: "payload delete thumbnail check",
                expectedIndex: "clipboard_entries_thumbnail_payload",
                forbiddenScan: "SCAN clipboard_entries",
                sql: "SELECT 1 FROM clipboard_entries WHERE thumbnail_payload_id = ?",
                arguments: ["payload-1"]
            ),
            (
                name: "legacy cleanup payload lookup",
                expectedIndex: "clipboard_legacy_cleanup_payload",
                forbiddenScan: "SCAN clipboard_legacy_cleanup",
                sql: "SELECT 1 FROM clipboard_legacy_cleanup WHERE payload_id = ?",
                arguments: ["payload-1"]
            ),
            (
                name: "sync reset exclusions FK lookup",
                expectedIndex: "clipboard_sync_reset_exclusions_entry",
                forbiddenScan: "SCAN clipboard_sync_reset_exclusions",
                sql: "SELECT 1 FROM clipboard_sync_reset_exclusions WHERE local_entry_id = ?",
                arguments: ["entry-1"]
            ),
            (
                name: "nextSyncUploadBatch pending outbox",
                expectedIndex: "clipboard_sync_outbox_pending",
                forbiddenScan: "SCAN clipboard_sync_outbox",
                sql: """
                    SELECT record_id, metadata
                    FROM clipboard_sync_outbox
                    WHERE account_id = ? AND epoch = ? AND acknowledged = 0
                    ORDER BY CASE kind WHEN 'tag' THEN 0 ELSE 1 END, rowid
                    LIMIT 40
                    """,
                arguments: ["acct-1", "epoch-1"]
            ),
            (
                name: "syncStatus pending outbox count",
                expectedIndex: "clipboard_sync_outbox_pending",
                forbiddenScan: "SCAN clipboard_sync_outbox",
                sql: """
                    SELECT COUNT(*)
                    FROM clipboard_sync_outbox
                    WHERE account_id = ? AND epoch = ? AND acknowledged = 0
                    """,
                arguments: ["acct-1", "epoch-1"]
            ),
            (
                name: "recordSyncDeletion outbox subject delete",
                expectedIndex: "clipboard_sync_outbox_subject",
                forbiddenScan: "SCAN clipboard_sync_outbox",
                sql: """
                    DELETE FROM clipboard_sync_outbox
                    WHERE account_id = ? AND epoch = ? AND subject_id = ?
                    """,
                arguments: ["acct-1", "epoch-1", "subject-1"]
            ),
            (
                name: "rememberDiscoveredSyncRecords entries branch",
                expectedIndex: "clipboard_sync_entries_record",
                forbiddenScan: "SCAN clipboard_sync_entries",
                sql: """
                    SELECT shared_id
                    FROM clipboard_sync_entries
                    WHERE account_id = ? AND epoch = ? AND record_id = ?
                    """,
                arguments: ["acct-1", "epoch-1", "rec-1"]
            ),
            (
                name: "rememberDiscoveredSyncRecords versions branch",
                expectedIndex: "clipboard_sync_versions_record",
                forbiddenScan: "SCAN clipboard_sync_versions",
                sql: """
                    SELECT subject_id
                    FROM clipboard_sync_versions
                    WHERE account_id = ? AND epoch = ? AND record_id = ?
                    """,
                arguments: ["acct-1", "epoch-1", "rec-1"]
            ),
            (
                name: "sync file versions publication record lookup",
                expectedIndex: "clipboard_sync_file_versions_pub",
                forbiddenScan: "SCAN clipboard_sync_file_versions",
                sql: """
                    SELECT 1
                    FROM clipboard_sync_file_versions
                    WHERE publication_record_id = ?
                    """,
                arguments: ["rec-1"]
            ),
            (
                name: "scoped recordSyncWithdrawals single entry",
                expectedIndex: "clipboard_sync_entries_local_entry",
                forbiddenScan: "SCAN shared",
                sql: """
                    SELECT shared.shared_id FROM clipboard_sync_entries AS shared
                    JOIN clipboard_entries AS entry ON entry.id = shared.local_entry_id
                    WHERE shared.local_entry_id = ? AND shared.account_id = ? AND shared.epoch = ?
                      AND NOT EXISTS (
                        SELECT 1 FROM clipboard_entry_tags AS membership
                        JOIN clipboard_sync_tags AS selected ON selected.tag_id = membership.tag_id
                        WHERE membership.entry_id = shared.local_entry_id
                          AND selected.account_id = shared.account_id
                          AND selected.selected = 1
                      )
                    """,
                arguments: ["entry-1", "acct-1", "epoch-1"]
            ),
            (
                name: "scoped deleteTagDefinition retention update",
                expectedIndex: "USING PRIMARY KEY",
                forbiddenScan: "SCAN clipboard_retention_state",
                sql: """
                    UPDATE clipboard_retention_state
                    SET is_protected = (
                        SELECT CASE
                            WHEN entry.is_favorite = 1
                              OR EXISTS (
                                  SELECT 1
                                  FROM clipboard_entry_tags AS assignment
                                  JOIN clipboard_tag_definitions AS definition
                                    ON definition.id = assignment.tag_id
                                  WHERE assignment.entry_id = clipboard_retention_state.entry_id
                              )
                            THEN 1
                            ELSE 0
                        END
                        FROM clipboard_entries AS entry
                        WHERE entry.id = clipboard_retention_state.entry_id
                    )
                    WHERE entry_id IN (SELECT value FROM json_each(?))
                    """,
                arguments: ["[\"entry-1\"]"]
            ),
        ]

        for item in plans {
            let details = try await database.read { database in
                try Row.fetchAll(
                    database,
                    sql: "EXPLAIN QUERY PLAN " + item.sql,
                    arguments: StatementArguments(item.arguments)
                ).map { ($0["detail"] as String?) ?? "" }
            }
            let joined = details.joined(separator: "\n")
            XCTAssertTrue(
                joined.contains(item.expectedIndex),
                "Expected \(item.name) query plan to use \(item.expectedIndex), got:\n\(joined)"
            )
            XCTAssertFalse(
                joined.contains(item.forbiddenScan),
                "Unexpected full scan '\(item.forbiddenScan)' in \(item.name) query plan:\n\(joined)"
            )
        }

        let diagnostics = try await module.storageDiagnostics()
        XCTAssertEqual(diagnostics.appliedMigrations.last, "v35_performance_indexes")
        XCTAssertTrue(diagnostics.databaseIntegrityOK)
        XCTAssertTrue(diagnostics.foreignKeyIntegrityOK)
        XCTAssertTrue(diagnostics.cipherIntegrityOK)
    }

    func testV34StoreUpgradesCleanlyToV35PerformanceIndexes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AnyDoor-V34Upgrade-\(UUID().uuidString)"
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        removeClipboardHistoryDirectoryAfterTest(directory)
        let databaseURL = directory.appendingPathComponent("history.sqlite")
        let key = Data(repeating: 0x42, count: 32)

        let legacy = try ClipboardHistoryModule.openDatabase(
            at: databaseURL,
            databaseKey: key,
            migrationTarget: "v34_working_output_members"
        )
        try legacy.close()

        let upgraded = try trackClipboardHistoryModule(
            ClipboardHistoryModule(testingDatabaseURL: databaseURL, databaseKey: key)
        )
        let diagnostics = try await upgraded.storageDiagnostics()
        XCTAssertEqual(diagnostics.appliedMigrations.last, "v35_performance_indexes")
        XCTAssertTrue(diagnostics.databaseIntegrityOK)
        XCTAssertTrue(diagnostics.foreignKeyIntegrityOK)
        XCTAssertTrue(diagnostics.cipherIntegrityOK)
    }

    func testProportionalFTS5RebuildThresholdDecisionAndOperationalPaths() async throws {
        XCTAssertFalse(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 511,
                totalEntryCount: 511
            )
        )
        XCTAssertTrue(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 512,
                totalEntryCount: 512
            )
        )
        XCTAssertTrue(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 520,
                totalEntryCount: 521
            )
        )
        XCTAssertFalse(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 600,
                totalEntryCount: 3_000
            )
        )
        XCTAssertFalse(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 600,
                totalEntryCount: 50_000
            )
        )
        XCTAssertTrue(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 1_000,
                totalEntryCount: 3_000
            )
        )
        XCTAssertTrue(
            ClipboardHistoryModule.shouldRebuildSearchIndexes(
                deletingCount: 3_000,
                totalEntryCount: 3_000
            )
        )

        // Operational verification:
        // 1) Deleting 600 of 2,000 entries (< 1/3) uses incremental deleteSearchFields
        //    and therefore hits .searchDeleteAfterTrigram when fault-injected.
        // 2) Clearing all 2,000 entries (>= 1/3) drops and rebuilds FTS5 tables
        //    and therefore bypasses .searchDeleteAfterTrigram and succeeds.
        let fixture = try IndexPerfTemporaryStore(in: self)
        let seedModule = fixture.makeModule()
        try await Self.seedEntries(
            unprotectedCount: 600,
            protectedCount: 1_400,
            in: seedModule
        )
        try await seedModule.closeStoreForTesting()

        let partialFaultModule = fixture.makeModule(
            faults: [.searchDeleteAfterTrigram]
        )
        let partialPreview = try await partialFaultModule.previewClearHistory(
            scope: .unprotectedOnly
        )
        XCTAssertEqual(partialPreview.affectedCount, 600)
        do {
            _ = try await partialFaultModule.confirm(partialPreview.token)
            XCTFail("Expected partial delete (600/2000) to take incremental deleteSearchFields path and hit .searchDeleteAfterTrigram")
        } catch {
            XCTAssertEqual(
                error as? ClipboardHistoryModuleError,
                .storageFailure
            )
        }
        // Transaction rolled back cleanly; all 2,000 entries remain intact.
        let remainingAfterRollback = try await partialFaultModule.count(
            ClipboardHistoryQuery()
        )
        XCTAssertEqual(remainingAfterRollback, 2_000)

        // Clear All (2,000/2,000) must take the drop-and-rebuild path,
        // bypassing .searchDeleteAfterTrigram completely.
        let clearAllPreview = try await partialFaultModule.previewClearHistory(
            scope: .includingProtected
        )
        XCTAssertEqual(clearAllPreview.affectedCount, 2_000)
        let clearAllOutcome = try await partialFaultModule.confirm(
            clearAllPreview.token
        )
        XCTAssertEqual(clearAllOutcome, .applied(deletedCount: 2_000))
        let countAfterClearAll = try await partialFaultModule.count(
            ClipboardHistoryQuery()
        )
        XCTAssertEqual(countAfterClearAll, 0)
        let diagnostics = try await partialFaultModule.storageDiagnostics()
        XCTAssertTrue(diagnostics.databaseIntegrityOK)
        XCTAssertTrue(diagnostics.foreignKeyIntegrityOK)
        XCTAssertTrue(diagnostics.cipherIntegrityOK)
    }

    func testScopedDeleteTagDefinitionAndSetTagsPreserveRetentionAndSyncWithdrawals()
        async throws
    {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = IndexPerfClock(start)
        let fixture = try IndexPerfTemporaryStore(in: self)
        let module = fixture.makeModule(clock: clock)

        let entryOnlyDeletedTag = try await module.capture(
            Self.textRequest("only deleted tag")
        ).entryID
        let entryTwoTags = try await module.capture(
            Self.textRequest("deleted plus kept tag")
        ).entryID
        let entryFavoriteWithDeletedTag = try await module.capture(
            Self.textRequest("favorite with deleted tag")
        ).entryID
        let entryUnrelatedKeptTag = try await module.capture(
            Self.textRequest("unrelated kept tag")
        ).entryID
        let entryUnrelatedUnprotected = try await module.capture(
            Self.textRequest("unrelated unprotected")
        ).entryID

        let deletedTag = try await module.createTagDefinition(
            named: "Transient",
            assigningTo: entryOnlyDeletedTag
        ).definition
        let keptTag = try await module.createTagDefinition(
            named: "Kept",
            assigningTo: entryUnrelatedKeptTag
        ).definition
        let unusedTag = try await module.createTagDefinition(
            named: "Unused",
            assigningTo: entryTwoTags
        ).definition

        _ = try await module.apply(
            .setTags(entryTwoTags, [deletedTag.id, keptTag.id])
        )
        _ = try await module.apply(
            .setTags(entryFavoriteWithDeletedTag, [deletedTag.id])
        )
        _ = try await module.apply(
            .setFavorite(entryFavoriteWithDeletedTag, true)
        )

        // Seed an active sync scope and shared entries to verify scoped withdrawal recording.
        let account = ClipboardSyncAccount(
            container: "iCloud.dev.bybee.AnyDoor.test",
            environment: "development",
            owner: "owner-1"
        )
        let epoch = UUID()
        let sharedOnlyDeleted = UUID().uuidString.lowercased()
        let sharedTwoTags = UUID().uuidString.lowercased()
        let sharedUnrelated = UUID().uuidString.lowercased()
        try await Self.seedActiveSyncScope(
            account: account,
            epoch: epoch,
            selectedTagIDs: [deletedTag.id, keptTag.id],
            sharedEntries: [
                (sharedID: sharedOnlyDeleted, localEntryID: entryOnlyDeletedTag.value.uuidString.lowercased()),
                (sharedID: sharedTwoTags, localEntryID: entryTwoTags.value.uuidString.lowercased()),
                (sharedID: sharedUnrelated, localEntryID: entryUnrelatedKeptTag.value.uuidString.lowercased()),
            ],
            in: module
        )

        // Deleting an unused tag should remove 0 memberships and leave retention/withdrawals unchanged.
        let unusedDelete = try await module.deleteTagDefinition(id: unusedTag.id)
        XCTAssertEqual(
            unusedDelete,
            ClipboardHistoryTagDefinitionUpdate(
                removedMembershipCount: 0,
                unprotectedEntryCount: 0
            )
        )

        // Advance clock by 100 days, then delete deletedTag.
        let deleteTime = start.addingTimeInterval(100 * 86_400)
        clock.now = deleteTime
        let deletion = try await module.deleteTagDefinition(id: deletedTag.id)
        XCTAssertEqual(
            deletion,
            ClipboardHistoryTagDefinitionUpdate(
                removedMembershipCount: 3,
                unprotectedEntryCount: 1
            )
        )

        let database = try await module.requiredDatabase()
        let retentionByID = try await database.read { database in
            Dictionary(
                uniqueKeysWithValues: try Row.fetchAll(
                    database,
                    sql: """
                        SELECT entry_id, is_protected, retention_started_at
                        FROM clipboard_retention_state
                        """
                ).map { row -> (String, (Bool, Double)) in
                    (row["entry_id"], (row["is_protected"], row["retention_started_at"]))
                }
            )
        }

        // entryOnlyDeletedTag became unprotected and restarted its retention clock.
        let onlyDeletedState = try XCTUnwrap(
            retentionByID[entryOnlyDeletedTag.value.uuidString.lowercased()]
        )
        XCTAssertFalse(onlyDeletedState.0)
        XCTAssertEqual(onlyDeletedState.1, deleteTime.timeIntervalSince1970, accuracy: 0.001)

        // entryTwoTags (keptTag), entryFavoriteWithDeletedTag (favorite), and entryUnrelatedKeptTag remain protected.
        XCTAssertTrue(
            try XCTUnwrap(retentionByID[entryTwoTags.value.uuidString.lowercased()]).0
        )
        XCTAssertTrue(
            try XCTUnwrap(retentionByID[entryFavoriteWithDeletedTag.value.uuidString.lowercased()]).0
        )
        XCTAssertTrue(
            try XCTUnwrap(retentionByID[entryUnrelatedKeptTag.value.uuidString.lowercased()]).0
        )

        // entryUnrelatedUnprotected retained its original retention_started_at.
        let unrelatedUnprotectedState = try XCTUnwrap(
            retentionByID[entryUnrelatedUnprotected.value.uuidString.lowercased()]
        )
        XCTAssertFalse(unrelatedUnprotectedState.0)
        XCTAssertEqual(unrelatedUnprotectedState.1, start.timeIntervalSince1970, accuracy: 0.001)

        // Verify sync withdrawals: only sharedOnlyDeleted lost its final selected tag.
        let withdrawnAfterTagDelete = try await database.read { database in
            Set(
                try String.fetchAll(
                    database,
                    sql: """
                        SELECT shared_id
                        FROM clipboard_sync_withdrawals
                        WHERE account_id = ? AND epoch = ? AND withdrawn = 1
                        """,
                    arguments: [account.identifier, epoch.uuidString]
                )
            )
        }
        XCTAssertEqual(withdrawnAfterTagDelete, [sharedOnlyDeleted])

        // Now remove the final selected tag from entryTwoTags via setTags;
        // scoped recordSyncWithdrawals must record withdrawal for sharedTwoTags only.
        _ = try await module.apply(.setTags(entryTwoTags, []))
        let withdrawnAfterSetTags = try await database.read { database in
            Set(
                try String.fetchAll(
                    database,
                    sql: """
                        SELECT shared_id
                        FROM clipboard_sync_withdrawals
                        WHERE account_id = ? AND epoch = ? AND withdrawn = 1
                        """,
                    arguments: [account.identifier, epoch.uuidString]
                )
            )
        }
        XCTAssertEqual(
            withdrawnAfterSetTags,
            [sharedOnlyDeleted, sharedTwoTags]
        )
    }

    func testHugeHistoryIndexAndRetentionPerformanceBenchmark() async throws {
        let fixture = try IndexPerfTemporaryStore(in: self)
        let module = fixture.makeModule()
        let database = try await module.requiredDatabase()

        let totalEntries = 3_000
        let unprotectedCount = 600
        let protectedCount = totalEntries - unprotectedCount
        let syncRowCount = 1_500

        let account = ClipboardSyncAccount(
            container: "iCloud.dev.bybee.AnyDoor.bench",
            environment: "development",
            owner: "bench-owner"
        )
        let epoch = UUID()
        let keyID = UUID()

        let seeded = try await Self.seedBenchmarkStore(
            unprotectedCount: unprotectedCount,
            protectedCount: protectedCount,
            syncRowCount: syncRowCount,
            account: account,
            epoch: epoch,
            keyID: keyID,
            in: module
        )

        let clock = ContinuousClock()

        // 1. Partial delete of 600 unprotected entries (with 600 thumbnail payloads + 600 reset exclusions)
        //    out of 3,000 entries -> proportional threshold takes incremental FTS5 delete path
        //    and v35 thumbnail/legacy_cleanup/reset_exclusions indexes avoid full scans!
        let partialPreview = try await module.previewClearHistory(
            scope: .unprotectedOnly
        )
        XCTAssertEqual(partialPreview.affectedCount, unprotectedCount)
        let partialStart = clock.now
        let partialOutcome = try await module.confirm(partialPreview.token)
        let partialMs = Self.elapsedMilliseconds(since: partialStart, on: clock)
        XCTAssertEqual(partialOutcome, .applied(deletedCount: unprotectedCount))

        // Verify exact FTS5 search results after partial incremental delete:
        // Deleted marker returns 0 results; surviving markers return exact entries.
        let deletedSearch = try await module.page(
            ClipboardHistoryQuery(text: seeded.deletedSearchMarker)
        )
        XCTAssertTrue(deletedSearch.entries.isEmpty)
        let survivingSearch = try await module.page(
            ClipboardHistoryQuery(text: seeded.survivingSearchMarker)
        )
        XCTAssertEqual(survivingSearch.entries.count, 1)
        XCTAssertEqual(
            survivingSearch.entries.first?.id.value.uuidString.lowercased(),
            seeded.survivingMarkerEntryID
        )

        // 2. Scoped deleteTagDefinition for a tag attached to 10 entries out of 2,400 remaining entries.
        let deleteTagStart = clock.now
        let tagUpdate = try await module.deleteTagDefinition(id: seeded.smallTagID)
        let deleteTagMs = Self.elapsedMilliseconds(since: deleteTagStart, on: clock)
        XCTAssertEqual(tagUpdate.removedMembershipCount, 10)
        XCTAssertEqual(tagUpdate.unprotectedEntryCount, 10)

        // 3. Scoped setTags removing final selected tag from 1 synced entry among 1,500 synced entries.
        let setTagsStart = clock.now
        _ = try await module.apply(.setTags(seeded.syncedTagEntryID, []))
        let setTagsMs = Self.elapsedMilliseconds(since: setTagsStart, on: clock)
        let isWithdrawn = try await database.read { database in
            try ClipboardHistoryModule.isSyncWithdrawn(
                seeded.syncedTagSharedID,
                accountID: account.identifier,
                epoch: epoch.uuidString,
                in: database
            )
        }
        XCTAssertTrue(isWithdrawn)

        // 4. Indexed sync queries across 1,500 outbox / sync_entries / sync_versions rows.
        let control = ClipboardSyncControl(
            accountID: account.identifier,
            keyID: keyID,
            keyCheck: Data(repeating: 0x11, count: 32),
            epoch: epoch,
            phase: "active",
            serverToken: nil
        )
        let uploadBatchStart = clock.now
        let batch = try await module.nextSyncUploadBatch(
            account: account,
            control: control,
            maxItems: 40
        )
        let uploadBatchMs = Self.elapsedMilliseconds(since: uploadBatchStart, on: clock)
        XCTAssertNotNil(batch)

        let discoveredStart = clock.now
        try await module.rememberDiscoveredSyncRecords(
            seeded.discoveredProbeRecords,
            account: account
        )
        let discoveredMs = Self.elapsedMilliseconds(since: discoveredStart, on: clock)

        let deletionOutboxStart = clock.now
        try await database.write { database in
            try ClipboardHistoryModule.recordSyncDeletion(
                seeded.syncDeletionSubjectID,
                accountID: account.identifier,
                epoch: epoch.uuidString,
                recordID: "v1-\(UUID().uuidString.lowercased())",
                origin: "local",
                in: database
            )
        }
        let deletionOutboxMs = Self.elapsedMilliseconds(since: deletionOutboxStart, on: clock)

        // Integrity check after partial delete + tag delete + setTags + sync ops
        let midDiagnostics = try await module.storageDiagnostics()
        XCTAssertTrue(midDiagnostics.databaseIntegrityOK)
        XCTAssertTrue(midDiagnostics.foreignKeyIntegrityOK)
        XCTAssertTrue(midDiagnostics.cipherIntegrityOK)

        // 5. Full Clear All on remaining 2,400 entries -> takes proportional full FTS5 rebuild path.
        let clearAllPreview = try await module.previewClearHistory(
            scope: .includingProtected
        )
        XCTAssertEqual(clearAllPreview.affectedCount, protectedCount)
        let clearAllStart = clock.now
        let clearAllOutcome = try await module.confirm(clearAllPreview.token)
        let clearAllMs = Self.elapsedMilliseconds(since: clearAllStart, on: clock)
        XCTAssertEqual(clearAllOutcome, .applied(deletedCount: protectedCount))

        let remainingFTSRows = try await database.read { database in
            (
                try Int.fetchOne(
                    database,
                    sql: "SELECT COUNT(*) FROM clipboard_search_trigram"
                ) ?? -1,
                try Int.fetchOne(
                    database,
                    sql: "SELECT COUNT(*) FROM clipboard_search_short_grams"
                ) ?? -1
            )
        }
        XCTAssertEqual(remainingFTSRows.0, 0)
        XCTAssertEqual(remainingFTSRows.1, 0)

        let finalDiagnostics = try await module.storageDiagnostics()
        XCTAssertTrue(finalDiagnostics.databaseIntegrityOK)
        XCTAssertTrue(finalDiagnostics.foreignKeyIntegrityOK)
        XCTAssertTrue(finalDiagnostics.cipherIntegrityOK)

        print(
            String(
                format: "10WH_BENCH: partial_delete_600_of_3000_with_600_payloads_ms=%.2f delete_tag_def_10_of_2400_ms=%.2f set_tags_scoped_withdrawal_1500_sync_ms=%.2f next_sync_upload_batch_1500_ms=%.2f remember_discovered_50_of_1500_ms=%.2f record_sync_deletion_1500_ms=%.2f clear_all_2400_fts_rebuild_ms=%.2f",
                partialMs,
                deleteTagMs,
                setTagsMs,
                uploadBatchMs,
                discoveredMs,
                deletionOutboxMs,
                clearAllMs
            )
        )
    }

    // MARK: - Helpers

    private static func textRequest(
        _ value: String
    ) -> ClipboardHistoryCaptureRequest {
        ClipboardHistoryCaptureRequest(
            source: ClipboardHistoryCaptureSource(
                bundleIdentifier: "dev.bybee.AnyDoor.tests",
                displayName: "Tests"
            ),
            content: .text(value)
        )
    }

    private static func elapsedMilliseconds(
        since start: ContinuousClock.Instant,
        on clock: ContinuousClock
    ) -> Double {
        let duration = start.duration(to: clock.now)
        return Double(duration.components.seconds) * 1_000.0
            + Double(duration.components.attoseconds) / 1e15
    }

    private static func seedEntries(
        unprotectedCount: Int,
        protectedCount: Int,
        in module: ClipboardHistoryModule
    ) async throws {
        let database = try await module.requiredDatabase()
        try await database.write { database in
            let now = Date().timeIntervalSince1970
            let total = unprotectedCount + protectedCount
            for index in 0..<total {
                let id = UUID().uuidString.lowercased()
                let isProtected = index >= unprotectedCount
                let text = "threshold entry \(index) unique\(index)marker"
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_entries(
                            id, captured_at, last_captured_at, preview_text, is_favorite
                        ) VALUES (?, ?, ?, ?, ?)
                        """,
                    arguments: [id, now, now, text, isProtected ? 1 : 0]
                )
                try ClipboardHistoryModule.insertSearchField(
                    value: text,
                    kind: "exactText",
                    index: 0,
                    rankingGroup: 0,
                    entryID: id,
                    into: database
                )
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_retention_state(
                            entry_id, retention_started_at, is_protected
                        ) VALUES (?, ?, ?)
                        """,
                    arguments: [id, now, isProtected ? 1 : 0]
                )
            }
            try ClipboardHistoryModule.bumpSearchIndexGeneration(in: database)
        }
    }

    private static func seedActiveSyncScope(
        account: ClipboardSyncAccount,
        epoch: UUID,
        selectedTagIDs: [String],
        sharedEntries: [(sharedID: String, localEntryID: String)],
        in module: ClipboardHistoryModule
    ) async throws {
        let control = ClipboardSyncControl(
            accountID: account.identifier,
            keyID: UUID(),
            keyCheck: Data(repeating: 0xAA, count: 32),
            epoch: epoch,
            phase: "active",
            serverToken: nil
        )
        let stateData = try JSONEncoder().encode(
            ClipboardSyncAccountState(account: account, control: control)
        )
        let database = try await module.requiredDatabase()
        try await database.write { database in
            try database.execute(
                sql: "UPDATE clipboard_sync_settings SET enabled = 1, account_id = ? WHERE id = 1",
                arguments: [account.identifier]
            )
            try database.execute(
                sql: "INSERT INTO clipboard_sync_accounts(id, state) VALUES (?, ?)",
                arguments: [account.identifier, stateData]
            )
            for tagID in selectedTagIDs {
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_sync_tags(account_id, tag_id, selected, locally_authorized)
                        VALUES (?, ?, 1, 1)
                        """,
                    arguments: [account.identifier, tagID]
                )
            }
            for item in sharedEntries {
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_sync_entries(
                            account_id, epoch, shared_id, local_entry_id, record_id, origin
                        ) VALUES (?, ?, ?, ?, ?, 'local')
                        """,
                    arguments: [
                        account.identifier,
                        epoch.uuidString,
                        item.sharedID,
                        item.localEntryID,
                        "v1-\(UUID().uuidString.lowercased())",
                    ]
                )
            }
        }
    }

    private struct SeededBenchmarkData: Sendable {
        let deletedSearchMarker: String
        let survivingSearchMarker: String
        let survivingMarkerEntryID: String
        let smallTagID: String
        let syncedTagEntryID: ClipboardHistoryEntryID
        let syncedTagSharedID: String
        let discoveredProbeRecords: [ClipboardSyncRemoteRecord]
        let syncDeletionSubjectID: String
    }

    private static func seedBenchmarkStore(
        unprotectedCount: Int,
        protectedCount: Int,
        syncRowCount: Int,
        account: ClipboardSyncAccount,
        epoch: UUID,
        keyID: UUID,
        in module: ClipboardHistoryModule
    ) async throws -> SeededBenchmarkData {
        let database = try await module.requiredDatabase()
        let control = ClipboardSyncControl(
            accountID: account.identifier,
            keyID: keyID,
            keyCheck: Data(repeating: 0x11, count: 32),
            epoch: epoch,
            phase: "active",
            serverToken: nil
        )
        let stateData = try JSONEncoder().encode(
            ClipboardSyncAccountState(account: account, control: control)
        )
        let smallTagID = "bench-small-tag"
        let syncedTagID = "bench-synced-tag"

        return try await database.write { database in
            let encoder = JSONEncoder()
            let now = Date().timeIntervalSince1970
            try database.execute(
                sql: "UPDATE clipboard_sync_settings SET enabled = 1, account_id = ? WHERE id = 1",
                arguments: [account.identifier]
            )
            try database.execute(
                sql: "INSERT INTO clipboard_sync_accounts(id, state) VALUES (?, ?)",
                arguments: [account.identifier, stateData]
            )
            try database.execute(
                sql: """
                    INSERT INTO clipboard_tag_definitions(id, display_name, display_order)
                    VALUES (?, 'Small Tag', 0), (?, 'Synced Tag', 1)
                    """,
                arguments: [smallTagID, syncedTagID]
            )
            try database.execute(
                sql: """
                    INSERT INTO clipboard_sync_tags(account_id, tag_id, selected, locally_authorized)
                    VALUES (?, ?, 1, 1)
                    """,
                arguments: [account.identifier, syncedTagID]
            )

            let deletedMarker = "zzdeletedbenchmarker991"
            let survivingMarker = "zzsurvivingbenchmarker773"
            var survivingMarkerEntryID = ""
            var protectedEntryUUIDs: [UUID] = []
            protectedEntryUUIDs.reserveCapacity(protectedCount)

            let total = unprotectedCount + protectedCount
            for index in 0..<total {
                let entryUUID = UUID()
                let id = entryUUID.uuidString.lowercased()
                let isUnprotected = index < unprotectedCount
                var payloadID: String?
                if isUnprotected {
                    let pid = UUID().uuidString.lowercased()
                    payloadID = pid
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_payloads(
                                id, relative_path, kind, crypto_version, plaintext_byte_count, created_at
                            ) VALUES (?, ?, 'thumbnail', 1, 1024, ?)
                            """,
                        arguments: [pid, "bench-\(pid).payload", now]
                    )
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_legacy_cleanup(
                                relative_path, proof_kind, payload_id, plaintext_byte_count, sha256, is_cleaned
                            ) VALUES (?, 'migrated', ?, 1024, ?, 0)
                            """,
                        arguments: ["legacy-\(pid).bin", pid, Data(repeating: 0x22, count: 32)]
                    )
                }

                let text: String
                if index == 0 {
                    text = "alpha bench row \(deletedMarker) payload"
                } else if index == unprotectedCount {
                    text = "omega bench row \(survivingMarker) payload"
                    survivingMarkerEntryID = id
                } else {
                    text = "clipboard benchmark entry number \(index) sample content alpha beta"
                }

                // First 10 protected entries are protected solely via smallTagID (not favorite)
                // so deleting smallTagID unprotects exactly 10 entries.
                let protectedIndex = index - unprotectedCount
                let isSmallTagEntry = !isUnprotected && protectedIndex < 10
                let isFavorite = !isUnprotected && !isSmallTagEntry

                try database.execute(
                    sql: """
                        INSERT INTO clipboard_entries(
                            id, captured_at, last_captured_at, preview_text, is_favorite, thumbnail_payload_id
                        ) VALUES (?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [id, now - Double(total - index), now - Double(total - index), text, isFavorite ? 1 : 0, payloadID]
                )
                try database.execute(
                    sql: "INSERT INTO clipboard_entry_facets(entry_id, facet) VALUES (?, 'text')",
                    arguments: [id]
                )
                try ClipboardHistoryModule.insertSearchField(
                    value: text,
                    kind: "exactText",
                    index: 0,
                    rankingGroup: 0,
                    entryID: id,
                    into: database
                )
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_retention_state(
                            entry_id, retention_started_at, is_protected
                        ) VALUES (?, ?, ?)
                        """,
                    arguments: [id, now - 3_600, isUnprotected ? 0 : 1]
                )

                if isUnprotected {
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_sync_reset_exclusions(account_id, local_entry_id)
                            VALUES (?, ?)
                            """,
                        arguments: [account.identifier, id]
                    )
                } else {
                    protectedEntryUUIDs.append(entryUUID)
                    if isSmallTagEntry {
                        try database.execute(
                            sql: "INSERT INTO clipboard_entry_tags(entry_id, tag_id) VALUES (?, ?)",
                            arguments: [id, smallTagID]
                        )
                    }
                }
            }

            // Seed 1,500 sync_entries, outbox rows, versions, and 300 file_versions.
            var discoveredProbeRecords: [ClipboardSyncRemoteRecord] = []
            discoveredProbeRecords.reserveCapacity(50)
            var syncedTagEntryID = ClipboardHistoryEntryID(UUID())
            var syncedTagSharedID = ""
            var syncDeletionSubjectID = ""

            for i in 0..<syncRowCount {
                let localUUID = protectedEntryUUIDs[10 + i]
                let localID = localUUID.uuidString.lowercased()
                let sharedID = UUID().uuidString.lowercased()
                let recordID = "v1-\(UUID().uuidString.lowercased())"
                let outboxRecordID = "v1-\(UUID().uuidString.lowercased())"
                let acknowledged = i < (syncRowCount - 20) ? 1 : 0

                if i == 0 {
                    syncedTagEntryID = ClipboardHistoryEntryID(localUUID)
                    syncedTagSharedID = sharedID
                    try database.execute(
                        sql: "INSERT INTO clipboard_entry_tags(entry_id, tag_id) VALUES (?, ?)",
                        arguments: [localID, syncedTagID]
                    )
                }
                if i == 1 {
                    syncDeletionSubjectID = sharedID
                }

                try database.execute(
                    sql: """
                        INSERT INTO clipboard_sync_entries(
                            account_id, epoch, shared_id, local_entry_id, record_id, origin
                        ) VALUES (?, ?, ?, ?, ?, 'local')
                        """,
                    arguments: [account.identifier, epoch.uuidString, sharedID, localID, recordID]
                )

                let remoteRecord = ClipboardSyncRemoteRecord(
                    recordID: outboxRecordID,
                    operationID: UUID(),
                    epoch: epoch,
                    keyID: keyID,
                    kind: .entry,
                    chunkCount: 1,
                    encryptedByteCount: 256,
                    digest: Data(repeating: 0x33, count: 32)
                )
                let metadata = try encoder.encode(remoteRecord)
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_sync_outbox(
                            record_id, account_id, epoch, subject_id, kind, metadata, acknowledged
                        ) VALUES (?, ?, ?, ?, 'entry', ?, ?)
                        """,
                    arguments: [
                        outboxRecordID,
                        account.identifier,
                        epoch.uuidString,
                        sharedID,
                        metadata,
                        acknowledged,
                    ]
                )
                if acknowledged == 0 {
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_sync_chunks(record_id, chunk_index, ciphertext)
                            VALUES (?, 0, ?)
                            """,
                        arguments: [outboxRecordID, Data(repeating: 0x44, count: 64)]
                    )
                }

                if i < 600 {
                    let versionRecordID = "v1-\(UUID().uuidString.lowercased())"
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_sync_versions(
                                account_id, epoch, subject_id, version_id, parents, kind, content, created_at, origin, record_id
                            ) VALUES (?, ?, ?, ?, ?, 'text', ?, ?, 'local', ?)
                            """,
                        arguments: [
                            account.identifier,
                            epoch.uuidString,
                            sharedID,
                            UUID().uuidString.lowercased(),
                            Data("[]".utf8),
                            Data("{}".utf8),
                            now,
                            versionRecordID,
                        ]
                    )
                    if i < 25 {
                        discoveredProbeRecords.append(
                            ClipboardSyncRemoteRecord(
                                recordID: versionRecordID,
                                operationID: UUID(),
                                epoch: epoch,
                                keyID: keyID,
                                kind: .entry,
                                chunkCount: 1,
                                encryptedByteCount: 128,
                                digest: Data(repeating: 0x55, count: 32)
                            )
                        )
                    }
                }
                if i < 25 {
                    discoveredProbeRecords.append(
                        ClipboardSyncRemoteRecord(
                            recordID: recordID,
                            operationID: UUID(),
                            epoch: epoch,
                            keyID: keyID,
                            kind: .entry,
                            chunkCount: 1,
                            encryptedByteCount: 128,
                            digest: Data(repeating: 0x66, count: 32)
                        )
                    )
                }
                if i < 300 {
                    try database.execute(
                        sql: """
                            INSERT INTO clipboard_sync_file_versions(
                                account_id, epoch, object_id, version_id, descriptor, transfer_state, publication_record_id
                            ) VALUES (?, ?, ?, ?, ?, 'complete', ?)
                            """,
                        arguments: [
                            account.identifier,
                            epoch.uuidString,
                            UUID().uuidString.lowercased(),
                            UUID().uuidString.lowercased(),
                            Data("{}".utf8),
                            outboxRecordID,
                        ]
                    )
                }
            }

            try ClipboardHistoryModule.bumpSearchIndexGeneration(in: database)
            return SeededBenchmarkData(
                deletedSearchMarker: deletedMarker,
                survivingSearchMarker: survivingMarker,
                survivingMarkerEntryID: survivingMarkerEntryID,
                smallTagID: smallTagID,
                syncedTagEntryID: syncedTagEntryID,
                syncedTagSharedID: syncedTagSharedID,
                discoveredProbeRecords: discoveredProbeRecords,
                syncDeletionSubjectID: syncDeletionSubjectID
            )
        }
    }
}

private final class IndexPerfTemporaryStore {
    private let testCase: XCTestCase
    let url: URL
    private let keyStore = IndexPerfKeyStore()

    init(in testCase: XCTestCase) throws {
        self.testCase = testCase
        url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "AnyDoor-ClipboardIndexPerf-\(UUID().uuidString)"
        )
        testCase.removeClipboardHistoryDirectoryAfterTest(url)
    }

    func makeModule(
        clock: IndexPerfClock = IndexPerfClock(Date()),
        faults: Set<ClipboardHistoryFaultPoint> = []
    ) -> ClipboardHistoryModule {
        testCase.trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: url,
                keyStore: keyStore,
                faultInjector: ClipboardHistoryFaultInjector(points: faults),
                now: { clock.now }
            )
        )
    }
}

private final class IndexPerfKeyStore:
    ClipboardHistoryMasterKeyStoring,
    @unchecked Sendable
{
    private let key = Data(repeating: 0x73, count: 32)

    func load() -> ClipboardHistoryMasterKeyResult { .key(key) }
    func create() -> ClipboardHistoryMasterKeyResult { .key(key) }
    func delete() -> ClipboardHistoryMasterKeyResult { .missing }
}

private final class IndexPerfClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        set {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    init(_ now: Date) {
        value = now
    }
}
