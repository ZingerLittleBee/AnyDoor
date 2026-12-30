import Foundation

/// Pure vertical-stitch logic for scrolling capture. Operates on per-row
/// fingerprints (`RowSig`) rather than pixels so the alignment math is fully
/// unit-testable without real images. `ScrollStitchAccumulator` turns each
/// captured frame into `[RowSig]`, asks `detectOverlap` how far the content
/// scrolled, then composites the newly revealed rows. No AppKit, no I/O.
enum ScrollStitch {
    /// A compact fingerprint of one pixel row. Exact integer scrolling preserves
    /// a row's pixels, so identical rows produce identical signatures.
    typealias RowSig = UInt64

    struct OverlapResult: Equatable {
        /// Rows of new content revealed at the bottom of `cur` (how far the
        /// content shifted up). `0` ⇒ the frame didn't move ⇒ bottom reached.
        let delta: Int
        let matchRatio: Double
        /// Overlapping rows shared with `prev` (`H - delta`).
        let overlap: Int
    }

    /// How far `cur` scrolled past `prev`. Both are top-to-bottom row
    /// fingerprints of equal length `H`. Tries every shift `d` in
    /// `0 ... (H - minOverlap)`, aligning `cur[0 ..< H-d]` with `prev[d ..< H]`,
    /// and keeps the best by `(ratio desc, |d - expected| asc, d desc)`. Returns
    /// `nil` when no alignment meets `minMatchRatio`, when the lengths differ, or
    /// when `prev` is a single uniform band (no reliable anchor).
    static func detectOverlap(prev: [RowSig], cur: [RowSig],
                              minOverlap: Int, minMatchRatio: Double,
                              expected: Int?) -> OverlapResult? {
        let h = prev.count
        guard h > 0, cur.count == h, minOverlap >= 1, minOverlap <= h, minMatchRatio <= 1.0 else { return nil }
        // A fully uniform previous frame can align at any offset — refuse to guess.
        if prev.allSatisfy({ $0 == prev[0] }) { return nil }

        let maxDelta = h - minOverlap
        var best: (delta: Int, ratio: Double)?

        return prev.withUnsafeBufferPointer { (prevBuf) -> OverlapResult? in
            cur.withUnsafeBufferPointer { (curBuf) -> OverlapResult? in
                guard let prevBase = prevBuf.baseAddress, let curBase = curBuf.baseAddress else {
                    return nil
                }

                func evaluate(_ d: Int) {
                    let overlap = h - d
                    let limit = Self.maxMismatchesToBeat(
                        delta: d,
                        overlap: overlap,
                        minMatchRatio: minMatchRatio,
                        best: best,
                        expected: expected
                    )
                    if limit < 0 { return }

                    var mismatches = 0
                    var i = 0
                    while i < overlap {
                        if curBase[i] != prevBase[d + i] {
                            mismatches += 1
                            if mismatches > limit { return }
                        }
                        i += 1
                    }

                    let ratio = Double(overlap - mismatches) / Double(overlap)
                    guard ratio >= minMatchRatio else { return }
                    if let b = best {
                        if Self.isBetter(candidate: (d, ratio), than: b, expected: expected) {
                            best = (d, ratio)
                        }
                    } else {
                        best = (d, ratio)
                    }
                }

                // 1. Test `expected` first: if it achieves a 1.0 match, no other shift
                // can have a higher ratio or a smaller |d - expected| (0 < |d - e|),
                // so it is mathematically guaranteed to be the unique optimum.
                var testedExpected: Int?
                if let e = expected, e >= 0, e <= maxDelta {
                    testedExpected = e
                    evaluate(e)
                    if let b = best, b.delta == e, b.ratio == 1.0 {
                        return OverlapResult(delta: b.delta, matchRatio: b.ratio, overlap: h - b.delta)
                    }
                }

                // 2. Pigeonhole rare-row index: any shift d in 0...maxDelta overlaps all
                // rows in cur[0..<minOverlap] and can tolerate at most `kNeeded - 1`
                // mismatches across the entire overlap. Therefore every valid shift MUST
                // match at least one row among any subset of `kNeeded` rows in
                // cur[0..<minOverlap]. Picking the `kNeeded` rows with fewest occurrences
                // in `prev` yields an exact superset of all winning shifts.
                let effectiveMinRatio = best.map { max(minMatchRatio, $0.ratio - 1.001e-9) } ?? minMatchRatio
                let kNeeded = Self.maxAllowedMismatches(overlap: h, minRatio: effectiveMinRatio) + 1

                if kNeeded <= minOverlap, maxDelta >= 8 {
                    struct Posting {
                        var head: Int
                        var count: Int
                    }
                    var postings = [RowSig: Posting](minimumCapacity: h)
                    var prevNext = [Int](repeating: -1, count: h)
                    for j in 0..<h {
                        let sig = prevBase[j]
                        if var entry = postings[sig] {
                            prevNext[j] = entry.head
                            entry.head = j
                            entry.count += 1
                            postings[sig] = entry
                        } else {
                            postings[sig] = Posting(head: j, count: 1)
                        }
                    }

                    var zeroCount = 0
                    var bucket1: [Int] = []
                    bucket1.reserveCapacity(min(minOverlap, kNeeded))
                    var higher: [(count: Int, index: Int)] = []

                    for i in 0..<minOverlap {
                        guard let entry = postings[curBase[i]] else {
                            zeroCount += 1
                            if zeroCount >= kNeeded {
                                // `kNeeded` rows in cur[0..<minOverlap] never appear in `prev`,
                                // so no untested shift can meet `effectiveMinRatio`.
                                return best.map { OverlapResult(delta: $0.delta, matchRatio: $0.ratio, overlap: h - $0.delta) }
                            }
                            continue
                        }
                        if entry.count == 1 {
                            bucket1.append(i)
                        } else {
                            higher.append((entry.count, i))
                        }
                    }

                    let need = kNeeded - zeroCount
                    let takeFrom1 = min(need, bucket1.count)
                    var totalPostings = takeFrom1
                    var takeFromHigher = 0

                    if takeFrom1 < need {
                        higher.sort { $0.count < $1.count }
                        takeFromHigher = need - takeFrom1
                        for idx in 0..<takeFromHigher {
                            totalPostings += higher[idx].count
                        }
                    }

                    // Use the pigeonhole candidate list unless repeating rows make the
                    // posting expansion larger than a direct scan with mismatch pruning.
                    if totalPostings <= maxDelta * 2 {
                        var visited = [UInt8](repeating: 0, count: maxDelta + 1)
                        if let e = testedExpected { visited[e] = 1 }
                        var candidates: [Int] = []
                        candidates.reserveCapacity(min(totalPostings, maxDelta + 1))

                        func addPostings(forCurIndex i: Int) {
                            guard let entry = postings[curBase[i]] else { return }
                            var j = entry.head
                            while j >= 0 {
                                let d = j - i
                                if d >= 0 && d <= maxDelta && visited[d] == 0 {
                                    visited[d] = 1
                                    candidates.append(d)
                                }
                                j = prevNext[j]
                            }
                        }

                        for idx in 0..<takeFrom1 {
                            addPostings(forCurIndex: bucket1[idx])
                        }
                        for idx in 0..<takeFromHigher {
                            addPostings(forCurIndex: higher[idx].index)
                        }

                        candidates.sort()
                        for d in candidates {
                            evaluate(d)
                        }
                        return best.map { OverlapResult(delta: $0.delta, matchRatio: $0.ratio, overlap: h - $0.delta) }
                    }
                }

                // 3. Fallback scan with best-so-far mismatch-budget early exit.
                for d in 0...maxDelta {
                    if d == testedExpected { continue }
                    evaluate(d)
                }
                return best.map { OverlapResult(delta: $0.delta, matchRatio: $0.ratio, overlap: h - $0.delta) }
            }
        }
    }

