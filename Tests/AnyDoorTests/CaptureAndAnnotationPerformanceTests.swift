import AppKit
import CoreGraphics
import QuartzCore
import XCTest
@testable import AnyDoor

private final class TrackedPixelBuffer: @unchecked Sendable {
    let bytes: UnsafeMutableRawPointer
    let count: Int

    init(count: Int) {
        self.count = count
        self.bytes = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: 16)
    }

    deinit {
        bytes.deallocate()
    }
}

@MainActor
final class CaptureAndAnnotationPerformanceTests: XCTestCase {

    // MARK: - Helpers

    /// Reference brute-force implementation of `ScrollStitch.detectOverlap`
    /// matching the original O(H^2) contract bit-for-bit.
    private nonisolated static func bruteForceDetectOverlap(
        prev: [ScrollStitch.RowSig],
        cur: [ScrollStitch.RowSig],
        minOverlap: Int,
        minMatchRatio: Double,
        expected: Int?
    ) -> ScrollStitch.OverlapResult? {
        let h = prev.count
        guard h > 0, cur.count == h, minOverlap >= 1, minOverlap <= h else { return nil }
        if prev.allSatisfy({ $0 == prev[0] }) { return nil }

        var best: (delta: Int, ratio: Double)?
        let maxDelta = h - minOverlap
        for d in 0...maxDelta {
            let overlap = h - d
            var matches = 0
            var i = 0
            while i < overlap {
                if cur[i] == prev[d + i] { matches += 1 }
                i += 1
            }
            let ratio = Double(matches) / Double(overlap)
            guard ratio >= minMatchRatio else { continue }
            if let b = best {
                let better: Bool
                if abs(ratio - b.ratio) > 1e-9 {
                    better = ratio > b.ratio
                } else if let e = expected {
                    let dc = abs(d - e), db = abs(b.delta - e)
                    better = (dc != db) ? (dc < db) : (d > b.delta)
                } else {
                    better = d > b.delta
                }
                if better { best = (d, ratio) }
            } else {
                best = (d, ratio)
            }
        }
        guard let b = best else { return nil }
        return ScrollStitch.OverlapResult(delta: b.delta, matchRatio: b.ratio, overlap: h - b.delta)
    }

