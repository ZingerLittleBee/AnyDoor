import Darwin
import Foundation
import PluginInterface
import SwiftData
import XCTest
@testable import AnyDoor
@testable import HostsPlugin

final class CommandPaletteAndHostsPerformanceTests: XCTestCase {

    // MARK: - Test doubles

    @MainActor
    private final class CountingRevisionedRowSource: PluginRowSource {
        let id: String
        let sectionTitleKey: String
        let matchesSectionTitleAtRoot: Bool
        private var revision: UInt64 = 1
        var stubRows: [PluginRowDescriptor]
        private(set) var rowsCallCount = 0

        init(
            id: String,
            sectionTitleKey: String,
            matchesSectionTitleAtRoot: Bool = false,
            rows: [PluginRowDescriptor]
        ) {
            self.id = id
            self.sectionTitleKey = sectionTitleKey
            self.matchesSectionTitleAtRoot = matchesSectionTitleAtRoot
            self.stubRows = rows
        }

        var rowsRevision: UInt64? { revision }

        func bumpRevision() {
            revision &+= 1
        }

        func rows() -> [PluginRowDescriptor] {
            rowsCallCount += 1
            return stubRows
        }

        func performRow(id: String) async {}
    }

    @MainActor
    private final class CountingHostRowSourceWrapper: PluginRowSource {
        let wrapped: HostProfileRowSource
        private(set) var rowsCallCount = 0

        init(wrapped: HostProfileRowSource) {
            self.wrapped = wrapped
        }

        var id: String { wrapped.id }
        var sectionTitleKey: String { wrapped.sectionTitleKey }
        var matchesSectionTitleAtRoot: Bool { wrapped.matchesSectionTitleAtRoot }
        var loadState: PluginRowLoadState { wrapped.loadState }
        var rowsRevision: UInt64? { wrapped.rowsRevision }

        func reload() {
            wrapped.reload()
        }

        func rows() -> [PluginRowDescriptor] {
            rowsCallCount += 1
            return wrapped.rows()
        }

        func performRow(id: String) async {
            await wrapped.performRow(id: id)
        }
    }

    @MainActor
    private final class LegacyUnversionedRowSource: PluginRowSource {
        let id = "legacy.rows"
        let sectionTitleKey = "Legacy"
        var stubRows: [PluginRowDescriptor]

        init(rows: [PluginRowDescriptor]) {
            self.stubRows = rows
        }

        func rows() -> [PluginRowDescriptor] { stubRows }
        func performRow(id: String) async {}
    }

    // MARK: - Helpers

    private static func makeStevenBlackHostsContent(lineCount: Int) -> String {
        var lines: [String] = []
        lines.reserveCapacity(lineCount + 12)
        lines.append("# Title: StevenBlack/hosts")
        lines.append("# Unified hosts = (adware + malware)")
        lines.append("# Date: 2026-12-30")
        lines.append("")
        for i in 1...lineCount {
            lines.append("0.0.0.0 tracker-\(String(format: "%05d", i)).ads.example.com")
        }
        return lines.joined(separator: "\n")
    }

    private static func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    private static func logBench(_ message: String) {
        print("10WH_BENCH: \(message)")
        fflush(stdout)
    }

    // MARK: - 1. Huge-account Command Palette benchmark & rebuild-storm elimination

