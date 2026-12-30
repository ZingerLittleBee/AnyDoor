import AppKit
import ClipboardHistoryTestSupport
import ImageIO
import Observation
import XCTest

@testable import AnyDoor
@testable import ClipboardHistory

@MainActor
final class ClipboardWallPerformanceTests: XCTestCase {
    // MARK: - 1. O(N) invalidation & zero generation leak across 5,000 entries

    func testInvalidateChangedMaterializations5000EntriesAndPrunesGenerations()
        async
    {
        let count = 5_000
        let initial = makeEntries(count: count, revision: 0)
        // Rapid-edit wave: 500 entries bump their materializationRevision,
        // 500 entries drop off the tail, and 500 new entries arrive.
        var editedWave = makeEntries(count: 500, startIndex: count, revision: 0)
        editedWave.reserveCapacity(count)
        for index in 0..<(count - 500) {
            let original = initial[index]
            let bumped = index < 500
            editedWave.append(
                ClipboardHistoryEntry(
                    id: original.id,
                    capturedAt: original.capturedAt,
                    previewText: original.previewText,
                    facets: original.facets,
                    isFavorite: original.isFavorite,
                    tagIDs: original.tagIDs,
                    source: original.source,
                    materializationRevision: bumped ? 1 : 0
                )
            )
        }

        let feed = WallPerfFeed(pages: [
            ClipboardHistoryPage(
                entries: initial,
                nextCursor: nil,
                cursorDisposition: .initial
            ),
            ClipboardHistoryPage(
                entries: editedWave,
                nextCursor: nil,
                cursorDisposition: .initial
            ),
            ClipboardHistoryPage(
                entries: [],
                nextCursor: nil,
                cursorDisposition: .initial
            ),
        ])
        let model = ClipboardHistoryPresentationModel(
            operations: ClipboardHistoryPresentationOperations(
                status: {
                    ClipboardHistoryStatus(
                        availability: .ready,
                        isMonitoring: true,
                        searchIndex: .ready
                    )
                },
                page: { _, _ in await feed.nextPage() },
                apply: { _ in .notFound },
                materialize: { _ in Self.exactTextMaterialization("item") },
                tagDefinitions: { [] }
            )
        )
        await model.reload()
        XCTAssertEqual(model.entries.count, count)

        // Seed plain-text eligibility across all 5,000 entries (worst-case
        // dictionary size that previously made invalidateChangedMaterializations
        // O(N^2)).
        for entry in initial {
            _ = await model.materialization(
                for: entry.id,
                purpose: .preview,
                recordsFailure: false
            )
        }
        XCTAssertTrue(model.supportsPlainTextPaste(for: initial[0].id))
        XCTAssertTrue(model.supportsPlainTextPaste(for: initial[count - 1].id))

        let editStart = ContinuousClock.now
        await model.setQuery(ClipboardHistoryQuery(text: "wave1"))
        let editElapsed = ContinuousClock.now - editStart

        // Edited entries lost eligibility; unchanged entries kept it.
        XCTAssertFalse(model.supportsPlainTextPaste(for: initial[0].id))
        XCTAssertTrue(model.supportsPlainTextPaste(for: initial[500].id))
        // Dropped tail entries were pruned from both eligibility and generations.
        XCTAssertFalse(model.supportsPlainTextPaste(for: initial[count - 1].id))
        XCTAssertEqual(model.trackedEntryGenerationCountForTesting, 500)

        // Clearing to an empty query result must drop all 5,000 entries in a
        // single O(N) pass and leave zero leaked generation entries.
        let clearStart = ContinuousClock.now
        await model.setQuery(ClipboardHistoryQuery(text: "empty"))
        let clearElapsed = ContinuousClock.now - clearStart
        XCTAssertEqual(model.entries.count, 0)
        XCTAssertEqual(model.trackedEntryGenerationCountForTesting, 0)
        XCTAssertFalse(model.supportsPlainTextPaste(for: initial[500].id))
        XCTAssertFalse(model.selectedSupportsPlainTextPaste)

        let editMs = Self.milliseconds(editElapsed)
        let clearMs = Self.milliseconds(clearElapsed)
        print(
            String(
                format:
                    "10WH_BENCH: invalidateChangedMaterializations_5000_edit_ms=%.3f clear_ms=%.3f trackedGenerationsAfterClear=%d",
                editMs,
                clearMs,
                model.trackedEntryGenerationCountForTesting
            )
        )
        XCTAssertLessThan(
            editMs,
            500,
            "5,000-entry invalidateChangedMaterializations should be O(N), not O(N^2)"
        )
        XCTAssertLessThan(
            clearMs,
            500,
            "5,000-entry clear invalidation should be O(N), not O(N^2)"
        )
    }