    private struct SeededRNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state
        }
        mutating func nextInt(_ upperBound: Int) -> Int {
            Int(next() % UInt64(max(1, upperBound)))
        }
    }

    private func makeRowPatternImage(width: Int, rowStart: Int, rowCount: Int) -> CGImage {
        let bpr = width * 4
        var data = [UInt8](repeating: 0, count: bpr * rowCount)
        for row in 0..<rowCount {
            let v = row + rowStart
            let r = UInt8(v & 0xFF)
            let g = UInt8((v >> 8) & 0xFF)
            let b = UInt8((v &* 31) & 0xFF)
            let rowOffset = row * bpr
            for x in 0..<width {
                let o = rowOffset + x * 4
                data[o] = r
                data[o + 1] = g
                data[o + 2] = b
                data[o + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(data) as CFData)!
        return CGImage(
            width: width, height: rowCount, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func makeFastSolidImage(width: Int, height: Int, r: CGFloat = 0.25, g: CGFloat = 0.55, b: CGFloat = 0.85) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func quadrantImage(_ w: Int = 160, _ h: Int = 120) -> CGImage {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let top = y < h / 2
                let left = x < w / 2
                let rgb: (UInt8, UInt8, UInt8)
                switch (top, left) {
                case (true, true): rgb = (255, 0, 0)
                case (true, false): rgb = (0, 255, 0)
                case (false, true): rgb = (0, 0, 255)
                case (false, false): rgb = (255, 255, 0)
                }
                bytes[i] = rgb.0
                bytes[i + 1] = rgb.1
                bytes[i + 2] = rgb.2
                bytes[i + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private func readPixel(_ img: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let data = img.dataProvider!.data!
        let ptr = CFDataGetBytePtr(data)!
        let i = y * img.bytesPerRow + x * (img.bitsPerPixel / 8)
        return (Int(ptr[i]), Int(ptr[i + 1]), Int(ptr[i + 2]))
    }

    private func elapsedMs(_ body: () -> Void) -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        body()
        return (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    }

    // MARK: - 1. Exhaustive detectOverlap Equivalence (120+ cases)

    func testDetectOverlapMatchesBruteForceOracleAcrossExhaustiveCases() {
        var rng = SeededRNG(state: 0xDEADBEEF_CAFEBABE)
        var checkedCases = 0

        func assertEquivalent(
            prev: [ScrollStitch.RowSig],
            cur: [ScrollStitch.RowSig],
            minOverlap: Int,
            minMatchRatio: Double,
            expected: Int?,
            label: String
        ) {
            checkedCases += 1
            let oracle = Self.bruteForceDetectOverlap(
                prev: prev, cur: cur,
                minOverlap: minOverlap, minMatchRatio: minMatchRatio, expected: expected
            )
            let fast = ScrollStitch.detectOverlap(
                prev: prev, cur: cur,
                minOverlap: minOverlap, minMatchRatio: minMatchRatio, expected: expected
            )
            XCTAssertEqual(fast, oracle, "Mismatch in case \(checkedCases) (\(label))")
        }

        // Edge cases: empty, mismatched lengths, uniform, tiny h, extreme minMatchRatio.
        assertEquivalent(prev: [], cur: [], minOverlap: 1, minMatchRatio: 0.9, expected: nil, label: "empty")
        assertEquivalent(prev: [1, 2, 3], cur: [1, 2], minOverlap: 1, minMatchRatio: 0.9, expected: nil, label: "len-mismatch")
        assertEquivalent(prev: [7, 7, 7, 7, 7], cur: [7, 7, 7, 7, 7], minOverlap: 2, minMatchRatio: 0.9, expected: 1, label: "uniform")
        assertEquivalent(prev: [1, 2, 3], cur: [1, 2, 3], minOverlap: 0, minMatchRatio: 0.9, expected: nil, label: "zero-minOverlap")
        assertEquivalent(prev: [1, 2, 3], cur: [1, 2, 3], minOverlap: 4, minMatchRatio: 0.9, expected: nil, label: "huge-minOverlap")
        assertEquivalent(prev: [1, 2, 3, 4], cur: [1, 2, 3, 4], minOverlap: 2, minMatchRatio: 1.05, expected: 0, label: "ratio>1")
        assertEquivalent(prev: [1, 2, 3, 4, 5], cur: [9, 8, 7, 6, 5], minOverlap: 2, minMatchRatio: 0.0, expected: 1, label: "ratio=0")

        // Small heights & boundary minOverlap.
        for h in [2, 3, 5, 8, 12, 20] {
            let base = (0..<(h * 2)).map { UInt64($0 + 100) }
            for delta in [0, 1, h / 2, h - 1] {
                let prev = Array(base[0..<h])
                let cur = Array(base[delta..<(delta + h)])
                for exp in [nil, delta, max(0, delta - 1), -3, h + 5] as [Int?] {
                    assertEquivalent(
                        prev: prev, cur: cur,
                        minOverlap: max(1, h / 4), minMatchRatio: 0.9, expected: exp,
                        label: "small-h=\(h)-d=\(delta)-e=\(String(describing: exp))"
                    )
                }
            }
        }

        // Repeating stripe patterns (worst-case tie-breaking & fallback path).
        for period in [2, 3, 4, 7, 13, 25] {
            let h = 120
            let prev = (0..<h).map { UInt64(($0 % period) + 1) }
            let cur = (0..<h).map { UInt64((($0 + period / 2 + 1) % period) + 1) }
            for exp in [nil, 0, period, period * 2, period * 3 + 1, 50] as [Int?] {
                assertEquivalent(
                    prev: prev, cur: cur,
                    minOverlap: 30, minMatchRatio: 0.9, expected: exp,
                    label: "stripes-p=\(period)-e=\(String(describing: exp))"
                )
            }
        }

        // Mostly uniform frame with a sparse unique band (ambiguous tie-breaking).
        for bandWidth in [1, 5, 15, 30] {
            var prev = [ScrollStitch.RowSig](repeating: 42, count: 100)
            var cur = [ScrollStitch.RowSig](repeating: 42, count: 100)
            for i in 40..<(40 + bandWidth) { prev[i] = UInt64(5000 + i) }
            for i in 22..<(22 + bandWidth) { cur[i] = UInt64(5000 + i + 18) }
            for exp in [nil, 18, 10, 26] as [Int?] {
                assertEquivalent(
                    prev: prev, cur: cur,
                    minOverlap: 25, minMatchRatio: 0.9, expected: exp,
                    label: "sparse-band=\(bandWidth)-e=\(String(describing: exp))"
                )
            }
        }

        // Randomized noisy scrolls, disjoint frames, and low-minMatchRatio cases.
        for trial in 0..<60 {
            let h = 40 + rng.nextInt(160)
            let minOverlap = max(1, h / 4)
            let maxDelta = h - minOverlap
            let alphabet = [4, 16, 1000][trial % 3]
            let prev = (0..<h).map { _ in UInt64(rng.nextInt(alphabet) + 1) }
            var cur: [ScrollStitch.RowSig]
            if trial % 5 == 0 {
                // Disjoint / no overlap (triggers pigeonhole zeroCount fast exit).
                cur = (0..<h).map { UInt64(100_000 + trial * 1000 + $0) }
            } else {
                let trueDelta = rng.nextInt(maxDelta + 1)
                cur = (0..<h).map { i in
                    let src = i + trueDelta
                    if src < h { return prev[src] }
                    return UInt64(rng.nextInt(alphabet) + 1)
                }
                // Inject 0..14% noise.
                let noiseCount = (h * (trial % 15)) / 100
                for _ in 0..<noiseCount {
                    cur[rng.nextInt(h)] = UInt64(900_000 + rng.nextInt(50_000))
                }
            }
            let ratio = [0.5, 0.85, 0.9, 0.95, 1.0][trial % 5]
            let exp: Int? = (trial % 3 == 0) ? nil : rng.nextInt(maxDelta + 1)
            assertEquivalent(
                prev: prev, cur: cur,
                minOverlap: minOverlap, minMatchRatio: ratio, expected: exp,
                label: "rand-\(trial)-h=\(h)-r=\(ratio)"
            )
        }

        XCTAssertGreaterThanOrEqual(checkedCases, 120)
    }

    // MARK: - 2. Tight Slice Detachment & Bi-Directional Integrity

    private func makeTrackedRowPatternImage(
        width: Int,
        rowStart: Int,
        rowCount: Int
    ) -> (image: CGImage, owner: TrackedPixelBuffer) {
        let bpr = width * 4
        let owner = TrackedPixelBuffer(count: bpr * rowCount)
        let ptr = owner.bytes.assumingMemoryBound(to: UInt8.self)
        for row in 0..<rowCount {
            let v = row + rowStart
            let r = UInt8(v & 0xFF)
            let g = UInt8((v >> 8) & 0xFF)
            let b = UInt8((v &* 31) & 0xFF)
            let rowOffset = row * bpr
            for x in 0..<width {
                let o = rowOffset + x * 4
                ptr[o] = r
                ptr[o + 1] = g
                ptr[o + 2] = b
                ptr[o + 3] = 255
            }
        }
        let info = Unmanaged.passRetained(owner).toOpaque()
        let provider = CGDataProvider(
            dataInfo: info,
            data: owner.bytes,
            size: owner.count,
            releaseData: { info, _, _ in
                guard let info else { return }
                Unmanaged<TrackedPixelBuffer>.fromOpaque(info).release()
            }
        )!
        let image = CGImage(
            width: width, height: rowCount, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: bpr, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
        return (image, owner)
    }

    func testScrollStitchAccumulatorDetachesTightSliceBackingStore() throws {
        let width = 640
        let viewportH = 400
        let delta = 40

        let frame0 = makeRowPatternImage(width: width, rowStart: 100, rowCount: viewportH)
        let acc = ScrollStitchAccumulator()
        let seed = try XCTUnwrap(acc.ingestReturningSlice(frame0))
        XCTAssertEqual(seed.placement, .seed)
        XCTAssertEqual(seed.height, viewportH)

        // Prove that naive `CGImage.cropping(to:)` retains the parent full-viewport
        // backing buffer, whereas `ScrollStitchAccumulator` detaches the tight strip
        // so the parent buffer is freed as soon as the viewport frame is released.
        weak var weakNaiveParent: TrackedPixelBuffer?
        var naiveCrop: CGImage?
        autoreleasepool {
            let tracked = makeTrackedRowPatternImage(width: width, rowStart: 100 + delta, rowCount: viewportH)
            weakNaiveParent = tracked.owner
            naiveCrop = tracked.image.cropping(to: CGRect(x: 0, y: viewportH - delta, width: width, height: delta))
        }
        XCTAssertNotNil(naiveCrop)
        XCTAssertNotNil(weakNaiveParent, "Naive CGImage.cropping(to:) retains the full-viewport backing buffer")
        autoreleasepool { naiveCrop = nil }
        XCTAssertNil(weakNaiveParent)

        weak var weakDetachedParent: TrackedPixelBuffer?
        var appendedSlice: ScrollStitchAccumulator.AcceptedSlice?
        autoreleasepool {
            let tracked = makeTrackedRowPatternImage(width: width, rowStart: 100 + delta, rowCount: viewportH)
            weakDetachedParent = tracked.owner
            appendedSlice = acc.ingestReturningSlice(tracked.image)
        }
        let appended = try XCTUnwrap(appendedSlice)
        XCTAssertEqual(appended.placement, .appendBottom)
        XCTAssertEqual(appended.height, delta)
        XCTAssertEqual(appended.image.width, width)
        XCTAssertEqual(appended.image.height, delta)
        XCTAssertNil(weakDetachedParent, "Detached slice must release the full-viewport source backing buffer immediately")

        // Verify upward scroll also prepends a detached slice and releases its source buffer.
        let accUp = ScrollStitchAccumulator()
        _ = accUp.ingestReturningSlice(frame0)
        weak var weakUpParent: TrackedPixelBuffer?
        var prependedSlice: ScrollStitchAccumulator.AcceptedSlice?
        autoreleasepool {
            let tracked = makeTrackedRowPatternImage(width: width, rowStart: 100 - delta, rowCount: viewportH)
            weakUpParent = tracked.owner
            prependedSlice = accUp.ingestReturningSlice(tracked.image)
        }
        let prepended = try XCTUnwrap(prependedSlice)
        XCTAssertEqual(prepended.placement, .prependTop)
        XCTAssertEqual(prepended.height, delta)
        XCTAssertNil(weakUpParent, "Prepended detached slice must release the full-viewport source backing buffer")
        XCTAssertEqual(accUp.totalHeight, viewportH + delta)
        XCTAssertEqual(accUp.composite()?.height, viewportH + delta)
    }

    // MARK: - 3. ScrollCaptureSessionWindow Singleton Leak Check

    func testScrollCaptureSessionWindowDismissReleasesPreviewSlicesAndClosures() {
        let window = ScrollCaptureSessionWindow()
        weak var weakSliceImage: NSImage?
        var callbackTarget: NSObject? = NSObject()
        weak let weakCallbackTarget = callbackTarget

        autoreleasepool {
            let cg = makeFastSolidImage(width: 600, height: 300)
            let img = NSImage(cgImage: cg, size: NSSize(width: 600, height: 300))
            weakSliceImage = img

            let captured = callbackTarget
            window.model.onDone = { _ = captured }
            window.model.onCancel = { _ = captured }
            window.appendPreviewSlice(img, placement: .seed, totalHeightPx: 1440)
            window.appendPreviewSlice(
                NSImage(cgImage: makeFastSolidImage(width: 600, height: 120), size: NSSize(width: 600, height: 120)),
                placement: .appendBottom,
                totalHeightPx: 1920
            )
            window.appendPreviewSlice(
                NSImage(cgImage: makeFastSolidImage(width: 600, height: 80), size: NSSize(width: 600, height: 80)),
                placement: .prependTop,
                totalHeightPx: 2240
            )
            XCTAssertEqual(window.model.previewSlices.count, 3)
            XCTAssertEqual(window.model.heightPx, 2240)
            XCTAssertEqual(window.model.lastPlacement, .prependTop)
        }
        callbackTarget = nil

        autoreleasepool {
            window.dismiss()
        }

        XCTAssertTrue(window.model.previewSlices.isEmpty)
        XCTAssertEqual(window.model.heightPx, 0)
        XCTAssertNil(window.model.onDone)
        XCTAssertNil(window.model.onCancel)
        XCTAssertNil(weakSliceImage, "dismiss() must release retained preview NSImage immediately")
        XCTAssertNil(weakCallbackTarget, "dismiss() must clear onDone/onCancel closures")
    }

    // MARK: - 4. Annotation Viewport Backing Parity, Caching & processCache Cleanup

    func testAnnotationViewportBackingPreservesOrientationCropAndDirectElementOverlay() throws {
        let base = quadrantImage(160, 120)
        let redaction = AnnotationElement(kind: .redaction(CGRect(x: 0, y: 0, width: 80, height: 60)))

        // Full view scaled 0.5x -> 80x60.
        let backing = try XCTUnwrap(AnnotationRenderer.renderViewportBacking(
            baseImage: base,
            elements: [redaction],
            shownRect: CGRect(x: 0, y: 0, width: 160, height: 120),
            outputPixelSize: CGSize(width: 80, height: 60)
        ))
        XCTAssertEqual(backing.width, 80)
        XCTAssertEqual(backing.height, 60)

        let tl = readPixel(backing, 20, 15)
        let tr = readPixel(backing, 60, 15)
        let bl = readPixel(backing, 20, 45)
        let br = readPixel(backing, 60, 45)
        XCTAssertTrue(tl.r < 40 && tl.g < 40 && tl.b < 40, "TL should be redacted black, got \(tl)")
        XCTAssertTrue(tr.g > 200 && tr.r < 80 && tr.b < 80, "TR should be green, got \(tr)")
        XCTAssertTrue(bl.b > 200 && bl.r < 80 && bl.g < 80, "BL should be blue, got \(bl)")
        XCTAssertTrue(br.r > 200 && br.g > 200 && br.b < 80, "BR should be yellow, got \(br)")

        // Cropped shownRect over BR yellow quadrant.
        let croppedBacking = try XCTUnwrap(AnnotationRenderer.renderViewportBacking(
            baseImage: base,
            elements: [],
            shownRect: CGRect(x: 80, y: 60, width: 80, height: 60),
            outputPixelSize: CGSize(width: 80, height: 60)
        ))
        let brCenter = readPixel(croppedBacking, 40, 30)
        XCTAssertTrue(brCenter.r > 200 && brCenter.g > 200 && brCenter.b < 80, "Cropped BR should be yellow, got \(brCenter)")

        // Direct active-element overlay into a flipped context (CanvasNSView parity).
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: 60)
        ctx.scaleBy(x: 1, y: -1)
        let ns = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        NSImage(cgImage: base, size: NSSize(width: 80, height: 60)).draw(in: CGRect(x: 0, y: 0, width: 80, height: 60))
        AnnotationRenderer.drawElement(
            redaction,
            baseImage: base,
            in: ctx,
            fitted: CGRect(x: 0, y: 0, width: 80, height: 60),
            shownRect: CGRect(x: 0, y: 0, width: 160, height: 120)
        )
        NSGraphicsContext.restoreGraphicsState()

        let overlayOut = try XCTUnwrap(ctx.makeImage())
        let ovTL = readPixel(overlayOut, 20, 15)
        let ovBR = readPixel(overlayOut, 60, 45)
        XCTAssertTrue(ovTL.r < 40 && ovTL.g < 40 && ovTL.b < 40, "Direct drawElement TL should be black, got \(ovTL)")
        XCTAssertTrue(ovBR.r > 200 && ovBR.g > 200 && ovBR.b < 80, "Direct drawElement BR should remain yellow, got \(ovBR)")
    }

    func testAnnotationCanvasSkipsBackingRebuildsDuringCropDragAndClearsProcessCacheOnTeardown() throws {
        AnnotationRenderer.clearProcessCache()
        let base = makeFastSolidImage(width: 600, height: 400)
        let model = AnnotationEditorModel(image: base)
        model.document.add(AnnotationElement(kind: .blur(CGRect(x: 40, y: 40, width: 120, height: 80))))
        model.noteMutation()

        let canvas = CanvasNSView(model: model)
        canvas.frame = NSRect(x: 0, y: 0, width: 300, height: 200)

        let drawCtx = try XCTUnwrap(CGContext(
            data: nil, width: 300, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        drawCtx.translateBy(x: 0, y: 200)
        drawCtx.scaleBy(x: 1, y: -1)
        let drawNS = NSGraphicsContext(cgContext: drawCtx, flipped: true)

        func renderFrame() {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = drawNS
            canvas.draw(canvas.bounds)
            NSGraphicsContext.restoreGraphicsState()
        }

        // Initial draw populates viewport backing and CoreImage blur cache.
        renderFrame()
        XCTAssertEqual(canvas.backingRebuildCountForTesting, 1)
        XCTAssertGreaterThanOrEqual(AnnotationRenderer.processCacheCount, 1)

        // Enter crop session and simulate 15 live crop-handle updates: ZERO backing rebuilds.
        model.setTool(.crop)
        for i in 1...15 {
            model.updateCropRect(CGRect(x: CGFloat(i * 4), y: CGFloat(i * 2), width: 300, height: 200))
            canvas.syncFromModel()
            renderFrame()
        }
        XCTAssertEqual(canvas.backingRebuildCountForTesting, 1, "Crop drag must never rebuild viewport backing")

        // Commit crop -> shownRect changes -> rebuilds once.
        model.commitCropSession()
        canvas.syncFromModel()
        renderFrame()
        XCTAssertEqual(canvas.backingRebuildCountForTesting, 2)

        // Undo crop -> shownRect restores -> rebuilds once.
        model.undo()
        canvas.syncFromModel()
        renderFrame()
        XCTAssertEqual(canvas.backingRebuildCountForTesting, 3)

        // Teardown releases cached CoreImage blur/pixelate outputs.
        canvas.teardown()
        XCTAssertEqual(AnnotationRenderer.processCacheCount, 0, "Closing editor must clear AnnotationRenderer.processCache")
    }

    // MARK: - 5. Selection Overlay Even-Odd Cutout Geometry

    func testSelectionOverlayDimCutoutPathEvenOddSemantics() {
        let bounds = CGRect(x: 0, y: 0, width: 2560, height: 1440)

        // No cutout -> entire screen is dimmed.
        let fullDim = SelectionOverlayWindow.makeDimCutoutPath(bounds: bounds, cutout: nil)
        XCTAssertTrue(fullDim.contains(CGPoint(x: 500, y: 500), using: .evenOdd))

        // Active cutout -> interior is punched transparent, exterior remains dimmed.
        let selection = CGRect(x: 400, y: 300, width: 800, height: 500)
        let punched = SelectionOverlayWindow.makeDimCutoutPath(bounds: bounds, cutout: selection)
        XCTAssertFalse(punched.contains(CGPoint(x: 700, y: 500), using: .evenOdd), "Selection interior must be un-dimmed")
        XCTAssertTrue(punched.contains(CGPoint(x: 50, y: 50), using: .evenOdd), "Outside selection must remain dimmed")

        // Out-of-bounds cutout must not corrupt the path.
        let outside = SelectionOverlayWindow.makeDimCutoutPath(bounds: bounds, cutout: CGRect(x: 3000, y: 3000, width: 200, height: 200))
        XCTAssertTrue(outside.contains(CGPoint(x: 500, y: 500), using: .evenOdd))
    }

    // MARK: - 6. Real macOS ARM64 10WH Benchmarks

    func testBenchmarks10WH() throws {
        // --- Benchmark 1: ScrollStitch.detectOverlap (2880px Retina + worst-case stripes) ---
        let h = 2880
        let minOverlap = ScrollCapturePolicy().minOverlapRows(viewportHeight: h)
        let docSigs = (0..<(h + 600)).map { UInt64($0 &+ 1) &* 0x9E37_79B9_7F4A_7C15 }
        let prev2880 = Array(docSigs[0..<h])
        let curSteady = Array(docSigs[240..<(h + 240)])
        let curVar = Array(docSigs[310..<(h + 310)])
        let curNoMatch = (0..<h).map { UInt64($0 + 50_000) &* 0x517C_C1B7_2722_0A95 }

        var resA: ScrollStitch.OverlapResult?
        var resB: ScrollStitch.OverlapResult?
        let bruteSteadyMs = elapsedMs {
            resA = Self.bruteForceDetectOverlap(prev: prev2880, cur: curSteady, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        let optSteadyMs = elapsedMs {
            resB = ScrollStitch.detectOverlap(prev: prev2880, cur: curSteady, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        XCTAssertEqual(resA, resB)
        XCTAssertEqual(resB?.delta, 240)

        let bruteVarMs = elapsedMs {
            resA = Self.bruteForceDetectOverlap(prev: prev2880, cur: curVar, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        let optVarMs = elapsedMs {
            resB = ScrollStitch.detectOverlap(prev: prev2880, cur: curVar, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        XCTAssertEqual(resA, resB)
        XCTAssertEqual(resB?.delta, 310)

        let bruteNoMatchMs = elapsedMs {
            resA = Self.bruteForceDetectOverlap(prev: prev2880, cur: curNoMatch, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        let optNoMatchMs = elapsedMs {
            resB = ScrollStitch.detectOverlap(prev: prev2880, cur: curNoMatch, minOverlap: minOverlap, minMatchRatio: 0.9, expected: 240)
        }
        XCTAssertNil(resA)
        XCTAssertNil(resB)

        // Bad condition: repeating stripes (period 16) at H=1440.
        let hStripe = 1440
        let stripePrev = (0..<hStripe).map { UInt64(($0 % 16) + 1) }
        let stripeCur = (0..<hStripe).map { UInt64((($0 + 48) % 16) + 1) }
        let bruteStripeMs = elapsedMs {
            resA = Self.bruteForceDetectOverlap(prev: stripePrev, cur: stripeCur, minOverlap: 360, minMatchRatio: 0.9, expected: 48)
        }
        let optStripeMs = elapsedMs {
            resB = ScrollStitch.detectOverlap(prev: stripePrev, cur: stripeCur, minOverlap: 360, minMatchRatio: 0.9, expected: 48)
        }
        XCTAssertEqual(resA, resB)

        print(String(format: "10WH_BENCH: detectOverlap_2880_steady brute_ms=%.3f opt_ms=%.3f speedup=%.1fx",
                     bruteSteadyMs, optSteadyMs, bruteSteadyMs / max(0.001, optSteadyMs)))
        print(String(format: "10WH_BENCH: detectOverlap_2880_variable brute_ms=%.3f opt_ms=%.3f speedup=%.1fx",
                     bruteVarMs, optVarMs, bruteVarMs / max(0.001, optVarMs)))
        print(String(format: "10WH_BENCH: detectOverlap_2880_nomatch brute_ms=%.3f opt_ms=%.3f speedup=%.1fx",
                     bruteNoMatchMs, optNoMatchMs, bruteNoMatchMs / max(0.001, optNoMatchMs)))
        print(String(format: "10WH_BENCH: detectOverlap_1440_stripes brute_ms=%.3f opt_ms=%.3f speedup=%.1fx",
                     bruteStripeMs, optStripeMs, bruteStripeMs / max(0.001, optStripeMs)))

        // --- Benchmark 2: 30-frame 2560x1440 Scroll Capture Live Preview + Tight-Slice Memory ---
        let vpW = 2560, vpH = 1440, stepH = 240, frameCount = 30
        let sampleFrame = makeFastSolidImage(width: vpW, height: vpH)
        var legacySlices: [(image: CGImage, height: Int)] = [(sampleFrame, vpH)]
        var optSlices: [(image: CGImage, height: Int)] = [(sampleFrame, vpH)]
        var naiveBackingBytes = sampleFrame.bytesPerRow * vpH
        var detachedBackingBytes = sampleFrame.bytesPerRow * vpH

        let legacyLiveMs = elapsedMs {
            for i in 1..<frameCount {
                let cropped = sampleFrame.cropping(to: CGRect(x: 0, y: vpH - stepH, width: vpW, height: stepH))!
                legacySlices.append((cropped, stepH))
                naiveBackingBytes += sampleFrame.bytesPerRow * vpH
                if i % 3 == 0 {
                    _ = ScrollCaptureEngine.composite(slices: legacySlices)
                }
            }
        }

        let optLiveMs = elapsedMs {
            _ = ScrollCaptureEngine.downscaleForPreview(sampleFrame, maxWidth: 600)
            for _ in 1..<frameCount {
                let detached = ScrollCaptureEngine.detachedSlice(from: sampleFrame, topRow: vpH - stepH, height: stepH)!
                optSlices.append((detached, stepH))
                detachedBackingBytes += detached.bytesPerRow * stepH
                _ = ScrollCaptureEngine.downscaleForPreview(detached, maxWidth: 600)
            }
        }
        let finalCompositeMs = elapsedMs {
            _ = ScrollCaptureEngine.composite(slices: optSlices)
        }
        let naiveMB = Double(naiveBackingBytes) / (1024 * 1024)
        let detachedMB = Double(detachedBackingBytes) / (1024 * 1024)
        print(String(format: "10WH_BENCH: scroll_live_30x2560x1440 legacy_live_ms=%.2f opt_live_ms=%.2f live_speedup=%.1fx final_composite_ms=%.2f backing_before_mb=%.1f backing_after_mb=%.1f mem_ratio=%.1fx",
                     legacyLiveMs, optLiveMs, legacyLiveMs / max(0.001, optLiveMs), finalCompositeMs,
                     naiveMB, detachedMB, naiveMB / max(0.001, detachedMB)))

        // --- Benchmark 3: 4K Annotation Canvas 30 interactive drag frames ---
        let base4K = makeFastSolidImage(width: 3840, height: 2160)
        let doc = AnnotationDocument(baseImage: base4K)
        doc.add(AnnotationElement(kind: .rectangle(CGRect(x: 200, y: 200, width: 800, height: 500))))
        doc.add(AnnotationElement(kind: .arrow(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 600, y: 400))))
        let activeID = doc.add(AnnotationElement(kind: .arrow(from: CGPoint(x: 300, y: 300), to: CGPoint(x: 350, y: 350))))

        let legacyAnnotMs = elapsedMs {
            for i in 0..<30 {
                doc.updateLastKind(.arrow(from: CGPoint(x: 300, y: 300), to: CGPoint(x: CGFloat(400 + i * 40), y: CGFloat(400 + i * 25))))
                _ = AnnotationRenderer.render(doc, applyCrop: false)
            }
        }

        let viewportSize = CGSize(width: 1920, height: 1080)
        let fitted = CGRect(origin: .zero, size: CGSize(width: 960, height: 540))
        let shown = doc.imageBounds
        let viewCtx = try XCTUnwrap(CGContext(
            data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        viewCtx.translateBy(x: 0, y: 540)
        viewCtx.scaleBy(x: 1, y: -1)
        let viewNS = NSGraphicsContext(cgContext: viewCtx, flipped: true)

        let optAnnotMs = elapsedMs {
            let backingCG = AnnotationRenderer.renderViewportBacking(
                baseImage: base4K,
                elements: doc.elements,
                excludingElementID: activeID,
                shownRect: shown,
                outputPixelSize: viewportSize
            )!
            let backingNS = NSImage(cgImage: backingCG, size: fitted.size)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = viewNS
            for i in 0..<30 {
                let active = AnnotationElement(
                    id: activeID,
                    kind: .arrow(from: CGPoint(x: 300, y: 300), to: CGPoint(x: CGFloat(400 + i * 40), y: CGFloat(400 + i * 25)))
                )
                backingNS.draw(in: fitted)
                AnnotationRenderer.drawElement(active, baseImage: base4K, in: viewCtx, fitted: fitted, shownRect: shown)
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        AnnotationRenderer.clearProcessCache()

        print(String(format: "10WH_BENCH: annotation_4k_30frames legacy_ms=%.2f opt_ms=%.2f speedup=%.1fx",
                     legacyAnnotMs, optAnnotMs, legacyAnnotMs / max(0.001, optAnnotMs)))

        // --- Benchmark 4: 4K Selection Overlay 30 drag frames (double-blit vs CALayer/CAShapeLayer) ---
        let screenBounds = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let overlayCtx = try XCTUnwrap(CGContext(
            data: nil, width: 3840, height: 2160, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        overlayCtx.scaleBy(x: 2, y: 2)

        let legacyOverlayMs = elapsedMs {
            for i in 0..<30 {
                let sel = CGRect(x: CGFloat(100 + i * 10), y: CGFloat(100 + i * 5), width: 600, height: 400)
                overlayCtx.draw(base4K, in: screenBounds)
                overlayCtx.setFillColor(CGColor(gray: 0, alpha: 0.35))
                overlayCtx.fill(screenBounds)
                overlayCtx.saveGState()
                overlayCtx.clip(to: sel)
                overlayCtx.draw(base4K, in: screenBounds)
                overlayCtx.restoreGState()
                overlayCtx.setStrokeColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
                overlayCtx.setLineWidth(1.5)
                overlayCtx.stroke(sel)
            }
        }

        let frozenLayer = CALayer()
        let dimLayer = CAShapeLayer()
        dimLayer.fillRule = .evenOdd
        dimLayer.fillColor = CGColor(gray: 0, alpha: 0.35)
        frozenLayer.frame = screenBounds
        dimLayer.frame = screenBounds
        frozenLayer.contents = base4K

        let chromeCtx = try XCTUnwrap(CGContext(
            data: nil, width: 960, height: 540, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let optOverlayMs = elapsedMs {
            for i in 0..<30 {
                let sel = CGRect(x: CGFloat(100 + i * 10), y: CGFloat(100 + i * 5), width: 600, height: 400)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                dimLayer.path = SelectionOverlayWindow.makeDimCutoutPath(bounds: screenBounds, cutout: sel)
                CATransaction.commit()
                chromeCtx.setStrokeColor(CGColor(red: 0, green: 0.5, blue: 1, alpha: 1))
                chromeCtx.setLineWidth(1.5)
                chromeCtx.stroke(CGRect(x: sel.minX * 0.5, y: sel.minY * 0.5, width: sel.width * 0.5, height: sel.height * 0.5))
            }
        }

        print(String(format: "10WH_BENCH: selection_overlay_4k_30frames legacy_ms=%.2f opt_ms=%.2f speedup=%.1fx",
                     legacyOverlayMs, optOverlayMs, legacyOverlayMs / max(0.001, optOverlayMs)))
    }
}
