import CloudKit
import CryptoKit
import Foundation
import GRDB
import XCTest
import ClipboardHistoryTestSupport
import os

@testable import ClipboardHistory

final class ClipboardHistorySyncNetworkPerformanceTests: XCTestCase {
    func testBatchedPurgeManyBenchmark500RetiredRecords() async throws {
        let recordCount = 500
        let account = Self.nativeAccount
        let epoch = UUID()
        let keyID = UUID()
        let keyCheck = Data(repeating: 0x42, count: 32)
        let records = (0..<recordCount).map { index in
            Self.makeRemoteRecord(index: index, epoch: epoch, keyID: keyID)
        }
        let tombstoneID = CKRecord.ID(
            recordName: "tombstone.preserved",
            zoneID: Self.zoneID(for: account)
        )

        // Baseline: serial single-record purge (500 records, 0.5ms simulated RTT per RPC).
        let serialStore = NativeCloudKitPurgeStore(
            account: account,
            epoch: epoch,
            keyID: keyID,
            keyCheck: keyCheck,
            simulatedLatency: .microseconds(500)
        )
        serialStore.seed(records: records, extraPreservedIDs: [tombstoneID])
        let serialCloud = ClipboardSyncCloudKit(nativeOperations: serialStore.operations)
        let observedSerialControl = try await serialCloud.control(for: account)
        var serialControl = try XCTUnwrap(observedSerialControl)
        serialStore.resetCounters()

        let serialStart = ContinuousClock.now
        for record in records {
            serialControl = try await serialCloud.purge(record, for: account, control: serialControl)
        }
        let serialElapsed = serialStart.duration(to: .now)
        let serialMetrics = serialStore.snapshot()
        XCTAssertEqual(serialMetrics.chunksBeforeManifestViolations, 0)
        XCTAssertEqual(serialMetrics.remainingContentRecords, 0)
        XCTAssertTrue(serialStore.hasRecord(tombstoneID))
        XCTAssertTrue(serialStore.hasControlRecord())

        // Candidate: batched wave purgeMany (max 99 records / 99 chunks per wave).
        let batchedStore = NativeCloudKitPurgeStore(
            account: account,
            epoch: epoch,
            keyID: keyID,
            keyCheck: keyCheck,
            simulatedLatency: .microseconds(500)
        )
        batchedStore.seed(records: records, extraPreservedIDs: [tombstoneID])
        let batchedCloud = ClipboardSyncCloudKit(nativeOperations: batchedStore.operations)
        let observedBatchedControl = try await batchedCloud.control(for: account)
        var batchedControl = try XCTUnwrap(observedBatchedControl)
        batchedStore.resetCounters()

        let batchedStart = ContinuousClock.now
        for start in stride(from: 0, to: records.count, by: ClipboardHistoryModule.maxPurgeBatchRecords) {
            let end = min(start + ClipboardHistoryModule.maxPurgeBatchRecords, records.count)
            let wave = Array(records[start..<end])
            batchedControl = try await batchedCloud.purgeMany(wave, for: account, control: batchedControl)
        }
        let batchedElapsed = batchedStart.duration(to: .now)
        let batchedMetrics = batchedStore.snapshot()

        XCTAssertEqual(batchedMetrics.chunksBeforeManifestViolations, 0)
        XCTAssertEqual(batchedMetrics.remainingContentRecords, 0)
        XCTAssertTrue(batchedStore.hasRecord(tombstoneID), "Tombstones must never be purged")
        XCTAssertTrue(batchedStore.hasControlRecord(), "Control record must be preserved")
        XCTAssertEqual(serialMetrics.totalRPCs, recordCount * 4)
        XCTAssertEqual(serialMetrics.controlCASWrites, recordCount * 2)
        XCTAssertEqual(batchedMetrics.totalRPCs, 24)
        XCTAssertEqual(batchedMetrics.controlCASWrites, 12)

        let serialMs = Self.milliseconds(serialElapsed)
        let batchedMs = Self.milliseconds(batchedElapsed)
        let rpcReduction = Double(serialMetrics.totalRPCs) / Double(max(1, batchedMetrics.totalRPCs))
        let casReduction = Double(serialMetrics.controlCASWrites) / Double(max(1, batchedMetrics.controlCASWrites))
        let wallSpeedup = serialMs / max(0.001, batchedMs)

        print(String(
            format: "10WH_BENCH: purgeMany_500_records serial_rpcs=%d batched_rpcs=%d rpc_reduction=%.1fx serial_cas=%d batched_cas=%d cas_reduction=%.1fx serial_ms=%.2f batched_ms=%.2f wall_speedup=%.1fx",
            serialMetrics.totalRPCs,
            batchedMetrics.totalRPCs,
            rpcReduction,
            serialMetrics.controlCASWrites,
            batchedMetrics.controlCASWrites,
            casReduction,
            serialMs,
            batchedMs,
            wallSpeedup
        ))

        XCTAssertGreaterThanOrEqual(rpcReduction, 50.0)
        XCTAssertGreaterThanOrEqual(casReduction, 50.0)
        XCTAssertGreaterThanOrEqual(wallSpeedup, 10.0)
    }

    func testEndToEndModuleBatchedPurgeViaWithdrawalAndDeletion() async throws {
        let cloud = InstrumentedBatchSyncCloud()
        let keys = PerfSyncTestKeys()
        let services = ClipboardSyncServices(transport: cloud, keys: keys, pollingInterval: nil)
        let module = makeModule(services: services, keyByte: 0xB1, time: 1_000)

        let firstWithdraw = try await module.capture(.init(source: .unknown, content: .text("withdraw-0")))
        let withdrawTag = try await module.createTagDefinition(named: "WithdrawBatch", assigningTo: firstWithdraw.entryID).definition
        for index in 1..<120 {
            let captured = try await module.capture(.init(source: .unknown, content: .text("withdraw-\(index)")))
            _ = try await module.apply(.setTags(captured.entryID, [withdrawTag.id]))
        }

        let firstDelete = try await module.capture(.init(source: .unknown, content: .text("delete-0")))
        let deleteTag = try await module.createTagDefinition(named: "DeleteBatch", assigningTo: firstDelete.entryID).definition
        var deletedEntryIDs: [ClipboardHistoryEntryID] = [firstDelete.entryID]
        for index in 1..<30 {
            let captured = try await module.capture(.init(source: .unknown, content: .text("delete-\(index)")))
            _ = try await module.apply(.setTags(captured.entryID, [deleteTag.id]))
            deletedEntryIDs.append(captured.entryID)
        }

        try await module.setSyncTagSelected(withdrawTag.id, selected: true, waitForSync: false)
        try await module.setSyncTagSelected(deleteTag.id, selected: true, waitForSync: false)
        try await module.setSyncEnabled(true)
        let initialStatus = await module.syncStatus()
        XCTAssertEqual(initialStatus.phase, .upToDate)

        // Withdraw all 120 entries under withdrawTag AND delete all 30 entries under deleteTag
        // while sync is suspended so all 150 retirements run together in one clean pass.
        await module.suspendSync()
        await cloud.resetPurgeTelemetry()
        let pool = try await module.writableDatabase()
        let retiredBeforePurge = try await pool.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM clipboard_sync_subject_records WHERE purged = 0") ?? 0
        }
        XCTAssertGreaterThanOrEqual(retiredBeforePurge, 150)

