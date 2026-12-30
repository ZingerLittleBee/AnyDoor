import AppKit
import ClipboardHistoryTestSupport
import Foundation
import GRDB
import os
import XCTest

@testable import ClipboardHistory

final class ClipboardHistoryAsyncOpenPerformanceTests: XCTestCase {
    private static let testMasterKey = Data(repeating: 0x4D, count: 32)

    func testModuleInitAvoidsSynchronousStoreOpenOnPopulatedEncryptedStore() async throws {
        let root = makeTemporaryRoot("async-open-bench")
        let entryCount = 2_000
        let payloadFileCount = 500
        try await populateEncryptedStore(
            at: root,
            entryCount: entryCount,
            payloadFileCount: payloadFileCount
        )

        let keyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let clock = ContinuousClock()
        let initStart = clock.now
        let module = ClipboardHistoryModule(
            testingStoreRoot: root,
            keyStore: keyStore
        )
        let initDuration = initStart.duration(to: clock.now)
        trackClipboardHistoryModule(module)

        // Init must perform zero Keychain IPC and zero SQLite work, while
        // pasteboardSelfWrites is immediately usable on the main actor.
        XCTAssertEqual(keyStore.loadCount, 0)
        XCTAssertEqual(keyStore.createCount, 0)
        await MainActor.run {
            let pasteboard = NSPasteboard(
                name: NSPasteboard.Name("AnyDoor-AsyncOpen-\(UUID().uuidString)")
            )
            defer { pasteboard.releaseGlobally() }
            let token = module.pasteboardSelfWrites.begin()
            token.finish(pasteboard: pasteboard)
        }

        let openStart = clock.now
        let status = await module.status()
        let fullOpenDuration = openStart.duration(to: clock.now)
        XCTAssertEqual(status.availability, .ready)
        XCTAssertNil(status.reason)
        XCTAssertEqual(keyStore.loadCount, 1)
        XCTAssertEqual(keyStore.createCount, 0)

        let count = try await module.count(ClipboardHistoryQuery())
        XCTAssertEqual(count, entryCount)

        let initMs = Self.milliseconds(initDuration)
        let fullOpenMs = Self.milliseconds(fullOpenDuration)
        let speedup = fullOpenMs / max(initMs, 0.001)
        print(
            String(
                format: "10WH_BENCH: startup_module_init_ms=%.4f full_open_ms=%.2f speedup=%.1fx entries=%d payload_files=%d",
                initMs,
                fullOpenMs,
                speedup,
                entryCount,
                payloadFileCount
            )
        )
        XCTAssertLessThan(
            initMs,
            50.0,
            "ClipboardHistoryModule.init must not open SQLCipher synchronously on the caller thread"
        )
    }

    func testHasStoreArtifactsShortCircuitsHugePayloadDirectory() async throws {
        let root = makeTemporaryRoot("artifacts-2000")
        let payloads = root.appendingPathComponent("payloads", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        try FileManager.default.createDirectory(at: payloads, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        // Empty payloads/staging has no artifacts.
        XCTAssertFalse(ClipboardHistoryModule.hasStoreArtifacts(at: root))

        let payloadFileCount = 2_000
        let samplePayload = Data(repeating: 0xAA, count: 64)
        for index in 0..<payloadFileCount {
            let fileURL = payloads.appendingPathComponent("payload-\(index).bin")
            try samplePayload.write(to: fileURL)
        }

        let clock = ContinuousClock()
        let scanStart = clock.now
        let foundArtifacts = ClipboardHistoryModule.hasStoreArtifacts(at: root)
        let scanDuration = scanStart.duration(to: clock.now)
        XCTAssertTrue(foundArtifacts)
        let scanMs = Self.milliseconds(scanDuration)
        print(
            String(
                format: "10WH_BENCH: has_store_artifacts_2000_files_ms=%.4f payload_files=%d",
                scanMs,
                payloadFileCount
            )
        )

        // With a missing key and payload artifacts present (no history.sqlite),
        // lazy open must still refuse to create a replacement key.
        let missingKeyStore = AsyncOpenCountingKeyStore(key: nil)
        let module = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: root,
                keyStore: missingKeyStore
            )
        )
        XCTAssertEqual(missingKeyStore.loadCount, 0)
        let status = await module.status()
        XCTAssertEqual(status.availability, .unavailable)
        XCTAssertEqual(status.reason, .missingKey)
        XCTAssertEqual(missingKeyStore.loadCount, 1)
        XCTAssertEqual(missingKeyStore.createCount, 0)
    }