    /// Exact maximum mismatch count `m` in `0...overlap` such that
    /// `Double(overlap - m) / Double(overlap) >= minRatio`, or `-1` if impossible.
    private static func maxAllowedMismatches(overlap: Int, minRatio: Double) -> Int {
        if minRatio <= 0 { return overlap }
        if minRatio > 1 { return -1 }
        var m = min(overlap, Int((Double(overlap) * (1.0 - minRatio)).rounded(.up)) + 1)
        while m >= 0 && Double(overlap - m) / Double(overlap) < minRatio {
            m -= 1
        }
        return m
    }

    /// Exact maximum mismatch count shift `d` can incur while still beating `best`
    /// under `isBetter` and meeting `minMatchRatio`, or `-1` if even a 1.0 match cannot win.
    private static func maxMismatchesToBeat(
        delta d: Int,
        overlap: Int,
        minMatchRatio: Double,
        best: (delta: Int, ratio: Double)?,
        expected: Int?
    ) -> Int {
        guard let b = best else {
            return maxAllowedMismatches(overlap: overlap, minRatio: minMatchRatio)
        }
        let threshold = max(minMatchRatio, b.ratio - 1.001e-9)
        var m = maxAllowedMismatches(overlap: overlap, minRatio: threshold)
        while m >= 0 {
            let ratio = Double(overlap - m) / Double(overlap)
            if ratio >= minMatchRatio && isBetter(candidate: (d, ratio), than: b, expected: expected) {
                return m
            }
            m -= 1
        }
        return -1
    }

    private static func isBetter(candidate c: (delta: Int, ratio: Double),
                                 than b: (delta: Int, ratio: Double),
                                 expected: Int?) -> Bool {
        if abs(c.ratio - b.ratio) > 1e-9 { return c.ratio > b.ratio }
        if let e = expected {
            let dc = abs(c.delta - e), db = abs(b.delta - e)
            if dc != db { return dc < db }
        }
        return c.delta > b.delta
    }
}

/// Tunable stitch-alignment constants and runaway-growth caps for scrolling capture.
struct ScrollCapturePolicy {
    /// Hard cap on captured frames (runaway guard).
    var maxFrames: Int = 60
    /// Stitched height is capped at `viewportHeight * maxTotalHeightFactor`.
    var maxTotalHeightFactor: Int = 40
    /// Minimum required overlap, as a fraction of the viewport height.
    var minOverlapRatio: Double = 0.25
    /// Minimum fraction of overlapping rows that must match to accept an alignment.
    var minMatchRatio: Double = 0.9

    /// Required overlap in rows for a viewport of `viewportHeight` pixels.
    func minOverlapRows(viewportHeight: Int) -> Int {
        max(1, Int((Double(viewportHeight) * minOverlapRatio).rounded()))
    }
}