        try await module.setSyncTagSelected(withdrawTag.id, selected: false, waitForSync: false)
        for entryID in deletedEntryIDs {
            _ = try await module.apply(.delete(entryID))
        }
        await module.resumeSync()

        let finalStatus = await module.syncStatus()
        XCTAssertEqual(finalStatus.phase, .upToDate)

        let purgeBatchSizes = await cloud.recordedPurgeBatchSizes()
        XCTAssertEqual(purgeBatchSizes.reduce(0, +), retiredBeforePurge)
        let maxExpectedWaves = (retiredBeforePurge + ClipboardHistoryModule.maxPurgeBatchRecords - 1)
            / ClipboardHistoryModule.maxPurgeBatchRecords + 1
        XCTAssertLessThanOrEqual(
            purgeBatchSizes.count,
            maxExpectedWaves,
            "Retired records (\(retiredBeforePurge)) must purge in bounded waves, got \(purgeBatchSizes)"
        )
        XCTAssertTrue(purgeBatchSizes.allSatisfy { $0 <= ClipboardHistoryModule.maxPurgeBatchRecords })

        let unpurgedCount = try await pool.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM clipboard_sync_subject_records WHERE purged = 0") ?? -1
        }
        XCTAssertEqual(unpurgedCount, 0)

        let peer = makeModule(services: services, keyByte: 0xB2, time: 2_000)
        try await peer.setSyncEnabled(true)
        let peerEntries = try await allEntries(in: peer)
        XCTAssertTrue(peerEntries.isEmpty, "A fresh peer must observe zero purged entries")
    }

    func testWaveCheckpointedReceiveResumesAfterMidPageNetworkDrop() async throws {
        let cloud = InstrumentedBatchSyncCloud()
        let keys = PerfSyncTestKeys()
        let services = ClipboardSyncServices(transport: cloud, keys: keys, pollingInterval: nil)

        // Device A publishes 100 shared entries under 1 selected tag (all delivered on one page).
        let publisher = makeModule(services: services, keyByte: 0xC1, time: 1_000)
        let first = try await publisher.capture(.init(source: .unknown, content: .text("entry-000")))
        let tag = try await publisher.createTagDefinition(named: "Shared100", assigningTo: first.entryID).definition
        for index in 1..<100 {
            let captured = try await publisher.capture(.init(source: .unknown, content: .text(String(format: "entry-%03d", index))))
            _ = try await publisher.apply(.setTags(captured.entryID, [tag.id]))
        }
        try await publisher.setSyncTagSelected(tag.id, selected: true, waitForSync: false)
        try await publisher.setSyncEnabled(true)
        let publishedStatus = await publisher.syncStatus()
        XCTAssertEqual(publishedStatus.phase, .upToDate)
        let totalPublished = await cloud.publishedRecordCount()
        XCTAssertGreaterThanOrEqual(totalPublished, 100)

        // Device B also has a local tagged entry waiting to upload, verifying outgoing
        // publication remains blocked while receiveSyncChanges fails mid-page.
        let receiver = makeModule(services: services, keyByte: 0xC2, time: 2_000)
        let localOnly = try await receiver.capture(.init(source: .unknown, content: .text("receiver-local-pending")))
        let localTag = try await receiver.createTagDefinition(named: "LocalPending", assigningTo: localOnly.entryID).definition
        try await receiver.setSyncTagSelected(localTag.id, selected: true, waitForSync: false)

        await cloud.resetDownloadTelemetry()
        let commitsBeforeReceive = await cloud.commitCallCount()
        // Drop connection on wave 3 (after waves 1 & 2 = 50 records succeed).
        await cloud.failDownloadMany(onCall: 3, with: .network(retryAfter: nil))

        try await receiver.setSyncEnabled(true)
        let failedStatus = await receiver.syncStatus()
        XCTAssertEqual(failedStatus.phase, .failed(.network))

        // Outgoing commits must stay blocked while receiveSyncChanges is incomplete.
        let commitsAfterDrop = await cloud.commitCallCount()
        XCTAssertEqual(commitsAfterDrop, commitsBeforeReceive)

        // Waves 1 & 2 (50 records) must already be durably checkpointed in clipboard_sync_inbox.
        let pool = try await receiver.writableDatabase()
        let checkpointedCount = try await pool.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM clipboard_sync_inbox") ?? 0
        }
        XCTAssertEqual(checkpointedCount, 50, "Waves 1 & 2 must durably checkpoint 50 records before wave 3 drops")

        // Cursor must NOT prematurely advance before the full page succeeds.
        let storedCursorAfterDrop: Data? = try await pool.read { database in
            guard let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts LIMIT 1") else {
                return nil
            }
            return try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data).cursor
        }
        XCTAssertNil(storedCursorAfterDrop, "state.cursor must remain unadvanced after mid-page drop")

        let firstAttemptDownloads = await cloud.recordedDownloadManyBatches()
        XCTAssertEqual(firstAttemptDownloads.map(\.count), [25, 25, min(25, totalPublished - 50)])

        // Retry after connection recovers: MUST download ONLY the remaining records (NOT 0..totalPublished!).
        await cloud.resetDownloadTelemetry()
        await receiver.retrySync()

        let recoveredStatus = await receiver.syncStatus()
        XCTAssertEqual(recoveredStatus.phase, .upToDate)

        let retryCursors = await cloud.observedChangeCursors()
        XCTAssertEqual(retryCursors.count, 1)
        XCTAssertNil(retryCursors[0], "Retry must re-read from the unadvanced pre-page cursor")

        let retryBatches = await cloud.recordedDownloadManyBatches()
        let retryDownloadedIDs = retryBatches.flatMap { $0 }
        let firstTwoWaveIDs = Set(firstAttemptDownloads.prefix(2).flatMap { $0 })
        XCTAssertEqual(
            retryDownloadedIDs.count,
            totalPublished - 50,
            "Retry must download only the \(totalPublished - 50) uncheckpointed records"
        )
        XCTAssertTrue(Set(retryDownloadedIDs).isDisjoint(with: firstTwoWaveIDs),
            "Waves 1 & 2 already in clipboard_sync_inbox must never be re-downloaded")

        // All 100 remote entries + 1 local entry must be present and consistent.
        let receiverEntries = try await allEntries(in: receiver)
        XCTAssertEqual(receiverEntries.count, 101)
        let finalCursor: Data? = try await pool.read { database in
            guard let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts LIMIT 1") else {
                return nil
            }
            return try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data).cursor
        }
        XCTAssertNotNil(finalCursor, "state.cursor must advance once the full page succeeds")
        let commitsAfterRecovery = await cloud.commitCallCount()
        XCTAssertGreaterThan(commitsAfterRecovery, commitsBeforeReceive,
            "Outgoing publication must resume once receiveSyncChanges completes")

        // Repeated-drop resilience benchmark: 200-entry page dropping every 2 waves (3 drops total).
        let benchCloud = InstrumentedBatchSyncCloud()
        let benchKeys = PerfSyncTestKeys()
        let benchServices = ClipboardSyncServices(transport: benchCloud, keys: benchKeys, pollingInterval: nil)
        let benchPublisher = makeModule(services: benchServices, keyByte: 0xC3, time: 3_000)
        let benchFirst = try await benchPublisher.capture(.init(source: .unknown, content: .text("bench-000")))
        let benchTag = try await benchPublisher.createTagDefinition(named: "Bench200", assigningTo: benchFirst.entryID).definition
        for index in 1..<200 {
            let captured = try await benchPublisher.capture(.init(source: .unknown, content: .text(String(format: "bench-%03d", index))))
            _ = try await benchPublisher.apply(.setTags(captured.entryID, [benchTag.id]))
        }
        try await benchPublisher.setSyncTagSelected(benchTag.id, selected: true, waitForSync: false)
        try await benchPublisher.setSyncEnabled(true)

        let benchReceiver = makeModule(services: benchServices, keyByte: 0xC4, time: 4_000)
        await benchCloud.resetDownloadTelemetry()
        // Drop on every 3rd wave attempt (so each attempt checkpoints 2 waves = 50 records and drops on wave 3).
        await benchCloud.failDownloadMany(onCalls: [3, 6, 9], with: .network(retryAfter: nil))

        let receiveStart = ContinuousClock.now
        try await benchReceiver.setSyncEnabled(true)
        var attempts = 1
        while await benchReceiver.syncStatus().phase == .failed(.network) && attempts < 10 {
            await benchReceiver.retrySync()
            attempts += 1
        }
        let receiveElapsed = receiveStart.duration(to: .now)
        let benchStatus = await benchReceiver.syncStatus()
        XCTAssertEqual(benchStatus.phase, .upToDate)
        XCTAssertEqual(attempts, 4)

        let totalSucceededRecords = await benchCloud.succeededDownloadedRecordCount()
        let totalSucceededBytes = await benchCloud.succeededDownloadedBytes()
        let totalUploadedRecords = await benchCloud.publishedRecordCount()
        XCTAssertGreaterThanOrEqual(totalUploadedRecords, 200)
        XCTAssertEqual(totalSucceededRecords, totalUploadedRecords,
            "Every record must be downloaded and imported exactly once across 3 mid-page drops")

        print(String(
            format: "10WH_BENCH: receive_wave_checkpoint_200_records_3_drops attempts=%d unique_records=%d succeeded_downloads=%d wasted_redownloads=%d bytes=%lld wall_ms=%.2f",
            attempts,
            totalUploadedRecords,
            totalSucceededRecords,
            totalSucceededRecords - totalUploadedRecords,
            totalSucceededBytes,
            Self.milliseconds(receiveElapsed)
        ))
    }

    func testWaveCheckpointedReceivePreservesCorruptRecordBackoffAndCursorBlock() async throws {
        let cloud = InstrumentedBatchSyncCloud()
        let keys = PerfSyncTestKeys()
        let services = ClipboardSyncServices(transport: cloud, keys: keys, pollingInterval: nil)

        let publisher = makeModule(services: services, keyByte: 0xD1, time: 1_000)
        let first = try await publisher.capture(.init(source: .unknown, content: .text("corrupt-page-00")))
        let tag = try await publisher.createTagDefinition(named: "CorruptWave", assigningTo: first.entryID).definition
        for index in 1..<60 {
            let captured = try await publisher.capture(.init(source: .unknown, content: .text(String(format: "corrupt-page-%02d", index))))
            _ = try await publisher.apply(.setTags(captured.entryID, [tag.id]))
        }
        try await publisher.setSyncTagSelected(tag.id, selected: true, waitForSync: false)
        try await publisher.setSyncEnabled(true)

        let totalPublished = await cloud.publishedRecordCount()
        let entryUploads = await cloud.publishedUploads().filter { $0.record.kind == .entry }
        XCTAssertEqual(entryUploads.count, 60)
        let damagedID = entryUploads[9].record.recordID
        await cloud.damageContentRecord(damagedID)

        let receiver = makeModule(services: services, keyByte: 0xD2, time: 2_000)
        await cloud.resetDownloadTelemetry()
        try await receiver.setSyncEnabled(true)
        let failedPhase = await receiver.syncStatus().phase
        XCTAssertEqual(failedPhase, .failed(.corruptData))

        let pool = try await receiver.writableDatabase()
        let inboxCount = try await pool.read { database in
            try Int.fetchOne(database, sql: "SELECT COUNT(*) FROM clipboard_sync_inbox") ?? 0
        }
        XCTAssertEqual(
            inboxCount,
            totalPublished - 1,
            "All healthy records across all waves must checkpoint despite 1 corrupt record"
        )

        let cursorBeforeRepair: Data? = try await pool.read { database in
            guard let data = try Data.fetchOne(database, sql: "SELECT state FROM clipboard_sync_accounts LIMIT 1") else {
                return nil
            }
            return try JSONDecoder().decode(ClipboardSyncAccountState.self, from: data).cursor
        }
        XCTAssertNil(cursorBeforeRepair, "Corrupt record must block cursor advancement")

        // Automatic retry before the 30s backoff expires must NOT re-download anything.
        await cloud.resetDownloadTelemetry()
        await receiver.resumeSync()
        let automaticBatches = await cloud.recordedDownloadManyBatches()
        XCTAssertTrue(automaticBatches.isEmpty, "Automatic retry during corrupt backoff must skip all checkpointed records and defer the corrupt record")

        // Repair and run explicit retry: MUST download ONLY the single repaired record.
        await cloud.damageContentRecord(nil)
        await cloud.resetDownloadTelemetry()
        await receiver.retrySync()

        let finalPhase = await receiver.syncStatus().phase
        XCTAssertEqual(finalPhase, .upToDate)
        let repairBatches = await cloud.recordedDownloadManyBatches()
        XCTAssertEqual(repairBatches, [[damagedID]], "Explicit retry must download only the single previously corrupt record")

        let finalEntries = try await allEntries(in: receiver)
        XCTAssertEqual(finalEntries.count, 60)
    }

    func testCloudKitPurgeManyHandlesLimitExceededUnknownItemAndControlCASConflict() async throws {
        let account = Self.nativeAccount
        let epoch = UUID()
        let keyID = UUID()
        let keyCheck = Data(repeating: 0x55, count: 32)

        // 1. Partial .limitExceeded splitting on both fetch and delete (40 records).
        do {
            let records = (0..<40).map { Self.makeRemoteRecord(index: $0, epoch: epoch, keyID: keyID) }
            let store = NativeCloudKitPurgeStore(
                account: account,
                epoch: epoch,
                keyID: keyID,
                keyCheck: keyCheck,
                maxFetchRecords: 20,
                maxDeleteRecords: 15
            )
            store.seed(records: records)
            let initialMarker = store.controlCommitMarker()
            let cloud = ClipboardSyncCloudKit(nativeOperations: store.operations)
            let observedControl = try await cloud.control(for: account)
            let control = try XCTUnwrap(observedControl)
            let cleaned = try await cloud.purgeMany(records, for: account, control: control)
            XCTAssertEqual(cleaned.epoch, control.epoch)
            XCTAssertEqual(cleaned.keyID, control.keyID)
            XCTAssertEqual(cleaned.phase, "active")
            XCTAssertNotEqual(store.controlCommitMarker(), initialMarker)
            let metrics = store.snapshot()
            XCTAssertEqual(metrics.chunksBeforeManifestViolations, 0)
            XCTAssertEqual(metrics.remainingContentRecords, 0)
            XCTAssertGreaterThan(metrics.limitExceededResponses, 0)
            XCTAssertGreaterThan(metrics.controlCASWrites, 0)
            XCTAssertTrue(store.hasControlRecord())
        }

        // 2. Pre-missing .unknownItem chunks (50%) and manifests (25%) are skipped cleanly.
        do {
            let records = (0..<24).map { Self.makeRemoteRecord(index: $0, epoch: epoch, keyID: keyID) }
            let store = NativeCloudKitPurgeStore(account: account, epoch: epoch, keyID: keyID, keyCheck: keyCheck)
            store.seed(records: records)
            for index in stride(from: 0, to: records.count, by: 2) {
                store.removeChunk(for: records[index], index: 0)
            }
            for index in stride(from: 0, to: records.count, by: 4) {
                store.removeManifest(for: records[index])
            }
            let cloud = ClipboardSyncCloudKit(nativeOperations: store.operations)
            let observedControl = try await cloud.control(for: account)
            let control = try XCTUnwrap(observedControl)
            _ = try await cloud.purgeMany(records, for: account, control: control)
            let metrics = store.snapshot()
            XCTAssertEqual(metrics.chunksBeforeManifestViolations, 0)
            XCTAssertEqual(metrics.remainingContentRecords, 0)
            XCTAssertTrue(store.hasControlRecord())
        }

        // 3. Concurrently vanished delete target (.unknownItem in deleteErrors) maps to .conflict,
        //    whereas missing authority (.unknownItem in saveErrors) maps to .missingRemoteState.
        do {
            let records = (0..<4).map { Self.makeRemoteRecord(index: $0, epoch: epoch, keyID: keyID) }
            let store = NativeCloudKitPurgeStore(account: account, epoch: epoch, keyID: keyID, keyCheck: keyCheck)
            store.seed(records: records)
            store.injectNextModifyError(.missingDeleteTarget)
            let cloud = ClipboardSyncCloudKit(nativeOperations: store.operations)
            let observedControl = try await cloud.control(for: account)
            let control = try XCTUnwrap(observedControl)
            do {
                _ = try await cloud.purgeMany(records, for: account, control: control)
                XCTFail("Missing deletion target during atomic CAS must report .conflict")
            } catch {
                XCTAssertEqual(error as? ClipboardSyncServiceError, .conflict)
            }

            store.injectNextModifyError(.missingControlAndDeleteTarget)
            do {
                _ = try await cloud.purgeMany(records, for: account, control: control)
                XCTFail("Missing control authority must report .missingRemoteState even when a deletion target is missing")
            } catch {
                XCTAssertEqual(error as? ClipboardSyncServiceError, .missingRemoteState)
            }
        }

        // 4. Control CAS conflict on Phase 2 manifest delete after Phase 1 chunks succeeded:
        //    retry with refreshed control skips already-deleted chunks and completes Phase 2 cleanly.
        do {
            let records = (0..<10).map { Self.makeRemoteRecord(index: $0, epoch: epoch, keyID: keyID) }
            let store = NativeCloudKitPurgeStore(account: account, epoch: epoch, keyID: keyID, keyCheck: keyCheck)
            store.seed(records: records)
            store.injectModifyError(onModifyCall: 2, fault: .controlCASConflict)
            let cloud = ClipboardSyncCloudKit(nativeOperations: store.operations)
            let observedControl = try await cloud.control(for: account)
            let control = try XCTUnwrap(observedControl)
            do {
                _ = try await cloud.purgeMany(records, for: account, control: control)
                XCTFail("Phase 2 control CAS conflict must surface .conflict")
            } catch {
                XCTAssertEqual(error as? ClipboardSyncServiceError, .conflict)
            }
            // All 10 chunks were already deleted in Phase 1; 10 manifests remain.
            XCTAssertEqual(store.snapshot().remainingContentRecords, 10)

            let observedRefreshed = try await cloud.control(for: account)
            let refreshed = try XCTUnwrap(observedRefreshed)
            let markerBeforeRetry = store.controlCommitMarker()
            store.resetCounters()
            let finished = try await cloud.purgeMany(records, for: account, control: refreshed)
            XCTAssertEqual(finished.epoch, refreshed.epoch)
            XCTAssertNotEqual(store.controlCommitMarker(), markerBeforeRetry)
            let retryMetrics = store.snapshot()
            XCTAssertEqual(retryMetrics.remainingContentRecords, 0)
            // Phase 1 fetched 10 missing chunks -> 0 chunk delete RPCs; Phase 2 fetched & deleted 10 manifests -> 1 CAS write.
            XCTAssertEqual(retryMetrics.controlCASWrites, 1)
            XCTAssertEqual(retryMetrics.chunksBeforeManifestViolations, 0)
        }
    }

    func testSyncDownloadWavesRespectsRecordChunkAndByteBudgets() {
        let epoch = UUID()
        let keyID = UUID()

        // 100 small records -> 4 waves of 25 in exact input order.
        let small = (0..<100).map { index in
            Self.makeRemoteRecord(index: index, epoch: epoch, keyID: keyID, chunkCount: 1, encryptedByteCount: 1_024)
        }
        let smallWaves = ClipboardHistoryModule.syncDownloadWaves(for: small)
        XCTAssertEqual(smallWaves.map(\.count), [25, 25, 25, 25])
        XCTAssertEqual(smallWaves.flatMap { $0.map(\.recordID) }, small.map(\.recordID))

        // Large 5 MiB records -> 3 records per wave (15 MiB <= 16 MiB).
        let large = (0..<7).map { index in
            Self.makeRemoteRecord(index: index, epoch: epoch, keyID: keyID, chunkCount: 2, encryptedByteCount: 5 * 1_024 * 1_024)
        }
        let largeWaves = ClipboardHistoryModule.syncDownloadWaves(for: large)
        XCTAssertEqual(largeWaves.map(\.count), [3, 3, 1])

        // Oversized single record (> 16 MiB and > 100 chunks) still forms its own wave without overflow.
        let huge = [
            Self.makeRemoteRecord(index: 0, epoch: epoch, keyID: keyID, chunkCount: 1, encryptedByteCount: 1_024),
            Self.makeRemoteRecord(index: 1, epoch: epoch, keyID: keyID, chunkCount: 150, encryptedByteCount: 32 * 1_024 * 1_024),
            Self.makeRemoteRecord(index: 2, epoch: epoch, keyID: keyID, chunkCount: 1, encryptedByteCount: 1_024),
        ]
        let hugeWaves = ClipboardHistoryModule.syncDownloadWaves(for: huge)
        XCTAssertEqual(hugeWaves.map(\.count), [1, 1, 1])
        XCTAssertEqual(hugeWaves.flatMap { $0.map(\.recordID) }, huge.map(\.recordID))
    }

    // MARK: - Helpers

    private static let nativeAccount = ClipboardSyncAccount(
        container: ClipboardSyncNativeConfiguration.container,
        environment: ClipboardSyncNativeConfiguration.environment,
        owner: "perf-native-owner"
    )

    private static func zoneID(for account: ClipboardSyncAccount) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "ClipboardSyncV1-\(account.identifier)", ownerName: account.owner)
    }

    private static func makeRemoteRecord(
        index: Int,
        epoch: UUID,
        keyID: UUID,
        chunkCount: Int = 1,
        encryptedByteCount: Int64 = 512
    ) -> ClipboardSyncRemoteRecord {
        ClipboardSyncRemoteRecord(
            recordID: String(format: "op-%04d", index),
            operationID: UUID(),
            epoch: epoch,
            keyID: keyID,
            kind: .entry,
            chunkCount: chunkCount,
            encryptedByteCount: encryptedByteCount,
            digest: Data(SHA256.hash(data: Data("record-\(index)".utf8)))
        )
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    private func makeModule(
        services: ClipboardSyncServices,
        keyByte: UInt8,
        time: TimeInterval,
        root: URL? = nil
    ) -> ClipboardHistoryModule {
        let directory = root ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("clipboard-sync-net-perf-\(UUID())")
        removeClipboardHistoryDirectoryAfterTest(directory)
        return trackClipboardHistoryModule(ClipboardHistoryModule(
            testingStoreRoot: directory,
            keyStore: PerfSyncTestLocalKeyStore(byte: keyByte),
            now: { Date(timeIntervalSince1970: time) },
            visionRecognizer: PerfSyncTestRecognizer(),
            syncServices: services
        ))
    }

    private func allEntries(in module: ClipboardHistoryModule) async throws -> [ClipboardHistoryEntry] {
        var collected: [ClipboardHistoryEntry] = []
        var cursor: ClipboardHistoryCursor?
        while true {
            let page = try await module.page(ClipboardHistoryQuery(), after: cursor)
            collected.append(contentsOf: page.entries)
            guard let next = page.nextCursor else { break }
            cursor = next
        }
        return collected
    }
}