    // MARK: - 2. O(1) selection stepping & jumping across 5,000 entries

    func testRapidSelectionSteppingAndJumpingAcross5000EntriesIsO1() async {
        let count = 5_000
        let entries = makeEntries(count: count, revision: 0)
        let feed = WallPerfFeed(pages: [
            ClipboardHistoryPage(
                entries: entries,
                nextCursor: nil,
                cursorDisposition: .initial
            )
        ])
        let model = ClipboardHistoryPresentationModel(
            operations: ClipboardHistoryPresentationOperations(
                status: {
                    ClipboardHistoryStatus(
                        availability: .ready,
                        isMonitoring: true,
                        searchIndex: .ready
                    )
                },
                page: { _, _ in await feed.nextPage() },
                apply: { _ in .notFound },
                materialize: { _ in ClipboardHistoryMaterialization(items: []) },
                tagDefinitions: { [] }
            )
        )
        await model.reload()
        let state = ClipboardWallState(presentation: model)

        // Move near the tail (worst case for O(N) linear scans).
        let startIndex = 4_900
        state.select(entries[startIndex].id)
        XCTAssertEqual(state.selectedIndex, startIndex)
        XCTAssertEqual(state.selectedItem?.id, entries[startIndex].id)

        let step50Start = ContinuousClock.now
        for offset in 1...50 {
            state.moveRight()
            let idx = state.selectedIndex
            let item = state.selectedItem
            let window = state.renderWindow
            XCTAssertEqual(idx, startIndex + offset)
            XCTAssertEqual(item?.id, entries[startIndex + offset].id)
            XCTAssertTrue(window.contains(startIndex + offset))
        }
        let step50Elapsed = ContinuousClock.now - step50Start

        // Jump across 5,000 entries (tail, head, middle, pseudo-random indices).
        let jumpTargets = (0..<500).map { step in
            (step * 997 + 13) % count
        }
        let jump500Start = ContinuousClock.now
        for target in jumpTargets {
            state.select(entries[target].id)
            XCTAssertEqual(state.selectedIndex, target)
            XCTAssertEqual(state.selectedItem?.id, entries[target].id)
            XCTAssertTrue(state.renderWindow.contains(target))
        }
        let jump500Elapsed = ContinuousClock.now - jump500Start

        let step50Ms = Self.milliseconds(step50Elapsed)
        let jump500Ms = Self.milliseconds(jump500Elapsed)
        print(
            String(
                format:
                    "10WH_BENCH: selection_50_steps_5000_entries_ms=%.3f selection_500_jumps_5000_entries_ms=%.3f",
                step50Ms,
                jump500Ms
            )
        )
        XCTAssertLessThan(step50Ms, 200)
        XCTAssertLessThan(jump500Ms, 500)
    }

    // MARK: - 3. 100% image/screenshot wall: preview-only mount & off-main decode cache

