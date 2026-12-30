import Foundation
import GRDB

extension ClipboardHistoryModule {
    struct StorageDiagnostics: Equatable, Sendable {
        let appliedMigrations: [String]
        let journalMode: String
        let foreignKeysEnabled: Bool
        let autoVacuumMode: Int
        let secureDeleteEnabled: Bool
        let databaseIntegrityOK: Bool
        let foreignKeyIntegrityOK: Bool
        let cipherIntegrityOK: Bool
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1_foundation") { database in
            try database.create(table: "clipboard_history_foundation") { table in
                table.autoIncrementedPrimaryKey("id")
            }
        }
        migrator.registerMigration("v2_encrypted_store") { database in
            try createEncryptedStoreSchema(in: database)
        }
        migrator.registerMigration("v3_file_reference_identity") { database in
            try database.alter(table: "clipboard_file_members") { table in
                table.add(column: "identity_data", .blob)
            }
        }
        migrator.registerMigration("v4_capture_source_provenance") { database in
            try database.alter(table: "clipboard_entries") { table in
                table.add(
                    column: "source_provenance",
                    .text
                ).notNull().defaults(to: "unknown")
            }
        }
        migrator.registerMigration("v5_indexed_search") { database in
            try createSearchIndexSchema(in: database)
        }
        migrator.registerMigration("v6_retention_and_mutations") { database in
            try createRetentionMutationSchema(in: database)
        }
        migrator.registerMigration("v7_derived_indexing") { database in
            try database.execute(
                sql: """
                    INSERT INTO clipboard_maintenance_metadata(
                        key, integer_value
                    ) VALUES ('automaticImageTextIndexingEnabled', 0)
                    ON CONFLICT(key) DO NOTHING
                    """
            )
        }
        migrator.registerMigration("v8_legacy_migration") { database in
            try database.alter(table: "clipboard_entries") { table in
                table.add(
                    column: "recency_order",
                    .integer
                ).notNull().defaults(to: 0)
            }
            try database.alter(table: "clipboard_file_members") { table in
                table.add(
                    column: "reference_provenance",
                    .text
                ).notNull().defaults(to: "ordinary")
            }
            try database.alter(table: "clipboard_tag_definitions") { table in
                table.add(
                    column: "display_name",
                    .text
                ).notNull().defaults(to: "")
                table.add(
                    column: "display_order",
                    .integer
                ).notNull().defaults(to: 0)
            }
            try database.create(
                table: "clipboard_legacy_cleanup",
                options: .withoutRowID
            ) { table in
                table.primaryKey("relative_path", .text)
                table.column("proof_kind", .text).notNull()
                table.column("payload_id", .text)
                    .references(
                        "clipboard_payloads",
                        onDelete: .setNull
                    )
                table.column("current_path", .text)
                table.column("plaintext_byte_count", .integer).notNull()
                table.column("sha256", .blob).notNull()
                table.column("is_cleaned", .boolean)
                    .notNull()
                    .defaults(to: false)
            }
        }
        migrator.registerMigration("v9_retention_delete_index") { database in
            try database.execute(
                sql: """
                    CREATE INDEX clipboard_duplicate_candidates_entry
                    ON clipboard_duplicate_candidates(entry_id)
                    """
            )
        }
        migrator.registerMigration("v10_recency_paging_index") { database in
            try database.execute(
                sql: "DROP INDEX clipboard_entries_recency"
            )
            try database.execute(
                sql: """
                    CREATE INDEX clipboard_entries_recency
                    ON clipboard_entries(
                        last_captured_at DESC,
                        recency_order DESC,
                        id DESC
                    )
                    """
            )
        }
        migrator.registerMigration("v11_bounded_preview_text") { database in
            // Rows captured before the preview bound existed still carry the
            // whole canonical text, which is exactly what makes the wall
            // unusable — including the wall the user would need in order to
            // delete such an entry. Cut them down to the same bound every
            // writer now applies; the content itself is untouched.
            try database.execute(
                sql: """
                    UPDATE clipboard_entries
                    SET preview_text = substr(preview_text, 1, \(
                        previewTextCharacterLimit
                    ))
                    WHERE preview_text IS NOT NULL
                      AND length(preview_text) > \(previewTextCharacterLimit)
                    """
            )
        }
        migrator.registerMigration("v12_video_facet") { database in
            // Stream saved metadata so existing video entries gain the filter
            // without reading their files, payloads, or bookmarks into memory.
            let members = try Row.fetchCursor(database, sql: """
                SELECT entry_id, resource_type, captured_path
                FROM clipboard_file_members
                """)
            while let member = try members.next() {
                let resourceType: String? = member["resource_type"]
                let capturedPath: String = member["captured_path"]
                guard ClipboardHistoryFileClassification.facets(
                    resourceType: resourceType, capturedPath: capturedPath
                ).contains(.video) else { continue }
                let entryID: String = member["entry_id"]
                try database.execute(sql: """
                    INSERT OR IGNORE INTO clipboard_entry_facets(entry_id, facet)
                    VALUES (?, 'video')
                    """, arguments: [entryID])
            }
        }
        migrator.registerMigration("v13_ocr_facet") { database in
            // OCR Facet Provenance backfill: the search index already records
            // which text came from AnyDoor's own screen text recognition, so
            // existing entries gain the filter without reading any payload.
            // Automatic Image Text Indexing stamps the same field kind on
            // bitmap entries; those own a derived OCR job row, which only a
            // bitmap capture ever gets, and stay out because recognized text
            // inside an image is not OCR Facet Provenance. The backfill is
            // knowingly partial: duplicate reuse, text edits, and the legacy
            // migration leave no `ocr` field behind. Stream ids so the index
            // is never held in memory; repeated fields collapse on insert.
            let entryIDs = try String.fetchCursor(database, sql: """
                SELECT search.entry_id
                FROM clipboard_search_fields AS search
                WHERE search.field_kind = 'ocr'
                  AND NOT EXISTS (
                    SELECT 1
                    FROM clipboard_derived_jobs AS job
                    WHERE job.entry_id = search.entry_id
                      AND job.kind = 'ocr'
                  )
                """)
            while let entryID = try entryIDs.next() {
                try database.execute(sql: """
                    INSERT OR IGNORE INTO clipboard_entry_facets(entry_id, facet)
                    VALUES (?, 'ocr')
                    """, arguments: [entryID])
            }
        }
        migrator.registerMigration("v14_clipboard_sync") { database in
            try Self.createSyncSchema(in: database)
        }
        migrator.registerMigration("v15_clipboard_sync_tags") { database in
            try Self.createSyncTagSchema(in: database)
        }
        migrator.registerMigration("v16_clipboard_sync_recovery") { database in
            try database.execute(sql: """
                CREATE TABLE clipboard_sync_recovery (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    phase BLOB,
                    retry_not_before REAL
                );
                INSERT INTO clipboard_sync_recovery(id) VALUES (1);
                """)
        }
        migrator.registerMigration("v17_clipboard_sync_content") { database in
            try Self.createSyncContentSchema(in: database)
        }
        migrator.registerMigration("v18_clipboard_sync_versions") { database in
            try Self.createSyncVersionSchema(in: database)
        }
        migrator.registerMigration("v19_clipboard_sync_files") { database in
            try Self.createSyncFileSchema(in: database)
        }
        migrator.registerMigration("v20_clipboard_sync_reset") { database in
            try database.execute(sql: """
                CREATE TABLE clipboard_sync_reset (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    activation_authorized INTEGER NOT NULL DEFAULT 0
                );
                INSERT INTO clipboard_sync_reset(id) VALUES (1);
                CREATE TABLE clipboard_sync_resets (
                    account_id TEXT PRIMARY KEY NOT NULL,
                    journal BLOB NOT NULL
                ) WITHOUT ROWID;
                CREATE TABLE clipboard_sync_reset_exclusions (
                    account_id TEXT NOT NULL,
                    local_entry_id TEXT NOT NULL REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    PRIMARY KEY(account_id, local_entry_id)
                ) WITHOUT ROWID;
                """)
        }
        migrator.registerMigration("v21_clipboard_sync_withdrawal") { database in
            try Self.createSyncWithdrawalSchema(in: database)
        }
        migrator.registerMigration("v22_clipboard_sync_deletion") { database in
            try Self.createSyncDeletionSchema(in: database)
        }
        migrator.registerMigration("v23_clipboard_sync_downloads") { database in
            try Self.createSyncDownloadSchema(in: database)
        }
        migrator.registerMigration("v24_clipboard_linked_locations") { database in
            try Self.createLinkedFileSchema(in: database)
        }
        migrator.registerMigration("v25_clipboard_sync_file_identity") { database in
            try Self.createLinkedFileIdentitySchema(in: database)
        }
        migrator.registerMigration("v26_clipboard_sync_file_conflicts") { database in
            try Self.createSyncFileConflictSchema(in: database)
        }
        migrator.registerMigration("v27_clipboard_sync_directory_versions") { database in
            // Keep advertised descriptors immutable. Locally owned trees from
            // the old unsupported format publish a new child version on resume.
            try database.execute(sql: """
                UPDATE clipboard_sync_file_versions SET transfer_state = 'pendingUpload'
                WHERE transfer_state = 'unsupportedKind' AND local_bookmark IS NOT NULL AND local_identity IS NOT NULL
                """)
        }
        migrator.registerMigration("v28_clipboard_sync_application_updates") { database in
            try Self.createApplicationUpdateSchema(in: database)
        }
        migrator.registerMigration("v29_clipboard_sync_file_lifecycle") { database in
            try Self.createSyncFileLifecycleSchema(in: database)
        }
        migrator.registerMigration("v30_clipboard_sync_file_retries") { database in
            try Self.createSyncFileRetrySchema(in: database)
        }
        migrator.registerMigration("v31_legacy_tag_recovery") { database in
            try Self.createLegacyTagRecoverySchema(in: database)
        }
        migrator.registerMigration("v32_working_output_recovery") { database in
            try Self.createWorkingOutputRecoverySchema(in: database)
        }
        migrator.registerMigration("v33_clipboard_sync_page_indexes") { database in
            try database.execute(sql: """
                CREATE INDEX clipboard_sync_entries_local_entry
                    ON clipboard_sync_entries(local_entry_id, account_id, epoch);
                CREATE INDEX clipboard_sync_file_members_entry
                    ON clipboard_sync_file_members(entry_id, account_id, epoch);
                """)
        }
        migrator.registerMigration("v34_working_output_members") { database in
            try Self.createWorkingOutputMemberSchema(in: database)
        }
        migrator.registerMigration("v35_performance_indexes") { database in
            try database.execute(sql: """
                CREATE INDEX IF NOT EXISTS clipboard_entries_thumbnail_payload
                    ON clipboard_entries(thumbnail_payload_id)
                    WHERE thumbnail_payload_id IS NOT NULL;
                CREATE INDEX IF NOT EXISTS clipboard_legacy_cleanup_payload
                    ON clipboard_legacy_cleanup(payload_id)
                    WHERE payload_id IS NOT NULL;
                CREATE INDEX IF NOT EXISTS clipboard_sync_reset_exclusions_entry
                    ON clipboard_sync_reset_exclusions(local_entry_id);
                CREATE INDEX IF NOT EXISTS clipboard_sync_outbox_pending
                    ON clipboard_sync_outbox(account_id, epoch, acknowledged, kind);
                CREATE INDEX IF NOT EXISTS clipboard_sync_outbox_subject
                    ON clipboard_sync_outbox(account_id, epoch, subject_id);
                CREATE INDEX IF NOT EXISTS clipboard_sync_entries_record
                    ON clipboard_sync_entries(account_id, epoch, record_id);
                CREATE INDEX IF NOT EXISTS clipboard_sync_versions_record
                    ON clipboard_sync_versions(account_id, epoch, record_id)
                    WHERE record_id IS NOT NULL;
                CREATE INDEX IF NOT EXISTS clipboard_sync_file_versions_pub
                    ON clipboard_sync_file_versions(publication_record_id)
                    WHERE publication_record_id IS NOT NULL;
                """)
        }
        return migrator
    }

    func storageDiagnostics() throws -> StorageDiagnostics {
        let database = try requiredDatabase()
        return try database.read { database in
            let migrations = try String.fetchAll(
                database,
                sql: """
                    SELECT identifier
                    FROM grdb_migrations
                    ORDER BY rowid
                    """
            )
            let journalMode =
                try String.fetchOne(
                    database,
                    sql: "PRAGMA journal_mode"
                ) ?? ""
            let foreignKeysEnabled =
                try Int.fetchOne(
                    database,
                    sql: "PRAGMA foreign_keys"
                ) == 1
            let autoVacuumMode =
                try Int.fetchOne(
                    database,
                    sql: "PRAGMA auto_vacuum"
                ) ?? 0
            let secureDeleteEnabled =
                try Int.fetchOne(
                    database,
                    sql: "PRAGMA secure_delete"
                ) == 1
            let databaseIntegrity = try String.fetchAll(
                database,
                sql: "PRAGMA integrity_check"
            )
            let foreignKeyFailures = try Row.fetchAll(
                database,
                sql: "PRAGMA foreign_key_check"
            )
            let cipherFailures = try String.fetchAll(
                database,
                sql: "PRAGMA cipher_integrity_check"
            )

            return StorageDiagnostics(
                appliedMigrations: migrations,
                journalMode: journalMode,
                foreignKeysEnabled: foreignKeysEnabled,
                autoVacuumMode: autoVacuumMode,
                secureDeleteEnabled: secureDeleteEnabled,
                databaseIntegrityOK: databaseIntegrity == ["ok"],
                foreignKeyIntegrityOK: foreignKeyFailures.isEmpty,
                cipherIntegrityOK: cipherFailures.isEmpty || cipherFailures == ["ok"]
            )
        }
    }

    private static func createRetentionMutationSchema(
        in database: Database
    ) throws {
        try database.create(table: "clipboard_tag_definitions") { table in
            table.primaryKey("id", .text)
        }
        try database.execute(
            sql: """
                CREATE INDEX clipboard_retention_expiry
                ON clipboard_retention_state(
                    is_protected,
                    retention_started_at,
                    entry_id
                )
                """
        )
        for (key, textValue) in [
            ("retentionPeriod", ClipboardHistoryRetentionPeriod.default.rawValue)
        ] {
            try database.execute(
                sql: """
                    INSERT INTO clipboard_maintenance_metadata(key, text_value)
                    VALUES (?, ?)
                    ON CONFLICT(key) DO NOTHING
                    """,
                arguments: [key, textValue]
            )
        }
        try database.execute(
            sql: """
                INSERT INTO clipboard_maintenance_metadata(key, integer_value)
                VALUES ('historyRevision', 0)
                ON CONFLICT(key) DO NOTHING
                """
        )
    }
}