// MARK: - Native CloudKit In-Memory Purge Fixture

private final class NativeCloudKitPurgeStore: Sendable {
    enum ModifyFault: Sendable {
        case missingDeleteTarget
        case missingControlAndDeleteTarget
        case controlCASConflict
    }

    struct Snapshot: Sendable {
        let totalRPCs: Int
        let fetchRPCs: Int
        let modifyRPCs: Int
        let controlCASWrites: Int
        let limitExceededResponses: Int
        let chunksBeforeManifestViolations: Int
        let remainingContentRecords: Int
    }

    private struct State: Sendable {
        var records: [CKRecord.ID: CKRecord] = [:]
        var chunkIDsByManifestName: [String: Set<CKRecord.ID>] = [:]
        var extraPreservedIDs: Set<CKRecord.ID> = []
        var totalRPCs = 0
        var fetchRPCs = 0
        var modifyRPCs = 0
        var controlCASWrites = 0
        var limitExceededResponses = 0
        var chunksBeforeManifestViolations = 0
        var injectedModifyFaults: [Int: ModifyFault] = [:]
        var nextModifyCallIndex = 0
    }

    let account: ClipboardSyncAccount
    private let epoch: UUID
    private let keyID: UUID
    private let keyCheck: Data
    private let simulatedLatency: Duration
    private let maxFetchRecords: Int?
    private let maxDeleteRecords: Int?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(
        account: ClipboardSyncAccount,
        epoch: UUID,
        keyID: UUID,
        keyCheck: Data,
        simulatedLatency: Duration = .zero,
        maxFetchRecords: Int? = nil,
        maxDeleteRecords: Int? = nil
    ) {
        self.account = account
        self.epoch = epoch
        self.keyID = keyID
        self.keyCheck = keyCheck
        self.simulatedLatency = simulatedLatency
        self.maxFetchRecords = maxFetchRecords
        self.maxDeleteRecords = maxDeleteRecords
    }