    @MainActor
    func testHugeAccountPaletteTypingAndArrowStormEliminated() throws {
        let blocklistContent = Self.makeStevenBlackHostsContent(lineCount: 50_000)
        let blocklist = HostProfile(
            name: "StevenBlack AdBlock",
            content: blocklistContent,
            isActive: true,
            displayOrder: 100
        )
        var profiles: [HostProfile] = [blocklist]
        for i in 1...9 {
            profiles.append(HostProfile(
                name: "Profile \(i)",
                content: "127.0.0.\(i + 1) svc\(i).local alias\(i).local",
                isActive: i % 2 == 0,
                displayOrder: Double((i + 1) * 100)
            ))
        }

        // Verify bounded subtitle and unmodified full profile content.
        let summaryStart = ContinuousClock.now
        let summary = try XCTUnwrap(HostsPaletteOptions.contentSummary(for: blocklist.content))
        let summaryMs = Self.elapsedMilliseconds(since: summaryStart)
        XCTAssertLessThanOrEqual(
            summary.utf8.count, 256,
            "50k-line hosts subtitle must stay bounded (got \(summary.utf8.count) bytes)"
        )
        XCTAssertTrue(summary.hasSuffix("…"))
        XCTAssertTrue(summary.contains("0.0.0.0 tracker-00001.ads.example.com"))
        XCTAssertEqual(
            blocklist.content.utf8.count, blocklistContent.utf8.count,
            "Full profile content must remain unmodified for editor and /etc/hosts writes"
        )

        let rawHostSource = HostProfileRowSource(
            profiles: { profiles },
            reload: {},
            setActive: { _, _ in }
        )
        let hostSource = CountingHostRowSourceWrapper(wrapped: rawHostSource)

        let mockLaunchdRows: [PluginRowDescriptor] = (0..<500).map { i in
            PluginRowDescriptor(
                id: "com.example.agent.\(i)",
                title: "Agent Service \(i)",
                subtitle: "com.example.agent.\(i) · User Agent",
                symbol: i % 3 == 0 ? "play.circle.fill" : "pause.circle",
                actionLabel: "Inspect",
                isChecked: i % 3 == 0,
                badge: i % 3 == 0 ? "Running" : "Idle",
                commit: .stayOpen
            )
        }
        let launchdSource = CountingRevisionedRowSource(
            id: "launchd.jobs",
            sectionTitleKey: "commandPalette.section.launchd",
            matchesSectionTitleAtRoot: false,
            rows: mockLaunchdRows
        )

        let hostRegistration = CommandPaletteExtensions.RowSourceRegistration(
            key: PluginRowSourceKey(pluginID: HostsNativePlugin.pluginID, localID: hostSource.id),
            sectionTitleKey: hostSource.sectionTitleKey,
            matchesSectionTitleAtRoot: hostSource.matchesSectionTitleAtRoot,
            source: hostSource
        )
        let launchdRegistration = CommandPaletteExtensions.RowSourceRegistration(
            key: PluginRowSourceKey(
                pluginID: NativePluginID(rawValue: "launchd"),
                localID: launchdSource.id
            ),
            sectionTitleKey: launchdSource.sectionTitleKey,
            matchesSectionTitleAtRoot: launchdSource.matchesSectionTitleAtRoot,
            source: launchdSource
        )

        let appEntries: [PanelEntry] = (0..<60).map { i in
            PanelEntry(
                id: "app:\(i)",
                source: .installedApp(bundleID: "com.example.app\(i)", path: "/Applications/App\(i).app"),
                displayOrder: Double(i),
                isVisible: true,
                hotkey: nil,
                title: "Application \(i)",
                subtitle: nil,
                symbol: "app",
                kind: .action,
                toggleState: nil,
                permission: .notRequired
            )
        }
        let state = CommandPaletteState(
            sections: [CommandPaletteSection(titleKey: .commandPaletteSectionApplications, entries: appEntries)],
            hyperFlags: 0,
            rowSources: [hostRegistration, launchdRegistration]
        )

        // 50 realistic typing keystrokes simulating incremental search + picker render queries.
        let keystrokes: [String] = [
            "s", "st", "ste", "stev", "steve", "steven", "stevenb", "stevenbl", "stevenbla", "stevenblac",
            "a", "ag", "age", "agen", "agent", "agent ", "agent s", "agent se", "agent ser", "agent serv",
            "p", "pr", "pro", "prof", "profi", "profil", "profile", "profile ", "profile 1", "profile 2",
            "h", "ho", "hos", "host", "hosts", "l", "la", "lau", "laun", "launch",
            "c", "co", "com", "com.", "com.e", "com.ex", "app", "appl", "appli", "agent"
        ]
        XCTAssertEqual(keystrokes.count, 50)

        let typingStart = ContinuousClock.now
        for typed in keystrokes {
            state.query = typed
            // Mirror picker body reading the snapshot once per keystroke.
            let snapshot = state.currentSnapshot()
            _ = snapshot.flatEntries.count
            _ = snapshot.flattenedItems.count
            _ = snapshot.isCurrencyContext
        }
        let typingMs = Self.elapsedMilliseconds(since: typingStart)

        XCTAssertEqual(
            hostSource.rowsCallCount, 1,
            "50 keystrokes with unchanged profiles must build HostProfile rows only once"
        )
        XCTAssertEqual(
            launchdSource.rowsCallCount, 1,
            "50 keystrokes with unchanged launchd rows must fetch rows only once"
        )

        // Confirm matched rows are non-empty on the last query ("agent") so arrows move across real rows.
        XCTAssertGreaterThan(state.flatEntries.count, 10)
        let hostRowsBeforeArrows = hostSource.rowsCallCount
        let launchdRowsBeforeArrows = launchdSource.rowsCallCount

        // 20 Up/Down arrow presses with full picker snapshot reads.
        let arrowStart = ContinuousClock.now
        for step in 0..<20 {
            if step < 10 {
                state.moveDown()
            } else {
                state.moveUp()
            }
            let snapshot = state.currentSnapshot()
            _ = snapshot.flatEntries.count
            _ = snapshot.flattenedItems.count
            _ = snapshot.isCurrencyContext
        }
        let arrowMs = Self.elapsedMilliseconds(since: arrowStart)

        XCTAssertEqual(
            hostSource.rowsCallCount, hostRowsBeforeArrows,
            "Cache-hit arrow presses must call HostProfileRowSource.rows() 0 times"
        )
        XCTAssertEqual(
            launchdSource.rowsCallCount, launchdRowsBeforeArrows,
            "Cache-hit arrow presses must call Launchd rows() 0 times"
        )

        // Verify mutations DO invalidate cache immediately.
        blocklist.name = "StevenBlack Updated"
        state.query = "Updated"
        XCTAssertTrue(state.flatEntries.contains { $0.title == "StevenBlack Updated" })
        XCTAssertEqual(hostSource.rowsCallCount, 2)

        launchdSource.stubRows.append(
            PluginRowDescriptor(id: "com.example.fresh", title: "Fresh Daemon", symbol: "star", commit: .stayOpen)
        )
        launchdSource.bumpRevision()
        state.query = "Fresh Daemon"
        XCTAssertTrue(state.flatEntries.contains { $0.title == "Fresh Daemon" })
        XCTAssertEqual(launchdSource.rowsCallCount, 2)

        Self.logBench(
            String(
                format: "palette_50k_hosts_500_plugins subtitle_bytes=%d summary_ms=%.3f typing_50_ms=%.3f arrows_20_ms=%.3f host_rows_calls=%d plugin_rows_calls=%d",
                summary.utf8.count,
                summaryMs,
                typingMs,
                arrowMs,
                hostRowsBeforeArrows,
                launchdRowsBeforeArrows
            )
        )
    }