extension ClipboardHistoryModule {
    fileprivate static func createEncryptedStoreSchema(in database: Database) throws {
        try database.execute(
            sql: """
                CREATE TABLE clipboard_entries (
                    id TEXT PRIMARY KEY NOT NULL,
                    captured_at DOUBLE NOT NULL,
                    last_captured_at DOUBLE NOT NULL,
                    source_bundle_id TEXT,
                    source_display_name TEXT,
                    preview_text TEXT,
                    is_favorite INTEGER NOT NULL DEFAULT 0
                        CHECK (is_favorite IN (0, 1)),
                    edited_at DOUBLE,
                    thumbnail_payload_id TEXT
                        REFERENCES clipboard_payloads(id) ON DELETE RESTRICT
                )
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_items (
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    item_index INTEGER NOT NULL CHECK (item_index >= 0),
                    PRIMARY KEY (entry_id, item_index)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_payloads (
                    id TEXT PRIMARY KEY NOT NULL,
                    relative_path TEXT NOT NULL UNIQUE,
                    kind TEXT NOT NULL
                        CHECK (kind IN ('bitmap', 'thumbnail', 'legacyOwnedFile')),
                    crypto_version INTEGER NOT NULL CHECK (crypto_version > 0),
                    plaintext_byte_count INTEGER NOT NULL
                        CHECK (plaintext_byte_count >= 0),
                    created_at DOUBLE NOT NULL
                )
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_representations (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    entry_id TEXT NOT NULL,
                    item_index INTEGER NOT NULL,
                    representation_index INTEGER NOT NULL
                        CHECK (representation_index >= 0),
                    kind TEXT NOT NULL,
                    type_identifier TEXT NOT NULL,
                    text_value TEXT,
                    data_value BLOB,
                    payload_id TEXT
                        REFERENCES clipboard_payloads(id) ON DELETE RESTRICT,
                    FOREIGN KEY (entry_id, item_index)
                        REFERENCES clipboard_items(entry_id, item_index)
                        ON DELETE CASCADE,
                    UNIQUE (entry_id, item_index, representation_index),
                    CHECK (
                        (text_value IS NOT NULL) +
                        (data_value IS NOT NULL) +
                        (payload_id IS NOT NULL) = 1
                    )
                )
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_entry_facets (
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    facet TEXT NOT NULL,
                    PRIMARY KEY (entry_id, facet)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_file_members (
                    entry_id TEXT NOT NULL,
                    item_index INTEGER NOT NULL,
                    member_index INTEGER NOT NULL CHECK (member_index >= 0),
                    captured_path TEXT NOT NULL,
                    current_path TEXT,
                    display_name TEXT NOT NULL,
                    bookmark_data BLOB,
                    resource_type TEXT,
                    availability TEXT NOT NULL,
                    payload_id TEXT
                        REFERENCES clipboard_payloads(id) ON DELETE RESTRICT,
                    FOREIGN KEY (entry_id, item_index)
                        REFERENCES clipboard_items(entry_id, item_index)
                        ON DELETE CASCADE,
                    PRIMARY KEY (entry_id, item_index, member_index)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_search_fields (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    field_kind TEXT NOT NULL,
                    field_index INTEGER NOT NULL CHECK (field_index >= 0),
                    value TEXT NOT NULL,
                    normalized_value TEXT NOT NULL,
                    ranking_group INTEGER NOT NULL,
                    UNIQUE (entry_id, field_kind, field_index)
                )
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_entry_tags (
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    tag_id TEXT NOT NULL,
                    PRIMARY KEY (entry_id, tag_id)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_duplicate_candidates (
                    fingerprint BLOB NOT NULL,
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    canonical_byte_count INTEGER NOT NULL
                        CHECK (canonical_byte_count >= 0),
                    created_at DOUBLE NOT NULL,
                    PRIMARY KEY (fingerprint, entry_id)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_derived_jobs (
                    entry_id TEXT NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL CHECK (kind IN ('ocr', 'qr')),
                    state TEXT NOT NULL
                        CHECK (state IN ('pending', 'running', 'succeeded', 'failed')),
                    attempt_count INTEGER NOT NULL DEFAULT 0
                        CHECK (attempt_count BETWEEN 0 AND 3),
                    eligible_generation INTEGER NOT NULL,
                    next_attempt_at DOUBLE,
                    PRIMARY KEY (entry_id, kind)
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_retention_state (
                    entry_id TEXT PRIMARY KEY NOT NULL
                        REFERENCES clipboard_entries(id) ON DELETE CASCADE,
                    retention_started_at DOUBLE NOT NULL,
                    is_protected INTEGER NOT NULL DEFAULT 0
                        CHECK (is_protected IN (0, 1))
                ) WITHOUT ROWID
                """
        )
        try database.execute(
            sql: """
                CREATE TABLE clipboard_maintenance_metadata (
                    key TEXT PRIMARY KEY NOT NULL,
                    integer_value INTEGER,
                    real_value DOUBLE,
                    text_value TEXT,
                    data_value BLOB,
                    CHECK (
                        (integer_value IS NOT NULL) +
                        (real_value IS NOT NULL) +
                        (text_value IS NOT NULL) +
                        (data_value IS NOT NULL) <= 1
                    )
                ) WITHOUT ROWID
                """
        )

        try database.execute(
            sql: """
                CREATE INDEX clipboard_entries_recency
                ON clipboard_entries(last_captured_at DESC, id DESC)
                """
        )
        try database.execute(
            sql: """
                CREATE INDEX clipboard_representations_payload
                ON clipboard_representations(payload_id)
                WHERE payload_id IS NOT NULL
                """
        )
        try database.execute(
            sql: """
                CREATE INDEX clipboard_file_members_payload
                ON clipboard_file_members(payload_id)
                WHERE payload_id IS NOT NULL
                """
        )
        try database.execute(
            sql: """
                CREATE INDEX clipboard_search_fields_entry
                ON clipboard_search_fields(entry_id)
                """
        )
        try database.execute(
            sql: """
                CREATE INDEX clipboard_derived_jobs_state
                ON clipboard_derived_jobs(state, next_attempt_at)
                """
        )
        try database.execute(
            sql: """
                INSERT INTO clipboard_maintenance_metadata(key, integer_value)
                VALUES ('schemaGeneration', 2)
                """
        )
    }
}
