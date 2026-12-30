import Darwin
import Foundation

/// Pure, side-effect-free parsing and composition of `/etc/hosts`.
///
/// `/etc/hosts` is treated as: prefix (system content) + an optional AnyDoor
/// managed block + suffix (also system content). AnyDoor only ever rewrites
/// the managed block; prefix and suffix are preserved verbatim.
enum HostsFile {
    static let beginMarker = "# >>> AnyDoor managed block - do not edit below this line >>>"
    static let endMarker = "# <<< AnyDoor managed block end <<<"

    private static let beginMarkerBytes = Array(beginMarker.utf8)
    private static let endMarkerBytes = Array(endMarker.utf8)
    private static let minMarkerBytes = min(beginMarkerBytes.count, endMarkerBytes.count)
    private static let profileHeaderPrefixBytes = Array("# --- ".utf8)
    private static let profileHeaderSuffixBytes = Array(" ---".utf8)

    struct Parsed: Equatable {
        var prefix: String
        var managed: String?
        var suffix: String
    }

    enum RecoveryError: Error { case ambiguousMarkers }

    private enum MarkerKind: Equatable {
        case begin
        case end
    }

    private struct MarkerScan {
        var trimmedMarkers: [MarkerKind] = []
        var exactBeginStart: Int?
        var exactBeginEnd: Int?
        var exactEndStart: Int?
        var exactEndEnd: Int?
    }

    /// Single-pass parse and profile recovery used by `HostsManager.reload()` so
    /// `/etc/hosts` is scanned once instead of three times.
    static func parseForRecovery(in raw: String) throws -> (parsed: Parsed, profiles: [(name: String?, content: String)]) {
        var contiguous = raw
        contiguous.makeContiguousUTF8()
        let scan = scanMarkers(in: contiguous, collectTrimmedMarkers: true)
        let parsed = buildParsed(from: contiguous, scan: scan)
        guard !scan.trimmedMarkers.isEmpty else {
            return (parsed, [])
        }
        guard scan.trimmedMarkers == [.begin, .end], let managed = parsed.managed else {
            throw RecoveryError.ambiguousMarkers
        }
        let profiles = try extractProfiles(from: managed)
        return (parsed, profiles)
    }

    /// Recover every managed line, including comments and unnamed legacy data.
    /// Ambiguous boundaries must never be used as a basis for a rewrite.
    static func managedProfiles(in raw: String) throws -> [(name: String?, content: String)] {
        try parseForRecovery(in: raw).profiles
    }

    /// Split raw hosts text. When the markers are absent or malformed (begin
    /// without a following end), the whole file is treated as system prefix.
    static func parse(_ raw: String) -> Parsed {
        var contiguous = raw
        contiguous.makeContiguousUTF8()
        let scan = scanMarkers(in: contiguous, collectTrimmedMarkers: false)
        return buildParsed(from: contiguous, scan: scan)
    }

    /// Recompose hosts text: preserved prefix, a freshly built managed block
    /// for the active profiles (omitted entirely when none), then preserved
    /// suffix. Output always ends with a single trailing newline.
    static func compose(parsed: Parsed, activeProfiles: [(name: String, content: String)]) -> String {
        var sections: [String] = []

        let prefix = trimTrailingNewlines(parsed.prefix)
        if !prefix.isEmpty { sections.append(prefix) }

        // Blank profiles (no meaningful content) contribute nothing — not even a
        // header — so toggling or deleting them produces an unchanged file and
        // never triggers a privileged write.
        let entries: [String] = activeProfiles.compactMap { profile in
            let body = trimTrailingNewlines(sanitizeContent(profile.content))
            guard hasNonWhitespace(body) else { return nil }
            return "# --- \(sanitizeName(profile.name)) ---\n\(body)"
        }
        if !entries.isEmpty {
            sections.append(([beginMarker] + entries + [endMarker]).joined(separator: "\n"))
        }

        let suffix = trimTrailingNewlines(parsed.suffix)
        if !suffix.isEmpty { sections.append(suffix) }

        return sections.joined(separator: "\n\n") + "\n"
    }

    /// Trim leading and trailing newline characters without bridging or copying
    /// when none are present.
    static func trimSurroundingNewlines(_ s: String) -> String {
        var start = s.startIndex
        var end = s.endIndex
        while start < end && s[start].isNewline {
            s.formIndex(after: &start)
        }
        while end > start {
            let prev = s.index(before: end)
            if !s[prev].isNewline { break }
            end = prev
        }
        if start == s.startIndex && end == s.endIndex {
            return s
        }
        return String(s[start..<end])
    }

