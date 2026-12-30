import Foundation
import PluginInterface

/// Pure builder for the Hosts drill-in options in the command palette: one
/// checkable row per profile (checkmark = active, committing toggles), plus
/// a System Hosts row and a fixed Open Hosts Manager footer action. Takes
/// already-fetched profiles so it unit tests without singletons.
@MainActor
enum HostsPaletteOptions {
    static let editOptionID = "hosts.edit"
    static let openManagerOptionID = "hosts.openManager"

    static func optionID(for profile: HostProfile) -> String {
        "hosts.\(profile.id.uuidString)"
    }

    static func options(
        profiles: [HostProfile],
        systemHosts: String = "",
        host: PluginHostContext? = nil
    ) -> [PluginRowDescriptor] {
        var options: [PluginRowDescriptor] = profiles.map { profile in
            PluginRowDescriptor(
                id: optionID(for: profile),
                title: profile.name,
                subtitle: contentSummary(for: profile.content),
                symbol: "list.bullet.rectangle",
                actionLabel: L(host, .commandPaletteActionToggle),
                isChecked: profile.isActive,
                commit: .stayOpen
            )
        }
        options.append(PluginRowDescriptor(
            id: editOptionID,
            title: L(host, .hostsSystemTitle),
            subtitle: contentSummary(for: systemHosts),
            symbol: "cpu",
            actionLabel: L(host, .hostsActionEdit),
            commit: .closeThenAct
        ))
        options.append(PluginRowDescriptor(
            id: openManagerOptionID,
            title: L(host, .hostsManagerOpenHelp),
            symbol: "macwindow",
            actionLabel: L(host, .commandPaletteActionOpen),
            footerShortcut: "o",
            commit: .closeThenAct
        ))
        return options
    }

    private static let maxSummaryMappings = 5
    private static let maxSummaryUTF8Bytes = 180

    /// Show a compact preview of the leading host mappings rather than comment
    /// headers, keeping aliases and IPv6 intact. Scans lines lazily and stops
    /// once the mapping or byte cap is reached so multi-megabyte blocklists
    /// (e.g. 50k-line hosts profiles) never allocate megabyte palette subtitles.
    static func contentSummary(for content: String) -> String? {
        guard !content.isEmpty else { return nil }

        let separator = " · "
        let ellipsis = "…"
        let separatorBytes = separator.utf8.count
        let ellipsisBytes = ellipsis.utf8.count

        var result = ""
        var mappingCount = 0
        var truncated = false

        let utf8 = content.utf8
        var index = utf8.startIndex
        let end = utf8.endIndex

        while index < end {
            // Find the end of the current line (ASCII \n / \r).
            var lineEnd = index
            while lineEnd < end {
                let byte = utf8[lineEnd]
                if byte == 0x0A || byte == 0x0D { break }
                utf8.formIndex(after: &lineEnd)
            }

            let lineStart = index
            index = lineEnd
            if index < end {
                let newlineByte = utf8[index]
                utf8.formIndex(after: &index)
                if newlineByte == 0x0D, index < end, utf8[index] == 0x0A {
                    utf8.formIndex(after: &index)
                }
            }

            // Skip leading ASCII whitespace and immediately ignore comment or blank lines.
            var scan = lineStart
            while scan < lineEnd {
                let byte = utf8[scan]
                if byte == 0x20 || byte == 0x09 {
                    utf8.formIndex(after: &scan)
                } else {
                    break
                }
            }
            guard scan < lineEnd, utf8[scan] != 0x23 else { continue }

            // Stop at the first '#' comment delimiter on this line.
            var uncommentedEnd = scan
            while uncommentedEnd < lineEnd && utf8[uncommentedEnd] != 0x23 {
                utf8.formIndex(after: &uncommentedEnd)
            }
            let uncommented = content[scan..<uncommentedEnd]

            // Collect whitespace-separated tokens up to the summary byte cap so
            // even a single huge line cannot allocate an unbounded string.
            let lineBudget = maxSummaryUTF8Bytes + 1
            var mapping = ""
            var tokenIndex = uncommented.startIndex
            let tokenEnd = uncommented.endIndex
            while tokenIndex < tokenEnd {
                while tokenIndex < tokenEnd, uncommented[tokenIndex].isWhitespace {
                    uncommented.formIndex(after: &tokenIndex)
                }
                guard tokenIndex < tokenEnd else { break }
                let wordStart = tokenIndex
                while tokenIndex < tokenEnd, !uncommented[tokenIndex].isWhitespace {
                    uncommented.formIndex(after: &tokenIndex)
                }
                if !mapping.isEmpty {
                    mapping.append(" ")
                }
                let word = uncommented[wordStart..<tokenIndex]
                if mapping.utf8.count + word.utf8.count > lineBudget {
                    let remaining = max(0, lineBudget - mapping.utf8.count)
                    var cut = word.startIndex
                    var used = 0
                    while cut < word.endIndex {
                        let next = word.index(after: cut)
                        let charBytes = word[cut..<next].utf8.count
                        if used + charBytes > remaining { break }
                        used += charBytes
                        cut = next
                    }
                    mapping.append(contentsOf: word[..<cut])
                    // Ensure this line triggers truncation below.
                    if mapping.utf8.count <= maxSummaryUTF8Bytes {
                        mapping.append(" ")
                    }
                    break
                }
                mapping.append(contentsOf: word)
            }
            guard !mapping.isEmpty else { continue }

            if mappingCount >= maxSummaryMappings {
                truncated = true
                break
            }

            let addedBytes = (mappingCount > 0 ? separatorBytes : 0) + mapping.utf8.count
            if result.utf8.count + addedBytes > maxSummaryUTF8Bytes {
                if mappingCount == 0 {
                    let budget = maxSummaryUTF8Bytes - ellipsisBytes
                    var cut = mapping.startIndex
                    var used = 0
                    while cut < mapping.endIndex {
                        let next = mapping.index(after: cut)
                        let charBytes = mapping[cut..<next].utf8.count
                        if used + charBytes > budget { break }
                        used += charBytes
                        cut = next
                    }
                    result = String(mapping[..<cut]).trimmingCharacters(in: .whitespaces)
                }
                truncated = true
                break
            }

            if mappingCount > 0 {
                result.append(separator)
            }
            result.append(mapping)
            mappingCount += 1
        }

        guard !result.isEmpty else { return nil }
        if truncated {
            result.append(ellipsis)
        }
        return result
    }

    /// The profile behind a committed option id, or nil for non-profile ids.
    static func profile(for optionID: String, in profiles: [HostProfile]) -> HostProfile? {
        guard optionID.hasPrefix("hosts."),
              let id = UUID(uuidString: String(optionID.dropFirst("hosts.".count)))
        else { return nil }
        return profiles.first { $0.id == id }
    }
}