    var operations: ClipboardSyncCloudKit.NativeOperations {
        .init(
            accountOwner: { self.account.owner },
            add: { operation in
                if self.simulatedLatency == .zero {
                    self.execute(operation)
                } else {
                    let delay = self.simulatedLatency
                    Task.detached(priority: .userInitiated) {
                        try? await Task.sleep(for: delay)
                        self.execute(operation)
                    }
                }
            }
        )
    }

    private var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "ClipboardSyncV1-\(account.identifier)", ownerName: account.owner)
    }

    private var controlRecordID: CKRecord.ID {
        CKRecord.ID(recordName: "control.v1", zoneID: zoneID)
    }

    func seed(records: [ClipboardSyncRemoteRecord], extraPreservedIDs: [CKRecord.ID] = []) {
        let encoder = JSONEncoder()
        state.withLock { current in
            current.records.removeAll()
            current.chunkIDsByManifestName.removeAll()
            current.extraPreservedIDs = Set(extraPreservedIDs)

            let control = CKRecord(recordType: "ClipboardSyncControlV1", recordID: controlRecordID)
            control["protocolVersion"] = 1 as NSNumber
            control["accountID"] = account.identifier as NSString
            control["keyID"] = keyID.uuidString as NSString
            control["keyCheck"] = keyCheck as NSData
            control["epoch"] = epoch.uuidString as NSString
            control["phase"] = "active" as NSString
            control["commitMarker"] = UUID().uuidString as NSString
            current.records[controlRecordID] = control

            for extraID in extraPreservedIDs {
                let preserved = CKRecord(recordType: "ClipboardSyncObjectV1", recordID: extraID)
                current.records[extraID] = preserved
            }

            for remote in records {
                let manifestID = CKRecord.ID(recordName: remote.recordID, zoneID: zoneID)
                let manifest = CKRecord(recordType: "ClipboardSyncObjectV1", recordID: manifestID)
                manifest["metadata"] = (try? encoder.encode(remote)) as NSData?
                current.records[manifestID] = manifest

                var chunkSet: Set<CKRecord.ID> = []
                for chunkIndex in 0..<remote.chunkCount {
                    let chunkID = CKRecord.ID(
                        recordName: "chunk.\(remote.operationID.uuidString.lowercased()).\(chunkIndex)",
                        zoneID: zoneID
                    )
                    let chunk = CKRecord(recordType: "ClipboardSyncChunkV1", recordID: chunkID)
                    chunk["operationID"] = remote.operationID.uuidString as NSString
                    chunk["epoch"] = remote.epoch.uuidString as NSString
                    chunk["keyID"] = remote.keyID.uuidString as NSString
                    chunk["chunkIndex"] = chunkIndex as NSNumber
                    chunk["chunkDigest"] = Data(repeating: 0x11, count: 32) as NSData
                    current.records[chunkID] = chunk
                    chunkSet.insert(chunkID)
                }
                current.chunkIDsByManifestName[remote.recordID] = chunkSet
            }
        }
    }

    func removeChunk(for remote: ClipboardSyncRemoteRecord, index: Int) {
        let id = CKRecord.ID(
            recordName: "chunk.\(remote.operationID.uuidString.lowercased()).\(index)",
            zoneID: zoneID
        )
        state.withLock { _ = $0.records.removeValue(forKey: id) }
    }

    func removeManifest(for remote: ClipboardSyncRemoteRecord) {
        let id = CKRecord.ID(recordName: remote.recordID, zoneID: zoneID)
        state.withLock { _ = $0.records.removeValue(forKey: id) }
    }

    func injectNextModifyError(_ fault: ModifyFault) {
        state.withLock { current in
            current.injectedModifyFaults[current.nextModifyCallIndex + 1] = fault
        }
    }

    func injectModifyError(onModifyCall callNumber: Int, fault: ModifyFault) {
        state.withLock { current in
            current.injectedModifyFaults[callNumber] = fault
        }
    }

    func resetCounters() {
        state.withLock { current in
            current.totalRPCs = 0
            current.fetchRPCs = 0
            current.modifyRPCs = 0
            current.controlCASWrites = 0
            current.limitExceededResponses = 0
            current.chunksBeforeManifestViolations = 0
            current.nextModifyCallIndex = 0
            current.injectedModifyFaults.removeAll()
        }
    }

    func hasRecord(_ id: CKRecord.ID) -> Bool {
        state.withLock { $0.records[id] != nil }
    }

    func hasControlRecord() -> Bool {
        hasRecord(controlRecordID)
    }

    func controlCommitMarker() -> String? {
        state.withLock { $0.records[controlRecordID]?["commitMarker"] as? String }
    }

    func snapshot() -> Snapshot {
        state.withLock { current in
            let remainingContent = current.records.keys.filter {
                $0 != controlRecordID && !current.extraPreservedIDs.contains($0)
            }.count
            return Snapshot(
                totalRPCs: current.totalRPCs,
                fetchRPCs: current.fetchRPCs,
                modifyRPCs: current.modifyRPCs,
                controlCASWrites: current.controlCASWrites,
                limitExceededResponses: current.limitExceededResponses,
                chunksBeforeManifestViolations: current.chunksBeforeManifestViolations,
                remainingContentRecords: remainingContent
            )
        }
    }

    private func execute(_ operation: CKDatabaseOperation) {
        switch operation {
        case let fetch as CKFetchRecordsOperation:
            let ids = fetch.recordIDs ?? []
            let limitExceeded: Bool = state.withLock { current in
                current.totalRPCs += 1
                current.fetchRPCs += 1
                if let maxFetch = maxFetchRecords, ids.count > maxFetch {
                    current.limitExceededResponses += 1
                    return true
                }
                return false
            }
            if limitExceeded {
                fetch.fetchRecordsResultBlock?(.failure(CKError(.limitExceeded)))
                return
            }
            let results: [(CKRecord.ID, Result<CKRecord, Error>)] = state.withLock { current in
                ids.map { id in
                    if let record = current.records[id] {
                        return (id, .success(record))
                    }
                    return (id, .failure(CKError(.unknownItem)))
                }
            }
            for (id, result) in results {
                fetch.perRecordResultBlock?(id, result)
            }
            fetch.fetchRecordsResultBlock?(.success(()))

        case let modify as CKModifyRecordsOperation:
            XCTAssertEqual(modify.savePolicy, .ifServerRecordUnchanged)
            XCTAssertTrue(modify.isAtomic)
            let toSave = modify.recordsToSave ?? []
            let toDelete = modify.recordIDsToDelete ?? []
            XCTAssertFalse(toDelete.contains(controlRecordID), "Control record must never be deleted")

            let outcome: ModifyOutcome = state.withLock { current in
                current.totalRPCs += 1
                current.modifyRPCs += 1
                current.nextModifyCallIndex += 1
                if let fault = current.injectedModifyFaults.removeValue(forKey: current.nextModifyCallIndex) {
                    return .fault(fault)
                }
                if let maxDelete = maxDeleteRecords, toDelete.count > maxDelete {
                    current.limitExceededResponses += 1
                    return .limitExceeded
                }
                // Enforce chunks-before-manifest invariant on every atomic delete!
                for deleteID in toDelete {
                    if let chunks = current.chunkIDsByManifestName[deleteID.recordName] {
                        let anyChunkStillPresent = chunks.contains { current.records[$0] != nil }
                        if anyChunkStillPresent {
                            current.chunksBeforeManifestViolations += 1
                        }
                    }
                }
                var saved: [(CKRecord.ID, CKRecord)] = []
                for record in toSave {
                    let stored = CKRecord(recordType: record.recordType, recordID: record.recordID)
                    for key in record.allKeys() { stored[key] = record[key] }
                    current.records[record.recordID] = stored
                    if record.recordID == controlRecordID {
                        current.controlCASWrites += 1
                    }
                    saved.append((record.recordID, stored))
                }
                for deleteID in toDelete {
                    current.records.removeValue(forKey: deleteID)
                }
                return .success(saved)
            }

            switch outcome {
            case .limitExceeded:
                modify.modifyRecordsResultBlock?(.failure(CKError(.limitExceeded)))
            case .fault(.missingDeleteTarget):
                for record in toSave {
                    modify.perRecordSaveBlock?(record.recordID, .failure(CKError(.batchRequestFailed)))
                }
                for (offset, deleteID) in toDelete.enumerated() {
                    let error = offset == 0 ? CKError(.unknownItem) : CKError(.batchRequestFailed)
                    modify.perRecordDeleteBlock?(deleteID, .failure(error))
                }
                modify.modifyRecordsResultBlock?(.failure(CKError(.partialFailure)))
            case .fault(.missingControlAndDeleteTarget):
                for record in toSave {
                    modify.perRecordSaveBlock?(record.recordID, .failure(CKError(.unknownItem)))
                }
                for deleteID in toDelete {
                    modify.perRecordDeleteBlock?(deleteID, .failure(CKError(.unknownItem)))
                }
                modify.modifyRecordsResultBlock?(.failure(CKError(.partialFailure)))
            case .fault(.controlCASConflict):
                for record in toSave {
                    modify.perRecordSaveBlock?(record.recordID, .failure(CKError(.serverRecordChanged)))
                }
                for deleteID in toDelete {
                    modify.perRecordDeleteBlock?(deleteID, .failure(CKError(.batchRequestFailed)))
                }
                modify.modifyRecordsResultBlock?(.failure(CKError(.partialFailure)))
            case .success(let saved):
                for (id, record) in saved {
                    modify.perRecordSaveBlock?(id, .success(record))
                }
                for deleteID in toDelete {
                    modify.perRecordDeleteBlock?(deleteID, .success(()))
                }
                modify.modifyRecordsResultBlock?(.success(()))
            }

        default:
            XCTFail("Unexpected CKDatabaseOperation in purge fixture: \(type(of: operation))")
        }
    }

    private enum ModifyOutcome: Sendable {
        case success([(CKRecord.ID, CKRecord)])
        case limitExceeded
        case fault(ModifyFault)
    }
}