    func testHundredPercentImageWallLoadsPreviewOnlyAndNeverEagerlyDecryptsHostAction()
        async throws
    {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AnyDoor-WallPerf-Images-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        removeClipboardHistoryDirectoryAfterTest(directory)
        let module = try trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingDatabaseURL: directory.appendingPathComponent("history.sqlite"),
                databaseKey: Data(repeating: 0x51, count: 32)
            )
        )

        // Capture 16 distinct multi-MB noisy PNGs (each ~1.5-3 MB uncompressed/compressed
        // full-res PNG) in the real encrypted store.
        let imageCount = 16
        var capturedIDs: [ClipboardHistoryEntryID] = []
        capturedIDs.reserveCapacity(imageCount)
        for index in 0..<imageCount {
            let png = try Self.makeNoisyPNG(width: 1024, height: 1024, seed: UInt32(index + 1))
            let provenance: ClipboardHistoryBitmapProvenance =
                index.isMultiple(of: 2) ? .anyDoorScreenshot : .image
            let outcome = try await module.capture(
                ClipboardHistoryCaptureRequest(
                    source: .anyDoor,
                    content: .bitmap(png, provenance: provenance)
                )
            )
            capturedIDs.append(outcome.entryID)
        }

        let counter = MaterializePurposeRecorder()
        let baseOps = ClipboardHistoryPresentationOperations(module: module)
        let instrumentedOps = ClipboardHistoryPresentationOperations(
            status: baseOps.status,
            page: baseOps.page,
            count: baseOps.count,
            apply: baseOps.apply,
            materialize: { request in
                let result = try await baseOps.materialize(request)
                let bytes = result.firstBitmapData?.count ?? 0
                await counter.record(purpose: request.purpose, bytes: bytes)
                return result
            },
            tagDefinitions: baseOps.tagDefinitions,
            sourceSummaries: baseOps.sourceSummaries
        )
        let model = ClipboardHistoryPresentationModel(operations: instrumentedOps)
        await model.reload()
        XCTAssertEqual(model.entries.count, imageCount)

        // Simulate a 64-card wall mount (4 passes across the 16 real encrypted
        // multi-MB image entries) following the exact ClipboardCardView mount
        // path: `.preview` + off-main `decodedPreviewImage`, plus
        // `ensurePlainTextEligibility` for the selected card ONLY.
        let previewMountStart = ContinuousClock.now
        for round in 0..<4 {
            for entry in model.entries {
                let identity = model.materializationIdentity(for: entry)
                let preview = await model.materialization(
                    for: entry.id,
                    purpose: .preview,
                    recordsFailure: false
                )
                if let data = preview?.firstBitmapData,
                    model.cachedPreviewImage(forIdentity: identity) == nil
                {
                    let decoded = await model.decodedPreviewImage(
                        from: data,
                        forIdentity: identity
                    )
                    XCTAssertNotNil(decoded)
                }
                if round == 0, entry.id == model.selectedID {
                    await model.ensurePlainTextEligibility(for: entry)
                }
            }
        }
        let previewMountElapsed = ContinuousClock.now - previewMountStart

        let hostActionCountAfterMount = await counter.count(for: .hostAction)
        let plainTextCountAfterMount = await counter.count(for: .plainTextPaste)
        let previewBytes = await counter.bytes(for: .preview)
        XCTAssertEqual(
            hostActionCountAfterMount,
            0,
            "Mounting a 100% image wall must NEVER eagerly materialize full-res .hostAction payloads"
        )
        XCTAssertEqual(
            plainTextCountAfterMount,
            0,
            "Pure image/screenshot selection skips .plainTextPaste probe"
        )
        XCTAssertFalse(model.selectedSupportsPlainTextPaste)

        // Verify O(1) synchronous cache lookup for body re-evaluations (1,000 lookups).
        let firstEntry = try XCTUnwrap(model.entries.first)
        let firstIdentity = model.materializationIdentity(for: firstEntry)
        let cacheLookupStart = ContinuousClock.now
        for _ in 0..<1_000 {
            let hit = model.cachedPreviewImage(forIdentity: firstIdentity)
            XCTAssertNotNil(hit)
        }
        let cacheLookupElapsed = ContinuousClock.now - cacheLookupStart

        // Measure what one full-res `.hostAction` decrypt actually weighs (on-demand only).
        let sampleFullRes = await model.materialization(
            for: firstEntry.id,
            purpose: .hostAction,
            usesCache: false,
            recordsFailure: false
        )
        let singleFullResBytes = sampleFullRes?.firstBitmapData?.count ?? 0
        let estimated64HostActionBytes = singleFullResBytes * 64
        XCTAssertGreaterThan(
            singleFullResBytes,
            100_000,
            "Fixture image should be a realistic large full-res PNG"
        )
        XCTAssertLessThan(
            previewBytes,
            estimated64HostActionBytes / 5,
            "Preview thumbnails must be dramatically smaller than 64 full-res .hostAction payloads"
        )

        print(
            String(
                format:
                    "10WH_BENCH: image_wall_64_card_preview_ms=%.3f preview_bytes=%d estimated_64_hostAction_bytes=%d host_action_calls_on_mount=%d cached_nsimage_1000_lookups_ms=%.3f",
                Self.milliseconds(previewMountElapsed),
                previewBytes,
                estimated64HostActionBytes,
                hostActionCountAfterMount,
                Self.milliseconds(cacheLookupElapsed)
            )
        )
    }

    // MARK: - 4. @Observable redraw isolation during 64-card loads

    func testObservableRedrawIsolationDuring64CardLoads() async throws {
        let entries = makeEntries(count: 64, revision: 0)
        let feed = WallPerfFeed(pages: [
            ClipboardHistoryPage(
                entries: entries,
                nextCursor: nil,
                cursorDisposition: .initial
            )
        ])
        let model = ClipboardHistoryPresentationModel(
            operations: ClipboardHistoryPresentationOperations(
                status: {
                    ClipboardHistoryStatus(
                        availability: .ready,
                        isMonitoring: true,
                        searchIndex: .ready
                    )
                },
                page: { _, _ in await feed.nextPage() },
                apply: { _ in .notFound },
                materialize: { _ in Self.exactTextMaterialization("hello") },
                tagDefinitions: { [] }
            )
        )
        await model.reload()
        let selectedEntry = try XCTUnwrap(model.selectedEntry)
        XCTAssertEqual(selectedEntry.id, entries[0].id)

        // Track what ClipboardWallView.hints and a mounted ClipboardCardView observe.
        let hintCounter = ObservationCounter()
        let identityCounter = ObservationCounter()
        withObservationTracking {
            _ = model.selectedSupportsPlainTextPaste
        } onChange: {
            MainActor.assumeIsolated {
                hintCounter.count += 1
            }
        }
        withObservationTracking {
            _ = model.materializationIdentity(for: selectedEntry)
        } onChange: {
            MainActor.assumeIsolated {
                identityCounter.count += 1
            }
        }

        // Load previews for all 63 NON-selected cards.
        for entry in entries.dropFirst() {
            _ = await model.materialization(
                for: entry.id,
                purpose: .preview,
                recordsFailure: false
            )
        }

        XCTAssertEqual(
            hintCounter.count,
            0,
            "Non-selected card loads must not invalidate ClipboardWallView.hints"
        )
        XCTAssertEqual(
            identityCounter.count,
            0,
            "Non-selected card loads must not invalidate mounted cards' materializationIdentity"
        )

        // Now load the selected card: selectedSupportsPlainTextPaste flips false -> true ONCE.
        _ = await model.materialization(
            for: selectedEntry.id,
            purpose: .preview,
            recordsFailure: false
        )
        XCTAssertEqual(hintCounter.count, 1)
        XCTAssertTrue(model.selectedSupportsPlainTextPaste)
        XCTAssertEqual(identityCounter.count, 0)

        print(
            "10WH_BENCH: observable_invalidations_63_nonselected_loads=0 selected_hint_flip_invalidations=\(hintCounter.count)"
        )
    }

    // MARK: - 5. Plain-text paste hint on selected rich-text/HTML + image hybrid entry

    func testPlainTextPasteHintOnSelectedRichTextHTMLEntryWithoutHostAction()
        async throws
    {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AnyDoor-WallPerf-PlainText-\(UUID().uuidString)",
                isDirectory: true
            )
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        removeClipboardHistoryDirectoryAfterTest(directory)
        let module = try trackClipboardHistoryModule(
            ClipboardHistoryModule(
                testingDatabaseURL: directory.appendingPathComponent("history.sqlite"),
                databaseKey: Data(repeating: 0x52, count: 32)
            )
        )

        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name(
                "ClipboardWallPerformanceTests.\(UUID().uuidString)"
            )
        )
        defer { pasteboard.releaseGlobally() }

        // 1) Hybrid rich-text/HTML + bitmap entry: has BOTH a stored thumbnail
        //    AND exact plain text (so `.preview` returns only the thumbnail!).
        let png = try Self.makeNoisyPNG(width: 512, height: 512, seed: 77)
        pasteboard.clearContents()
        let hybridItem = NSPasteboardItem()
        XCTAssertTrue(hybridItem.setString("Rich HTML title", forType: .string))
        XCTAssertTrue(
            hybridItem.setData(
                Data("<b>Rich HTML title</b>".utf8),
                forType: .html
            )
        )
        XCTAssertTrue(hybridItem.setData(png, forType: .png))
        XCTAssertTrue(pasteboard.writeObjects([hybridItem]))
        let hybridCapture = try await module.capture(
            ClipboardHistoryPasteboardCaptureRequest(pasteboard: pasteboard),
            source: .anyDoor
        )
        guard case .captured(let hybridOutcome) = hybridCapture else {
            return XCTFail("Expected hybrid rich-text/HTML + image capture to succeed")
        }

        // 2) Mixed multi-item entry (item 0 has text, item 1 has only a PNG):
        //    carries both `.text` and `.image` facets, so `.plainTextPaste`
        //    probes SQLite and rejects with `.operationUnavailable` (false)
        //    without ever decrypting the full-res bitmap via `.hostAction`.
        pasteboard.clearContents()
        let mixedTextItem = NSPasteboardItem()
        XCTAssertTrue(mixedTextItem.setString("first item", forType: .string))
        let mixedImageItem = NSPasteboardItem()
        XCTAssertTrue(
            mixedImageItem.setData(
                try Self.makeNoisyPNG(width: 512, height: 512, seed: 79),
                forType: .png
            )
        )
        XCTAssertTrue(pasteboard.writeObjects([mixedTextItem, mixedImageItem]))
        let mixedCapture = try await module.capture(
            ClipboardHistoryPasteboardCaptureRequest(pasteboard: pasteboard),
            source: .anyDoor
        )
        guard case .captured(let mixedOutcome) = mixedCapture else {
            return XCTFail("Expected mixed text+image capture to succeed")
        }

        // 3) Pure image entry (no text).
        let pureImageOutcome = try await module.capture(
            ClipboardHistoryCaptureRequest(
                source: .anyDoor,
                content: .bitmap(
                    try Self.makeNoisyPNG(width: 512, height: 512, seed: 88),
                    provenance: .image
                )
            )
        )

        let counter = MaterializePurposeRecorder()
        let baseOps = ClipboardHistoryPresentationOperations(module: module)
        let model = ClipboardHistoryPresentationModel(
            operations: ClipboardHistoryPresentationOperations(
                status: baseOps.status,
                page: baseOps.page,
                count: baseOps.count,
                apply: baseOps.apply,
                materialize: { request in
                    let result = try await baseOps.materialize(request)
                    await counter.record(
                        purpose: request.purpose,
                        bytes: result.firstBitmapData?.count ?? 0
                    )
                    return result
                },
                tagDefinitions: baseOps.tagDefinitions,
                sourceSummaries: baseOps.sourceSummaries
            )
        )
        await model.reload()

        // Select hybrid rich-text/HTML + image entry: preview loads thumbnail only,
        // ensurePlainTextEligibility probes via .plainTextPaste without .hostAction!
        model.select(hybridOutcome.entryID)
        let hybridEntry = try XCTUnwrap(model.selectedEntry)
        _ = await model.materialization(
            for: hybridEntry.id,
            purpose: .preview,
            recordsFailure: false
        )
        await model.ensurePlainTextEligibility(for: hybridEntry)
        XCTAssertTrue(
            model.selectedSupportsPlainTextPaste,
            "Hybrid rich-text/HTML + image entry must still advertise ⌥↵ plain-text paste"
        )
        XCTAssertTrue(model.supportsPlainTextPaste(for: hybridEntry.id))

        // Select mixed text+image entry: must be false without .hostAction.
        model.select(mixedOutcome.entryID)
        let mixedEntry = try XCTUnwrap(model.selectedEntry)
        XCTAssertTrue(mixedEntry.facets.contains(.text))
        await model.ensurePlainTextEligibility(for: mixedEntry)
        XCTAssertFalse(model.selectedSupportsPlainTextPaste)

        // Select pure image entry: must be false without .hostAction.
        model.select(pureImageOutcome.entryID)
        let imageEntry = try XCTUnwrap(model.selectedEntry)
        await model.ensurePlainTextEligibility(for: imageEntry)
        XCTAssertFalse(model.selectedSupportsPlainTextPaste)

        // Switch back to hybrid entry: cached eligibility updates synchronously!
        model.select(hybridOutcome.entryID)
        XCTAssertTrue(model.selectedSupportsPlainTextPaste)

        let hostActionCalls = await counter.count(for: .hostAction)
        XCTAssertEqual(
            hostActionCalls,
            0,
            "Plain-text paste hint must never trigger full-res .hostAction decryption"
        )
    }

    // MARK: - 6. Decoded preview cache invalidation on reload

    func testDecodedPreviewImageCacheInvalidatesOnReload() async throws {
        let entry = makeEntries(count: 1, revision: 0, facets: [.image])[0]
        let png = try Self.makeNoisyPNG(width: 64, height: 64, seed: 9)
        let feed = WallPerfFeed(pages: [
            ClipboardHistoryPage(
                entries: [entry],
                nextCursor: nil,
                cursorDisposition: .initial
            ),
            ClipboardHistoryPage(
                entries: [entry],
                nextCursor: nil,
                cursorDisposition: .initial
            ),
        ])
        let model = ClipboardHistoryPresentationModel(
            operations: ClipboardHistoryPresentationOperations(
                status: {
                    ClipboardHistoryStatus(
                        availability: .ready,
                        isMonitoring: true,
                        searchIndex: .ready
                    )
                },
                page: { _, _ in await feed.nextPage() },
                apply: { _ in .notFound },
                materialize: { _ in
                    ClipboardHistoryMaterialization(
                        items: [
                            ClipboardHistoryMaterializedItem(
                                representations: [
                                    .data(typeIdentifier: "public.png", png)
                                ]
                            )
                        ]
                    )
                },
                tagDefinitions: { [] }
            )
        )
        await model.reload()
        let identityBefore = model.materializationIdentity(for: entry)
        XCTAssertNil(model.cachedPreviewImage(forIdentity: identityBefore))

        let decoded = await model.decodedPreviewImage(
            from: png,
            forIdentity: identityBefore
        )
        XCTAssertNotNil(decoded)
        XCTAssertTrue(
            model.cachedPreviewImage(forIdentity: identityBefore) === decoded
        )

        await model.reload()
        let identityAfter = model.materializationIdentity(for: entry)
        XCTAssertNotEqual(identityBefore, identityAfter)
        XCTAssertNil(model.cachedPreviewImage(forIdentity: identityBefore))
        XCTAssertNil(model.cachedPreviewImage(forIdentity: identityAfter))
    }

    // MARK: - Helpers

    private func makeEntries(
        count: Int,
        startIndex: Int = 0,
        revision: Int64,
        facets: Set<ClipboardHistoryFacet> = [.text]
    ) -> [ClipboardHistoryEntry] {
        (startIndex..<(startIndex + count)).map { index in
            ClipboardHistoryEntry(
                id: ClipboardHistoryEntryID(UUID()),
                capturedAt: Date(
                    timeIntervalSinceReferenceDate: Double(index)
                ),
                previewText: "Entry \(index)",
                facets: facets,
                isFavorite: false,
                source: .unknown,
                materializationRevision: revision
            )
        }
    }

    private nonisolated static func exactTextMaterialization(
        _ text: String
    ) -> ClipboardHistoryMaterialization {
        ClipboardHistoryMaterialization(
            items: [
                ClipboardHistoryMaterializedItem(
                    representations: [
                        .text(
                            typeIdentifier: "public.utf8-plain-text",
                            value: text
                        )
                    ]
                )
            ]
        )
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0
            + Double(components.attoseconds) / 1e15
    }

    private static func makeNoisyPNG(
        width: Int,
        height: Int,
        seed: UInt32
    ) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var state = seed == 0 ? 1 : seed
        for index in stride(from: 0, to: bytes.count, by: 4) {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[index] = UInt8((state >> 24) & 0xFF)
            bytes[index + 1] = UInt8((state >> 16) & 0xFF)
            bytes[index + 2] = UInt8((state >> 8) & 0xFF)
            bytes[index + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let data = Data(bytes)
        let provider = try XCTUnwrap(CGDataProvider(data: data as CFData))
        let cgImage = try XCTUnwrap(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let out = NSMutableData()
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithData(
                out,
                "public.png" as CFString,
                1,
                nil
            )
        )
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return out as Data
    }
}

private actor WallPerfFeed {
    private var pages: [ClipboardHistoryPage]

    init(pages: [ClipboardHistoryPage]) {
        self.pages = pages
    }

    func nextPage() -> ClipboardHistoryPage {
        guard !pages.isEmpty else {
            return ClipboardHistoryPage(
                entries: [],
                nextCursor: nil,
                cursorDisposition: .initial
            )
        }
        if pages.count > 1 {
            return pages.removeFirst()
        }
        return pages[0]
    }
}

private actor MaterializePurposeRecorder {
    private var counts: [ClipboardHistoryMaterializationPurpose: Int] = [:]
    private var totalBytes: [ClipboardHistoryMaterializationPurpose: Int] = [:]

    func record(
        purpose: ClipboardHistoryMaterializationPurpose,
        bytes: Int
    ) {
        counts[purpose, default: 0] += 1
        totalBytes[purpose, default: 0] += bytes
    }

    func count(for purpose: ClipboardHistoryMaterializationPurpose) -> Int {
        counts[purpose, default: 0]
    }

    func bytes(for purpose: ClipboardHistoryMaterializationPurpose) -> Int {
        totalBytes[purpose, default: 0]
    }
}

@MainActor
private final class ObservationCounter {
    var count = 0
}