    func testCorruptDatabaseAndIntegrityFailureReportExactErrorsLazily() async throws {
        // 1. Schema corruption -> .databaseCorrupt
        let corruptRoot = makeTemporaryRoot("corrupt-lazy")
        let corruptKeyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let writer = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: corruptRoot,
                keyStore: corruptKeyStore
            )
        )
        try await writer.damageSchemaForIntegrityTesting()
        try await writer.closeStoreForTesting()

        let reopenedKeyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let reopened = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: corruptRoot,
                keyStore: reopenedKeyStore
            )
        )
        XCTAssertEqual(reopenedKeyStore.loadCount, 0)
        let corruptStatus = await reopened.status()
        XCTAssertEqual(corruptStatus.availability, .unavailable)
        XCTAssertEqual(corruptStatus.reason, .databaseCorrupt)
        XCTAssertEqual(reopenedKeyStore.loadCount, 1)

        // 2. Foreign-key violation -> .databaseIntegrityFailed
        let fkRoot = makeTemporaryRoot("fk-lazy")
        let fkWriter = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: fkRoot,
                keyStore: AsyncOpenCountingKeyStore(key: Self.testMasterKey)
            )
        )
        try await fkWriter.damageForeignKeysForIntegrityTesting()
        try await fkWriter.closeStoreForTesting()

        let fkReopenedKeyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let fkReopened = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: fkRoot,
                keyStore: fkReopenedKeyStore
            )
        )
        XCTAssertEqual(fkReopenedKeyStore.loadCount, 0)
        let fkStatus = await fkReopened.status()
        XCTAssertEqual(fkStatus.availability, .unavailable)
        XCTAssertEqual(fkStatus.reason, .databaseIntegrityFailed)
        XCTAssertEqual(fkReopenedKeyStore.loadCount, 1)
    }

    func testConcurrentCallersRaceEnsureOpenedExactlyOnce() async throws {
        let root = makeTemporaryRoot("concurrent-open")
        try await populateEncryptedStore(at: root, entryCount: 100, payloadFileCount: 0)

        let keyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let module = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: root,
                keyStore: keyStore
            )
        )
        XCTAssertEqual(keyStore.loadCount, 0)

        let results = try await withThrowingTaskGroup(of: Int.self) { group in
            for worker in 0..<16 {
                group.addTask {
                    switch worker % 4 {
                    case 0:
                        let status = await module.status()
                        return status.availability == .ready ? 100 : -1
                    case 1:
                        return try await module.count(ClipboardHistoryQuery())
                    case 2:
                        let page = try await module.page(ClipboardHistoryQuery())
                        return page.entries.count == 100 ? 100 : -1
                    default:
                        let sync = await module.syncStatus()
                        return sync.isEnabled ? -1 : 100
                    }
                }
            }
            var collected: [Int] = []
            for try await value in group {
                collected.append(value)
            }
            return collected
        }

        XCTAssertEqual(results.count, 16)
        XCTAssertTrue(results.allSatisfy { $0 == 100 }, "Unexpected concurrent open results: \(results)")
        XCTAssertEqual(keyStore.loadCount, 1, "Concurrent callers must trigger at most one store open")
    }

    func testCloseBeforeFirstOpenAndConcurrentCloseDuringOpen() async throws {
        let root = makeTemporaryRoot("close-before-and-during-open")
        try await populateEncryptedStore(at: root, entryCount: 200, payloadFileCount: 0)

        // Subcase A: close() before first open must be a clean no-op without opening.
        let unopenedKeyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let unopened = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: root,
                keyStore: unopenedKeyStore
            )
        )
        try await unopened.closeStoreForTesting()
        XCTAssertEqual(unopenedKeyStore.loadCount, 0)
        let unopenedDB = await unopened.database
        XCTAssertNil(unopenedDB)
        // Second close (as teardown also invokes) must remain a no-op.
        try await unopened.closeStoreForTesting()
        XCTAssertEqual(unopenedKeyStore.loadCount, 0)

        // Subcase B: concurrent close() racing with an in-flight status() open.
        let racingKeyStore = AsyncOpenCountingKeyStore(key: Self.testMasterKey)
        let racing = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: root,
                keyStore: racingKeyStore
            )
        )
        let statusTask = Task { await racing.status() }
        let closeTask = Task { try await racing.closeStoreForTesting() }
        _ = await statusTask.value
        try await closeTask.value
        // Ensure final close settles cleanly regardless of arrival order.
        try await racing.closeStoreForTesting()
        let closedDB = await racing.database
        XCTAssertNil(closedDB)
        XCTAssertLessThanOrEqual(racingKeyStore.loadCount, 1)
    }

    // MARK: - Helpers

    private func makeTemporaryRoot(_ label: String) -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AnyDoor-\(label)-\(UUID().uuidString)", isDirectory: true)
        removeClipboardHistoryDirectoryAfterTest(root)
        return root
    }

    private func populateEncryptedStore(
        at root: URL,
        entryCount: Int,
        payloadFileCount: Int
    ) async throws {
        let writer = trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingStoreRoot: root,
                keyStore: AsyncOpenCountingKeyStore(key: Self.testMasterKey)
            )
        )
        let database = try await writer.requiredDatabase()
        try await database.write { database in
            let now = Date().timeIntervalSince1970
            for index in 0..<entryCount {
                let id = UUID().uuidString.lowercased()
                let text =
                    "Clipboard history benchmark entry #\(index) with searchable identifiers "
                    + "alpha-\(index) beta-\(index % 97) gamma-\(index % 251) "
                    + "and representative multi-sentence content to exercise SQLCipher pages and FTS5 trigram indexes."
                let timestamp = now - Double(index)
                try database.execute(
                    sql: """
                        INSERT INTO clipboard_entries(
                            id, captured_at, last_captured_at, preview_text
                        ) VALUES (?, ?, ?, ?)
                        """,
                    arguments: [id, timestamp, timestamp, text]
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
                        ) VALUES (?, ?, 0)
                        """,
                    arguments: [id, timestamp]
                )
            }
            try ClipboardHistoryModule.bumpSearchIndexGeneration(in: database)
        }
        if payloadFileCount > 0 {
            let payloadsDirectory = root.appendingPathComponent("payloads", isDirectory: true)
            let sample = Data(repeating: 0x5C, count: 128)
            for index in 0..<payloadFileCount {
                try sample.write(
                    to: payloadsDirectory.appendingPathComponent("bench-\(index).payload")
                )
            }
        }
        try await writer.closeStoreForTesting()
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0
            + Double(components.attoseconds) / 1_000_000_000_000_000.0
    }
}

private final class AsyncOpenCountingKeyStore: ClipboardHistoryMasterKeyStoring, Sendable {
    private struct State: Sendable {
        var key: Data?
        var loadCount = 0
        var createCount = 0
        var deleteCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(key: Data?) {
        state = OSAllocatedUnfairLock(initialState: State(key: key))
    }

    var loadCount: Int { state.withLock { $0.loadCount } }
    var createCount: Int { state.withLock { $0.createCount } }

    func load() -> ClipboardHistoryMasterKeyResult {
        state.withLock { state in
            state.loadCount += 1
            if let key = state.key {
                return .key(key)
            }
            return .missing
        }
    }

    func create() -> ClipboardHistoryMasterKeyResult {
        state.withLock { state in
            state.createCount += 1
            let created = Data(repeating: 0x7E, count: 32)
            state.key = created
            return .key(created)
        }
    }

    func delete() -> ClipboardHistoryMasterKeyResult {
        state.withLock { state in
            state.deleteCount += 1
            state.key = nil
            return .missing
        }
    }
}