    @MainActor
    func testLegacyUnversionedRowSourceRemainsCompatible() {
        let source = LegacyUnversionedRowSource(rows: [
            PluginRowDescriptor(id: "1", title: "Alpha", symbol: "star", commit: .stayOpen),
        ])
        let registration = CommandPaletteExtensions.RowSourceRegistration(
            key: PluginRowSourceKey(pluginID: NativePluginID(rawValue: "legacy"), localID: source.id),
            sectionTitleKey: source.sectionTitleKey,
            source: source
        )
        let state = CommandPaletteState(sections: [], hyperFlags: 0, rowSources: [registration])

        state.query = "Alpha"
        XCTAssertEqual(state.flatEntries.map(\.title), ["Alpha"])

        // Unversioned sources (rowsRevision == nil) still detect live mutations without notePluginRowsChanged.
        source.stubRows = [
            PluginRowDescriptor(id: "2", title: "Alpha Two", symbol: "star", commit: .stayOpen),
        ]
        XCTAssertEqual(state.flatEntries.map(\.title), ["Alpha Two"])
    }

    // MARK: - 2. HostsPaletteOptions.contentSummary edge cases

    @MainActor
    func testHostsPaletteOptionsContentSummaryEdgeCases() {
        XCTAssertNil(HostsPaletteOptions.contentSummary(for: ""))
        XCTAssertNil(HostsPaletteOptions.contentSummary(for: "# only comments\n   \n# another"))

        let small = """
        # Header
        127.0.0.1 localhost
        127.0.0.2   api.test   alias.test # inline
        ::1 ipv6.test
        """
        XCTAssertEqual(
            HostsPaletteOptions.contentSummary(for: small),
            "127.0.0.1 localhost · 127.0.0.2 api.test alias.test · ::1 ipv6.test"
        )

        // Single huge line with hundreds of aliases must truncate safely <= 256 UTF-8 bytes.
        let hugeSingleLine = "127.0.0.1 " + (0..<200).map { "host-\($0).example.com" }.joined(separator: " ")
        let singleSummary = HostsPaletteOptions.contentSummary(for: hugeSingleLine)
        XCTAssertNotNil(singleSummary)
        XCTAssertLessThanOrEqual(singleSummary?.utf8.count ?? Int.max, 256)
        XCTAssertTrue(singleSummary?.hasSuffix("…") == true)
    }