    static func hasNonWhitespace<S: StringProtocol>(_ s: S) -> Bool {
        s.contains { !$0.isWhitespace && !$0.isNewline }
    }

    /// Remove any lines from profile content that would forge our markers.
    private static func sanitizeContent(_ content: String) -> String {
        var contiguous = content
        contiguous.makeContiguousUTF8()
        let needsSanitize = contiguous.utf8.withContiguousStorageIfAvailable { buffer -> Bool in
            guard let base = buffer.baseAddress, buffer.count >= minMarkerBytes else { return false }
            return beginMarkerBytes.withUnsafeBufferPointer { beginBuf in
                endMarkerBytes.withUnsafeBufferPointer { endBuf in
                    guard let beginBase = beginBuf.baseAddress, let endBase = endBuf.baseAddress else {
                        return false
                    }
                    return containsBytes(base, count: buffer.count, needle: beginBase, needleCount: beginBuf.count)
                        || containsBytes(base, count: buffer.count, needle: endBase, needleCount: endBuf.count)
                }
            }
        } ?? true

        guard needsSanitize else { return content }

        return content
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0 != beginMarker && $0 != endMarker }
            .joined(separator: "\n")
    }

    /// Keep profile names single-line so they cannot break the comment header.
    private static func sanitizeName(_ name: String) -> String {
        name.replacingOccurrences(of: "\n", with: " ")
    }

    private static func trimTrailingNewlines(_ s: String) -> String {
        let utf8 = s.utf8
        var end = utf8.endIndex
        while end > utf8.startIndex {
            let prev = utf8.index(before: end)
            if utf8[prev] != 0x0A { break }
            end = prev
        }
        return end == utf8.endIndex ? s : String(s[..<end])
    }

    static func trimLeadingNewlines(_ s: String) -> String {
        let utf8 = s.utf8
        var start = utf8.startIndex
        while start < utf8.endIndex && utf8[start] == 0x0A {
            utf8.formIndex(after: &start)
        }
        return start == utf8.startIndex ? s : String(s[start...])
    }

    private static func buildParsed(from raw: String, scan: MarkerScan) -> Parsed {
        guard let beginStart = scan.exactBeginStart,
              let beginEnd = scan.exactBeginEnd,
              let endStart = scan.exactEndStart,
              let endEnd = scan.exactEndEnd else {
            return Parsed(prefix: raw, managed: nil, suffix: "")
        }

        let utf8 = raw.utf8
        let startIdx = utf8.startIndex

        let prefix: String
        if beginStart == 0 {
            prefix = ""
        } else {
            let prefixEnd = utf8.index(startIdx, offsetBy: beginStart - 1)
            prefix = String(raw[..<prefixEnd])
        }

        let managed: String
        let managedStartOffset = beginEnd + 1
        if managedStartOffset >= endStart {
            managed = ""
        } else {
            let managedStart = utf8.index(startIdx, offsetBy: managedStartOffset)
            let managedEnd = utf8.index(startIdx, offsetBy: endStart - 1)
            managed = String(raw[managedStart..<managedEnd])
        }

        let suffix: String
        let rawCount = utf8.count
        if endEnd >= rawCount {
            suffix = ""
        } else {
            var suffixStart = utf8.index(startIdx, offsetBy: endEnd + 1)
            while suffixStart < utf8.endIndex && utf8[suffixStart] == 0x0A {
                utf8.formIndex(after: &suffixStart)
            }
            suffix = suffixStart < utf8.endIndex ? String(raw[suffixStart...]) : ""
        }

        return Parsed(prefix: prefix, managed: managed, suffix: suffix)
    }

    private static func scanMarkers(in raw: String, collectTrimmedMarkers: Bool) -> MarkerScan {
        var result = MarkerScan()
        _ = raw.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            let count = buffer.count
            beginMarkerBytes.withUnsafeBufferPointer { beginBuf in
                endMarkerBytes.withUnsafeBufferPointer { endBuf in
                    guard let beginBase = beginBuf.baseAddress,
                          let endBase = endBuf.baseAddress else { return }
                    let beginLen = beginBuf.count
                    let endLen = endBuf.count
                    let minLen = minMarkerBytes

                    var offset = 0
                    while true {
                        let lineStart = offset
                        let remaining = count - offset
                        let lineEnd: Int
                        if remaining > 0, let nlPtr = memchr(base.advanced(by: offset), 0x0A, remaining) {
                            lineEnd = UnsafeRawPointer(base).distance(to: nlPtr)
                        } else {
                            lineEnd = count
                        }
                        let lineLen = lineEnd - lineStart

                        if result.exactBeginStart == nil {
                            if lineLen == beginLen
                                && base[lineStart] == 0x23
                                && memcmp(base.advanced(by: lineStart), beginBase, beginLen) == 0 {
                                result.exactBeginStart = lineStart
                                result.exactBeginEnd = lineEnd
                                if collectTrimmedMarkers {
                                    result.trimmedMarkers.append(.begin)
                                }
                            } else if collectTrimmedMarkers && lineLen >= minLen {
                                appendTrimmedMarkers(
                                    in: raw,
                                    base: base,
                                    lineStart: lineStart,
                                    lineEnd: lineEnd,
                                    beginBase: beginBase,
                                    beginLen: beginLen,
                                    endBase: endBase,
                                    endLen: endLen,
                                    into: &result.trimmedMarkers
                                )
                            }
                        } else if result.exactEndStart == nil {
                            if lineLen == endLen
                                && base[lineStart] == 0x23
                                && memcmp(base.advanced(by: lineStart), endBase, endLen) == 0 {
                                result.exactEndStart = lineStart
                                result.exactEndEnd = lineEnd
                                if collectTrimmedMarkers {
                                    result.trimmedMarkers.append(.end)
                                } else {
                                    break
                                }
                            } else if collectTrimmedMarkers && lineLen >= minLen {
                                appendTrimmedMarkers(
                                    in: raw,
                                    base: base,
                                    lineStart: lineStart,
                                    lineEnd: lineEnd,
                                    beginBase: beginBase,
                                    beginLen: beginLen,
                                    endBase: endBase,
                                    endLen: endLen,
                                    into: &result.trimmedMarkers
                                )
                            }
                        } else if collectTrimmedMarkers && lineLen >= minLen {
                            appendTrimmedMarkers(
                                in: raw,
                                base: base,
                                lineStart: lineStart,
                                lineEnd: lineEnd,
                                beginBase: beginBase,
                                beginLen: beginLen,
                                endBase: endBase,
                                endLen: endLen,
                                into: &result.trimmedMarkers
                            )
                        }

                        if lineEnd == count {
                            break
                        }
                        offset = lineEnd + 1
                    }
                }
            }
        }
        return result
    }

    private static func appendTrimmedMarkers(
        in raw: String,
        base: UnsafePointer<UInt8>,
        lineStart: Int,
        lineEnd: Int,
        beginBase: UnsafePointer<UInt8>,
        beginLen: Int,
        endBase: UnsafePointer<UInt8>,
        endLen: Int,
        into markers: inout [MarkerKind]
    ) {
        let lineLen = lineEnd - lineStart
        var needsUnicodePath = false
        var i = lineStart
        while i < lineEnd {
            let b = base[i]
            if b == 0x0D || b == 0x0B || b == 0x0C || b >= 0x80 {
                needsUnicodePath = true
                break
            }
            i += 1
        }

        if !needsUnicodePath {
            var s = lineStart
            var e = lineEnd
            while s < e && (base[s] == 0x20 || base[s] == 0x09) { s += 1 }
            while e > s && (base[e - 1] == 0x20 || base[e - 1] == 0x09) { e -= 1 }
            let trimmedLen = e - s
            guard trimmedLen >= minMarkerBytes, base[s] == 0x23 else { return }
            if trimmedLen == beginLen && memcmp(base.advanced(by: s), beginBase, beginLen) == 0 {
                markers.append(.begin)
            } else if trimmedLen == endLen && memcmp(base.advanced(by: s), endBase, endLen) == 0 {
                markers.append(.end)
            }
            return
        }

        let linePtr = base.advanced(by: lineStart)
        guard containsBytes(linePtr, count: lineLen, needle: beginBase, needleCount: beginLen)
            || containsBytes(linePtr, count: lineLen, needle: endBase, needleCount: endLen) else {
            return
        }

        let utf8 = raw.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: lineStart)
        let endIdx = utf8.index(utf8.startIndex, offsetBy: lineEnd)
        for subline in String(raw[startIdx..<endIdx]).components(separatedBy: .newlines) {
            let trimmed = subline.trimmingCharacters(in: .whitespaces)
            if trimmed == beginMarker {
                markers.append(.begin)
            } else if trimmed == endMarker {
                markers.append(.end)
            }
        }
    }

    private static func extractProfiles(from managed: String) throws -> [(name: String?, content: String)] {
        var contiguous = managed
        contiguous.makeContiguousUTF8()
        let stable = contiguous
        var profiles: [(name: String?, content: String)] = []

        _ = try stable.utf8.withContiguousStorageIfAvailable { buffer in
            guard let base = buffer.baseAddress, buffer.count > 0 else { return }
            let count = buffer.count
            let utf8 = stable.utf8
            let startIdx = utf8.startIndex

            try profileHeaderPrefixBytes.withUnsafeBufferPointer { prefixBuf in
                try profileHeaderSuffixBytes.withUnsafeBufferPointer { suffixBuf in
                    guard let prefixBase = prefixBuf.baseAddress,
                          let suffixBase = suffixBuf.baseAddress else { return }
                    let prefixLen = prefixBuf.count // 6: "# --- "
                    let suffixLen = suffixBuf.count // 4: " ---"
                    let minHeaderLen = prefixLen + suffixLen + 1 // > 10

                    var currentName: String?
                    var bodyStart = 0
                    var offset = 0

                    while true {
                        let lineStart = offset
                        let remaining = count - offset
                        let lineEnd: Int
                        if remaining > 0, let nlPtr = memchr(base.advanced(by: offset), 0x0A, remaining) {
                            lineEnd = UnsafeRawPointer(base).distance(to: nlPtr)
                        } else {
                            lineEnd = count
                        }
                        let lineLen = lineEnd - lineStart

                        let isHeader = lineLen >= minHeaderLen
                            && base[lineStart] == 0x23
                            && memcmp(base.advanced(by: lineStart), prefixBase, prefixLen) == 0
                            && memcmp(base.advanced(by: lineEnd - suffixLen), suffixBase, suffixLen) == 0

                        if isHeader {
                            if lineStart > bodyStart {
                                let bodyStartIdx = utf8.index(startIdx, offsetBy: bodyStart)
                                let bodyEndIdx = utf8.index(startIdx, offsetBy: lineStart - 1)
                                let slice = stable[bodyStartIdx..<bodyEndIdx]
                                if hasNonWhitespace(slice) {
                                    profiles.append((currentName, String(slice)))
                                } else if currentName != nil {
                                    throw RecoveryError.ambiguousMarkers
                                }
                            } else if currentName != nil {
                                throw RecoveryError.ambiguousMarkers
                            }

                            let nameStartIdx = utf8.index(startIdx, offsetBy: lineStart + prefixLen)
                            let nameEndIdx = utf8.index(startIdx, offsetBy: lineEnd - suffixLen)
                            currentName = String(stable[nameStartIdx..<nameEndIdx])
                            bodyStart = lineEnd < count ? lineEnd + 1 : count
                        }

                        if lineEnd == count {
                            break
                        }
                        offset = lineEnd + 1
                    }

                    if bodyStart < count {
                        let bodyStartIdx = utf8.index(startIdx, offsetBy: bodyStart)
                        let slice = stable[bodyStartIdx...]
                        if hasNonWhitespace(slice) {
                            profiles.append((currentName, String(slice)))
                        } else if currentName != nil {
                            throw RecoveryError.ambiguousMarkers
                        }
                    } else if currentName != nil {
                        throw RecoveryError.ambiguousMarkers
                    }
                }
            }
        }

        return profiles
    }

    private static func containsBytes(
        _ haystack: UnsafePointer<UInt8>,
        count haystackCount: Int,
        needle: UnsafePointer<UInt8>,
        needleCount: Int
    ) -> Bool {
        guard needleCount > 0, haystackCount >= needleCount else { return false }
        let firstByte = Int32(needle[0])
        var offset = 0
        let limit = haystackCount - needleCount + 1
        while offset < limit {
            guard let found = memchr(haystack.advanced(by: offset), firstByte, limit - offset) else {
                return false
            }
            let foundOffset = UnsafeRawPointer(haystack).distance(to: found)
            if memcmp(haystack.advanced(by: foundOffset), needle, needleCount) == 0 {
                return true
            }
            offset = foundOffset + 1
        }
        return false
    }
}