// MARK: - Instrumented End-to-End Transport

private actor InstrumentedBatchSyncCloud: ClipboardSyncTransport {
    nonisolated var supportsBatchedCommits: Bool { true }
    nonisolated var supportsBatchedPurges: Bool { true }

    private let currentAccount = ClipboardSyncAccount(
        container: "perf-test",
        environment: "test",
        owner: "perf-user"
    )
    private var descriptors: [String: ClipboardSyncControl] = [:]
    private var uploads: [String: [ClipboardSyncUpload]] = [:]
    private var purgedRecordIDs: Set<String> = []
    private var revision = 0

    private var changeCursors: [Data?] = []
    private var downloadManyCalls = 0
    private var downloadManyBatches: [[String]] = []
    private var succeededRecordDownloads = 0
    private var succeededByteDownloads: Int64 = 0
    private var failingDownloadCalls: Set<Int> = []
    private var downloadFailureError: ClipboardSyncServiceError = .network(retryAfter: nil)
    private var damagedContentRecordID: String?
    private var purgeBatchSizes: [Int] = []
    private var commitCalls = 0

    func account() async throws -> ClipboardSyncAccount { currentAccount }

    func control(for account: ClipboardSyncAccount) async throws -> ClipboardSyncControl? {
        try checkAccount(account)
        return descriptors[account.identifier]
    }

    func createControl(
        _ candidate: ClipboardSyncControl,
        for account: ClipboardSyncAccount
    ) async throws -> ClipboardSyncControl {
        try checkAccount(account)
        if let existing = descriptors[account.identifier] { return existing }
        let created = advanced(candidate)
        descriptors[account.identifier] = created
        return created
    }

    func changes(
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl,
        cursor: Data?
    ) async throws -> ClipboardSyncChanges {
        try checkAccount(account)
        changeCursors.append(cursor)
        let offset = cursor.flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let all = uploads[account.identifier] ?? []
        let page = all.dropFirst(offset)
            .map(\.record)
            .filter { !purgedRecordIDs.contains($0.recordID) }
        return ClipboardSyncChanges(
            records: page,
            cursor: Data(String(all.count).utf8),
            hasMore: false
        )
    }

    func download(
        _ record: ClipboardSyncRemoteRecord,
        for account: ClipboardSyncAccount
    ) async throws -> [Data] {
        try checkAccount(account)
        guard let upload = uploads[account.identifier]?.first(where: { $0.record == record }) else {
            throw ClipboardSyncServiceError.recordUnavailable
        }
        if damagedContentRecordID == record.recordID {
            var corrupted = upload.chunks
            corrupted[0][0] ^= 0xFF
            return corrupted
        }
        return upload.chunks
    }

    func downloadMany(
        _ records: [ClipboardSyncRemoteRecord],
        for account: ClipboardSyncAccount
    ) async throws -> [String: Result<[Data], Error>] {
        try checkAccount(account)
        downloadManyCalls += 1
        downloadManyBatches.append(records.map(\.recordID))
        if failingDownloadCalls.remove(downloadManyCalls) != nil {
            throw downloadFailureError
        }
        var results: [String: Result<[Data], Error>] = [:]
        results.reserveCapacity(records.count)
        for record in records {
            do {
                let chunks = try await download(record, for: account)
                results[record.recordID] = .success(chunks)
                succeededRecordDownloads += 1
                succeededByteDownloads += chunks.reduce(Int64(0)) { $0 + Int64($1.count) }
            } catch ClipboardSyncServiceError.recordUnavailable {
                results[record.recordID] = .failure(ClipboardSyncServiceError.recordUnavailable)
            } catch ClipboardSyncServiceError.corruptData {
                results[record.recordID] = .failure(ClipboardSyncServiceError.corruptData)
            }
        }
        return results
    }

    func commit(
        _ upload: ClipboardSyncUpload,
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        try await commitMany([upload], for: account, control: control)
    }

    func commitMany(
        _ batch: [ClipboardSyncUpload],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        try checkAccount(account)
        commitCalls += 1
        guard let descriptor = descriptors[account.identifier],
              descriptor.epoch == control.epoch,
              descriptor.phase == "active",
              descriptor.keyID == control.keyID else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        guard descriptor.serverToken == control.serverToken else {
            throw ClipboardSyncServiceError.conflict
        }
        var existing = uploads[account.identifier] ?? []
        for upload in batch {
            if let duplicate = existing.first(where: { $0.record.recordID == upload.record.recordID }) {
                guard duplicate == upload else { throw ClipboardSyncServiceError.corruptData }
                continue
            }
            existing.append(upload)
        }
        uploads[account.identifier] = existing
        let updated = advanced(descriptor)
        descriptors[account.identifier] = updated
        return updated
    }

    func commitFile(
        _ upload: ClipboardSyncFileUpload,
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl,
        progress: @Sendable (Int64) async throws -> Void
    ) async throws -> ClipboardSyncControl {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }

    func downloadFileSegment(
        _ record: ClipboardSyncRemoteRecord,
        index: Int,
        for account: ClipboardSyncAccount
    ) async throws -> Data {
        throw ClipboardSyncServiceError.capabilityUnavailable
    }

    func purge(
        _ record: ClipboardSyncRemoteRecord,
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        try await purgeMany([record], for: account, control: control)
    }

    func purgeMany(
        _ records: [ClipboardSyncRemoteRecord],
        for account: ClipboardSyncAccount,
        control: ClipboardSyncControl
    ) async throws -> ClipboardSyncControl {
        try checkAccount(account)
        purgeBatchSizes.append(records.count)
        guard let current = descriptors[account.identifier], current == control else {
            throw ClipboardSyncServiceError.conflict
        }
        guard current.phase == "active" else {
            throw ClipboardSyncServiceError.missingRemoteState
        }
        for record in records {
            guard record.epoch == current.epoch, record.keyID == current.keyID else {
                throw ClipboardSyncServiceError.missingRemoteState
            }
            purgedRecordIDs.insert(record.recordID)
        }
        let updated = advanced(current)
        descriptors[account.identifier] = updated
        return updated
    }

    func cancel() async {}

    // MARK: - Telemetry & Fault Controls

    func resetDownloadTelemetry() {
        changeCursors.removeAll()
        downloadManyCalls = 0
        downloadManyBatches.removeAll()
        succeededRecordDownloads = 0
        succeededByteDownloads = 0
        failingDownloadCalls.removeAll()
    }

    func resetPurgeTelemetry() {
        purgeBatchSizes.removeAll()
    }

    func failDownloadMany(onCall call: Int, with error: ClipboardSyncServiceError) {
        failingDownloadCalls = [call]
        downloadFailureError = error
    }

    func failDownloadMany(onCalls calls: [Int], with error: ClipboardSyncServiceError) {
        failingDownloadCalls = Set(calls)
        downloadFailureError = error
    }

    func damageContentRecord(_ recordID: String?) {
        damagedContentRecordID = recordID
    }

    func observedChangeCursors() -> [Data?] { changeCursors }
    func recordedDownloadManyBatches() -> [[String]] { downloadManyBatches }
    func succeededDownloadedRecordCount() -> Int { succeededRecordDownloads }
    func succeededDownloadedBytes() -> Int64 { succeededByteDownloads }
    func recordedPurgeBatchSizes() -> [Int] { purgeBatchSizes }
    func commitCallCount() -> Int { commitCalls }
    func publishedUploads() -> [ClipboardSyncUpload] { uploads[currentAccount.identifier] ?? [] }
    func publishedRecordCount() -> Int { (uploads[currentAccount.identifier] ?? []).count }

    private func checkAccount(_ account: ClipboardSyncAccount) throws {
        guard account == currentAccount else { throw ClipboardSyncServiceError.accountChanged }
    }

    private func advanced(_ value: ClipboardSyncControl) -> ClipboardSyncControl {
        revision += 1
        return ClipboardSyncControl(
            accountID: value.accountID,
            keyID: value.keyID,
            keyCheck: value.keyCheck,
            epoch: value.epoch,
            phase: value.phase,
            serverToken: Data(String(revision).utf8)
        )
    }
}

private actor PerfSyncTestKeys: ClipboardSyncKeyStoring {
    private var values: [String: Data] = [:]

    func load(account: ClipboardSyncAccount, keyID: UUID) -> Data? {
        values[account.identifier + keyID.uuidString]
    }

    func create(account: ClipboardSyncAccount, keyID: UUID, key: Data) throws -> Data {
        let id = account.identifier + keyID.uuidString
        if let existing = values[id], existing != key { throw ClipboardSyncServiceError.corruptData }
        values[id] = key
        return key
    }
}

private struct PerfSyncTestLocalKeyStore: ClipboardHistoryMasterKeyStoring {
    var byte: UInt8

    func load() -> ClipboardHistoryMasterKeyResult {
        .key(Data(repeating: byte, count: 32))
    }

    func create() -> ClipboardHistoryMasterKeyResult { load() }
    func delete() -> ClipboardHistoryMasterKeyResult { .missing }
}

private actor PerfSyncTestRecognizer: ClipboardHistoryVisionRecognizing {
    func recognize(_ kind: ClipboardHistoryDerivedJobKind, in bitmaps: [Data]) async -> [String] {
        []
    }
}