    // MARK: - 3. 50,000-line HostsFile benchmark & correctness

    func testHostsFileFiftyThousandLineBenchmarkAndCorrectness() throws {
        let blocklist = Self.makeStevenBlackHostsContent(lineCount: 50_000)
        let prefix = "127.0.0.1 localhost\n# System comment\n::1 localhost"
        let suffix = "# Trailing system entry\n10.0.0.1 internal.corp"
        let activeProfiles: [(name: String, content: String)] = [
            (name: "StevenBlack", content: blocklist),
            (name: "Work", content: "# Work comment\n192.168.1.10 work.internal"),
        ]

        let composeStart = ContinuousClock.now
        let composed = HostsFile.compose(
            parsed: HostsFile.Parsed(prefix: prefix, managed: nil, suffix: suffix),
            activeProfiles: activeProfiles
        )
        let composeMs = Self.elapsedMilliseconds(since: composeStart)

        let parseStart = ContinuousClock.now
        let parsed = HostsFile.parse(composed)
        let parseMs = Self.elapsedMilliseconds(since: parseStart)

        let managedStart = ContinuousClock.now
        let recovered = try HostsFile.managedProfiles(in: composed)
        let managedMs = Self.elapsedMilliseconds(since: managedStart)

        XCTAssertEqual(parsed.prefix, prefix + "\n")
        XCTAssertEqual(parsed.suffix, suffix + "\n")
        XCTAssertEqual(recovered.count, 2)
        XCTAssertEqual(recovered[0].name, "StevenBlack")
        XCTAssertEqual(recovered[0].content, blocklist)
        XCTAssertEqual(recovered[1].name, "Work")
        XCTAssertEqual(recovered[1].content, "# Work comment\n192.168.1.10 work.internal")

        // Round-trip idempotency on 50,000 lines.
        let recomposed = HostsFile.compose(parsed: parsed, activeProfiles: activeProfiles)
        XCTAssertEqual(composed, recomposed)

        // O(N) trimLeadingNewlines with 1,000 leading newlines before 2 MB payload.
        let leadingNewlinesPayload = String(repeating: "\n", count: 1_000) + blocklist
        let trimStart = ContinuousClock.now
        let trimmed = HostsFile.trimLeadingNewlines(leadingNewlinesPayload)
        let trimMs = Self.elapsedMilliseconds(since: trimStart)
        XCTAssertEqual(trimmed.utf8.count, blocklist.utf8.count)
        XCTAssertTrue(trimmed.hasPrefix("# Title: StevenBlack/hosts"))

        // Marker injection sanitization when markers appear inside profile content.
        let injected = "1.2.3.4 before\n\(HostsFile.beginMarker)\n\(HostsFile.endMarker)\n5.6.7.8 after"
        let sanitizedComposed = HostsFile.compose(
            parsed: HostsFile.Parsed(prefix: prefix, managed: nil, suffix: ""),
            activeProfiles: [(name: "Injected", content: injected)]
        )
        let sanitizedRecovered = try HostsFile.managedProfiles(in: sanitizedComposed)
        XCTAssertEqual(sanitizedRecovered.count, 1)
        XCTAssertEqual(sanitizedRecovered[0].content, "1.2.3.4 before\n5.6.7.8 after")

        // Ambiguous markers must always throw RecoveryError.ambiguousMarkers.
        let ambiguousSamples: [String] = [
            // Whitespace around marker lines
            "  \(HostsFile.beginMarker)  \n1.2.3.4 a\n\(HostsFile.endMarker)\n",
            "\(HostsFile.beginMarker)\n1.2.3.4 a\n\t\(HostsFile.endMarker)\t\n",
            // Duplicate managed blocks
            "\(HostsFile.beginMarker)\n1.2.3.4 a\n\(HostsFile.endMarker)\n\(HostsFile.beginMarker)\n5.6.7.8 b\n\(HostsFile.endMarker)\n",
            // Reversed markers
            "\(HostsFile.endMarker)\n1.2.3.4 a\n\(HostsFile.beginMarker)\n",
            // Missing end or begin
            "\(HostsFile.beginMarker)\n1.2.3.4 a\n",
            "\(HostsFile.endMarker)\n",
            // Empty named section
            "\(HostsFile.beginMarker)\n# --- Empty ---\n# --- Real ---\n1.2.3.4 a\n\(HostsFile.endMarker)\n",
            // Trailing empty named section
            "\(HostsFile.beginMarker)\n# --- TrailingEmpty ---\n\(HostsFile.endMarker)\n",
            // CRLF around markers
            "\(HostsFile.beginMarker)\r\n1.2.3.4 a\r\n\(HostsFile.endMarker)\r\n",
            // Unicode NBSP around marker
            "\u{00A0}\(HostsFile.beginMarker)\n1.2.3.4 a\n\(HostsFile.endMarker)\n",
        ]
        for (idx, sample) in ambiguousSamples.enumerated() {
            XCTAssertThrowsError(
                try HostsFile.managedProfiles(in: sample),
                "Ambiguous sample #\(idx) must throw RecoveryError.ambiguousMarkers"
            ) { error in
                guard case HostsFile.RecoveryError.ambiguousMarkers = error else {
                    return XCTFail("Expected ambiguousMarkers for sample #\(idx), got \(error)")
                }
            }
        }

        Self.logBench(
            String(
                format: "hostsfile_50k parse_ms=%.3f managed_profiles_ms=%.3f compose_ms=%.3f trim_1k_leading_nl_ms=%.3f",
                parseMs,
                managedMs,
                composeMs,
                trimMs
            )
        )
    }

    // MARK: - 4. HostsManager read reduction & fail-closed CAS

    @MainActor
    func testHostsManagerSingleReadApplyAndFailClosedCAS() async throws {
        let container = try ModelContainer(
            for: HostProfile.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, allowsSave: true)
        )
        let writer = MockHostsWriter()
        let liveContents = "127.0.0.1 localhost\n"
        let signatureVersion = 1
        var readCount = 0

        let backupDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HostsPerfBackup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: backupDir) }

        let manager = HostsManager(
            makeWriter: { writer },
            backup: HostsBackupStore(
                backupDirectory: backupDir,
                readLiveHosts: { liveContents }
            ),
            readLiveHosts: {
                readCount += 1
                return writer.lastWritten ?? liveContents
            },
            debounceInterval: .milliseconds(1),
            liveFileSignature: {
                let current = writer.lastWritten ?? liveContents
                return HostsManager.LiveFileSignature(
                    mtimeSec: signatureVersion + writer.writeCount,
                    mtimeNsec: 0,
                    size: Int64(current.utf8.count),
                    inode: 42
                )
            }
        )
        manager.bootstrap(modelContainer: container)

        let blocklist = Self.makeStevenBlackHostsContent(lineCount: 10_000)
        manager.createProfile(name: "BigList", content: blocklist)
        let profile = try XCTUnwrap(manager.profiles.first)

        // Reset counter right before toggling activation.
        readCount = 0
        await manager.setActive(profile, true)
        XCTAssertNil(manager.lastError)
        XCTAssertEqual(writer.writeCount, 1)
        XCTAssertEqual(
            readCount, 1,
            "Single activation toggle with liveFileSignature should read /etc/hosts once (not 3-4 times)"
        )
        XCTAssertTrue(profile.isActive)

        // Simulate an external modification to /etc/hosts — CAS must fail closed!
        let externalContent = "127.0.0.1 localhost\n198.51.100.77 external.example\n"
        let casWriter = MockHostsWriter()
        var casLive = "127.0.0.1 localhost\n"
        let casContainer = try ModelContainer(
            for: HostProfile.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, allowsSave: true)
        )
        let casManager = HostsManager(
            writer: casWriter,
            backup: HostsBackupStore(
                backupDirectory: FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString),
                readLiveHosts: { casLive }
            ),
            readLiveHosts: { casLive },
            debounceInterval: .milliseconds(1)
        )
        casManager.bootstrap(modelContainer: casContainer)
        casManager.createProfile(name: "Local", content: "10.0.0.5 local.test")
        let local = try XCTUnwrap(casManager.profiles.first)

        casLive = externalContent
        await casManager.setActive(local, true)
        XCTAssertEqual(casWriter.writeCount, 0, "External change must fail closed without writing")
        XCTAssertFalse(local.isActive)
        XCTAssertNotNil(casManager.lastError)
        XCTAssertEqual(casManager.systemHosts, externalContent)
    }

    // MARK: - 5. TimeZoneConversion & QuicklinkInlineArgumentResolver benchmarks

    func testTimeZoneConversionAndQuicklinkResolverCorrectnessAndBenchmark() throws {
        let utc = TimeZone(identifier: "UTC")!
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 6
        comps.day = 14
        comps.hour = 12
        comps.minute = 0
        comps.second = 0
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        let now = try XCTUnwrap(cal.date(from: comps))

        // Correctness checks across all time forms + guards.
        XCTAssertTrue(TimeZoneConversion.detect("3pm tokyo", now: now, localZone: utc).first?.display.hasPrefix("12:00 AM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("3:30 pm tokyo", now: now, localZone: utc).first?.display.hasPrefix("12:30 AM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("15:00 utc to new york", now: now, localZone: utc).first?.display.hasPrefix("11:00 AM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("noon utc to new york", now: now, localZone: utc).first?.display.hasPrefix("8:00 AM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("midnight tokyo to utc", now: now, localZone: utc).first?.display.hasPrefix("3:00 PM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("tokyo time", now: now, localZone: utc).first?.display.hasPrefix("9:00 PM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("9am london = tokyo", now: now, localZone: utc).first?.display.hasPrefix("5:00 PM") == true)
        XCTAssertTrue(TimeZoneConversion.detect("safari", now: now, localZone: utc).isEmpty)
        XCTAssertTrue(TimeZoneConversion.detect("tokyo", now: now, localZone: utc).isEmpty)
        XCTAssertTrue(TimeZoneConversion.detect("la to ny", now: now, localZone: utc).isEmpty)
        XCTAssertTrue(TimeZoneConversion.detect("25:00 utc", now: now, localZone: utc).isEmpty)

        // Benchmark 10,000 non-matching queries + 1,000 matching queries.
        let nonMatching = ["safari", "github", "hosts", "xcode", "settings", "clipboard", "terminal", "notes", "mail", "tokyo"]
        let tzMissStart = ContinuousClock.now
        var missCount = 0
        for i in 0..<10_000 {
            if TimeZoneConversion.detect(nonMatching[i % nonMatching.count], now: now, localZone: utc).isEmpty {
                missCount += 1
            }
        }
        let tzMissMs = Self.elapsedMilliseconds(since: tzMissStart)
        XCTAssertEqual(missCount, 10_000)

        let matching = ["3pm tokyo", "15:00 utc to new york", "9am london to tokyo", "noon utc to new york", "tokyo time"]
        let tzHitStart = ContinuousClock.now
        var hitCount = 0
        for i in 0..<1_000 {
            if !TimeZoneConversion.detect(matching[i % matching.count], now: now, localZone: utc).isEmpty {
                hitCount += 1
            }
        }
        let tzHitMs = Self.elapsedMilliseconds(since: tzHitStart)
        XCTAssertEqual(hitCount, 1_000)

        // QuicklinkInlineArgumentResolver correctness + fast-exit benchmark over 200 candidates.
        let candidates: [QuicklinkTemplateCandidate] = (0..<200).map { i in
            QuicklinkTemplateCandidate(
                id: UUID(),
                title: i == 0 ? "GitHub Search" : "Template Tool \(i)",
                keyword: i == 0 ? "gh" : "kw\(i)",
                link: "https://example.com/search?q={query}"
            )
        }
        XCTAssertNil(QuicklinkInlineArgumentResolver.resolve(query: "gh", candidates: candidates))
        XCTAssertNil(QuicklinkInlineArgumentResolver.resolve(query: "gh   ", candidates: candidates))
        let kwMatch = try XCTUnwrap(QuicklinkInlineArgumentResolver.resolve(query: "GH AnyDoor", candidates: candidates))
        XCTAssertEqual(kwMatch.title, "GitHub Search")
        XCTAssertEqual(kwMatch.argument, "AnyDoor")
        XCTAssertEqual(kwMatch.substitutedLink, "https://example.com/search?q=AnyDoor")

        let titleMatch = try XCTUnwrap(QuicklinkInlineArgumentResolver.resolve(query: "GitHub Search Swift 6", candidates: candidates))
        XCTAssertEqual(titleMatch.title, "GitHub Search")
        XCTAssertEqual(titleMatch.argument, "Swift 6")

        let qlFastStart = ContinuousClock.now
        var qlMisses = 0
        for i in 0..<10_000 {
            if QuicklinkInlineArgumentResolver.resolve(query: nonMatching[i % nonMatching.count], candidates: candidates) == nil {
                qlMisses += 1
            }
        }
        let qlFastMs = Self.elapsedMilliseconds(since: qlFastStart)
        XCTAssertEqual(qlMisses, 10_000)

        Self.logBench(
            String(
                format: "tz_10k_miss_ms=%.3f tz_1k_hit_ms=%.3f quicklink_10k_singleword_200cand_ms=%.3f",
                tzMissMs,
                tzHitMs,
                qlFastMs
            )
        )
    }
}
