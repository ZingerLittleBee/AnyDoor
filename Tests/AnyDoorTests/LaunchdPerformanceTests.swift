import Darwin
import Foundation
import os
import PluginInterface
import SwiftData
import XCTest
@testable import AnyDoor
@testable import LaunchdPlugin

private final class RecordingLaunchdRunner: LaunchdSubprocessRunning {
    struct Invocation: Sendable, Equatable {
        let executablePath: String
        let arguments: [String]
    }

    private struct State {
        var invocations: [Invocation] = []
        var launchctlListStdout: String = ""
        var launchctlPrintSystemStdout: String = ""
        var launchctlPrintDetailStdout: String = "state = running\nruns = 3\n"
        var unifiedLogsStdout: String = "2026-12-30 12:00:00.000 Df test[123:456] [com.test:default] unified log entry\n"
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setLaunchctlListStdout(_ output: String) {
        state.withLock { $0.launchctlListStdout = output }
    }

    func setUnifiedLogsStdout(_ output: String) {
        state.withLock { $0.unifiedLogsStdout = output }
    }

    var invocations: [Invocation] {
        state.withLock { $0.invocations }
    }

    func resetInvocations() {
        state.withLock { $0.invocations.removeAll() }
    }

    func run(
        _ executableURL: URL,
        arguments: [String],
        timeout: Duration?
    ) async throws -> LaunchdSubprocessResult {
        _ = timeout
        let path = executableURL.path
        let response: String = state.withLock { s in
            s.invocations.append(Invocation(executablePath: path, arguments: arguments))
            if path == "/usr/bin/log" {
                return s.unifiedLogsStdout
            }
            if path == "/bin/launchctl" {
                if arguments == ["list"] {
                    return s.launchctlListStdout
                }
                if arguments == ["print", "system"] {
                    return s.launchctlPrintSystemStdout
                }
                if arguments.first == "print" {
                    return s.launchctlPrintDetailStdout
                }
            }
            return ""
        }
        return LaunchdSubprocessResult(stdout: response, stderr: "", exitCode: 0, timedOut: false)
    }
}

final class LaunchdPerformanceTests: XCTestCase {

    // MARK: - Helpers

    @MainActor
    private func makeHostContext() throws -> PluginHostContext {
        let container = try ModelContainer(
            for: Schema(NativePluginCatalog.modelSchemaTypes),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
        return PluginHostContext(services: CorePluginHost(modelContainer: container))
    }

    @MainActor
    private func makeIsolatedPinStore() -> LaunchdPinStore {
        let suiteName = "dev.bybee.AnyDoor.launchdPerf.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return LaunchdPinStore(defaults: defaults)
    }

    private func makeValidPlistXML(
        label: String,
        executable: String = "/bin/echo",
        args: [String] = ["hello"],
        interval: Int? = nil,
        keepAlive: Bool = false,
        stdoutPath: String? = nil
    ) -> String {
        var lines: [String] = [
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">",
            "<plist version=\"1.0\">",
            "<dict>",
            "    <key>Label</key>",
            "    <string>\(label)</string>",
            "    <key>ProgramArguments</key>",
            "    <array>",
            "        <string>\(executable)</string>",
        ]
        for arg in args {
            lines.append("        <string>\(arg)</string>")
        }
        lines.append("    </array>")
        if keepAlive {
            lines.append("    <key>KeepAlive</key>")
            lines.append("    <true/>")
        }
        if let interval {
            lines.append("    <key>StartInterval</key>")
            lines.append("    <integer>\(interval)</integer>")
        }
        if let stdoutPath {
            lines.append("    <key>StandardOutPath</key>")
            lines.append("    <string>\(stdoutPath)</string>")
        }
        lines.append("</dict>")
        lines.append("</plist>")
        return lines.joined(separator: "\n") + "\n"
    }

    private func writePlist(_ xml: String, to url: URL) throws {
        try Data(xml.utf8).write(to: url, options: .atomic)
    }

    private func makeTempRoot(name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("anydoor-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now - start
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1_000_000_000_000_000.0
    }

    private func makeSyntheticJobs(count: Int) -> [LaunchdJob] {
        let domains: [LaunchdDomain] = [.userAgent, .globalAgent, .systemDaemon, .appleSystem]
        let statuses: [LaunchdJobStatus] = [.running, .scheduled, .idle, .error, .disabled, .unloaded]
        let vendors = ["Homebrew", "Docker", "Google", "Tailscale", "Apple", "Local"]

        var result: [LaunchdJob] = []
        result.reserveCapacity(count)
        for idx in 0..<count {
            let domain = idx < Int(Double(count) * 0.65)
                ? LaunchdDomain.appleSystem
                : domains[idx % 3]
            let status = statuses[idx % statuses.count]
            let vendor = domain == .appleSystem ? "Apple" : vendors[idx % vendors.count]
            let label = domain == .appleSystem
                ? String(format: "com.apple.system.service.%04d", idx)
                : String(format: "com.dev.worker.service-%04d", idx)
            let diagnostics: [LaunchdDiagnostic] = (!domain.isReadOnly && status == .error)
                ? [LaunchdDiagnostic(
                    id: "\(label):EXIT_127",
                    code: .exit127MissingBinary,
                    severity: .error,
                    titleKey: "launchd.diag.exit127",
                    detail: "Missing binary",
                    cliFix: nil,
                    fix: .none
                )]
                : []
            result.append(
                LaunchdJob(
                    id: "\(domain.rawValue):/tmp/\(label).plist",
                    label: label,
                    displayName: "Service \(String(format: "%04d", idx))",
                    vendor: vendor,
                    domain: domain,
                    domainTarget: domain == .systemDaemon ? "system" : "gui/501",
                    plistPath: "/tmp/\(label).plist",
                    status: status,
                    loaded: status == .running || status == .scheduled || status == .idle || status == .error,
                    enabled: status != .disabled,
                    pid: status == .running ? Int32(1000 + idx) : nil,
                    lastExitCode: status == .error ? 127 : 0,
                    nextRunAt: status == .scheduled ? Date().addingTimeInterval(300) : nil,
                    fileOwner: "root:wheel",
                    filePermissions: "0644",
                    fileMode: 0o644,
                    fileOwnerUID: 0,
                    fileGroupGID: 0,
                    programArguments: ["/usr/local/bin/worker-\(idx)", "--serve"],
                    workingDirectory: "/tmp",
                    runAtLoad: true,
                    keepAlive: status == .running,
                    throttleInterval: 10,
                    scheduleKind: status == .scheduled ? .interval : .keepAlive,
                    calendarIntervals: [],
                    intervalSeconds: status == .scheduled ? 300 : nil,
                    watchPaths: [],
                    environmentVariables: [:],
                    stdoutPath: nil,
                    stderrPath: nil,
                    plistParseError: nil,
                    diagnostics: diagnostics
                )
            )
        }
        return result
    }

    // MARK: - 1. 500-Plist Directory Scan Benchmark + Cache Invalidation

    func testDiscovery500PlistScanBenchmarkAndCacheInvalidation() async throws {
        let root = try makeTempRoot(name: "launchd-500")
        defer { try? FileManager.default.removeItem(at: root) }

        let sipDir = root.appendingPathComponent("SystemLaunchDaemons", isDirectory: true)
        let userDir = root.appendingPathComponent("UserLaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: sipDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let sipCount = 420
        let writableCount = 80
        for i in 0..<sipCount {
            let label = String(format: "com.apple.sip.daemon.%03d", i)
            let xml = makeValidPlistXML(
                label: label,
                executable: "/System/Library/CoreServices/nonexistent-\(i)",
                keepAlive: i % 5 == 0
            )
            try writePlist(xml, to: sipDir.appendingPathComponent("\(label).plist"))
        }
        for i in 0..<writableCount {
            let label = String(format: "com.example.user.agent.%03d", i)
            let xml = makeValidPlistXML(
                label: label,
                executable: "/bin/echo",
                args: ["arg-\(i)"],
                interval: i % 3 == 0 ? 600 : nil
            )
            try writePlist(xml, to: userDir.appendingPathComponent("\(label).plist"))
        }

        let runner = RecordingLaunchdRunner()
        let service = LaunchdDiscoveryService(
            runner: runner,
            directories: [
                .init(path: userDir.path, domain: .userAgent, domainTarget: "gui/501", isImmutableSessionCache: false),
                .init(path: sipDir.path, domain: .appleSystem, domainTarget: "system", isImmutableSessionCache: true),
            ]
        )

        // Cold scan: parses all 500 plists from disk.
        let coldStart = ContinuousClock.now
        let coldJobs = await service.discoverAll()
        let coldMs = elapsedMilliseconds(since: coldStart)
        let coldStats = await service.lastScanStats

        XCTAssertEqual(coldJobs.count, sipCount + writableCount)
        XCTAssertEqual(coldStats.totalPlists, 500)
        XCTAssertEqual(coldStats.parsedFromDisk, 500)
        XCTAssertEqual(coldStats.immutableCacheHits, 0)
        XCTAssertEqual(coldStats.writableCacheHits, 0)

        // Warm scans: 0 plists re-parsed; SIP served from session cache, writable served from stat cache.
        let warmIterations = 5
        let warmStart = ContinuousClock.now
        var warmJobs: [LaunchdJob] = []
        for _ in 0..<warmIterations {
            warmJobs = await service.discoverAll()
        }
        let warmMs = elapsedMilliseconds(since: warmStart) / Double(warmIterations)
        let warmStats = await service.lastScanStats

        XCTAssertEqual(warmJobs.count, 500)
        XCTAssertEqual(warmStats.parsedFromDisk, 0)
        XCTAssertEqual(warmStats.immutableCacheHits, sipCount)
        XCTAssertEqual(warmStats.writableCacheHits, writableCount)

        let speedup = coldMs / max(warmMs, 0.001)
        print(String(
            format: "10WH_BENCH: discovery_500_plists cold_ms=%.3f warm_ms=%.3f speedup=%.1fx (sip_hits=%d writable_hits=%d)",
            coldMs, warmMs, speedup, warmStats.immutableCacheHits, warmStats.writableCacheHits
        ))

        // Invalidation 1: edit 1 writable plist -> busts only that entry.
        let editedURL = userDir.appendingPathComponent("com.example.user.agent.000.plist")
        try writePlist(
            makeValidPlistXML(
                label: "com.example.user.agent.000",
                executable: "/bin/ls",
                args: ["-la", "/tmp"]
            ),
            to: editedURL
        )
        let afterEditJobs = await service.discoverAll()
        let afterEditStats = await service.lastScanStats
        XCTAssertEqual(afterEditStats.parsedFromDisk, 1)
        XCTAssertEqual(afterEditStats.writableCacheHits, writableCount - 1)
        XCTAssertEqual(afterEditStats.immutableCacheHits, sipCount)
        let editedJob = try XCTUnwrap(afterEditJobs.first(where: { $0.label == "com.example.user.agent.000" }))
        XCTAssertEqual(editedJob.programArguments, ["/bin/ls", "-la", "/tmp"])

        // Invalidation 2: chmod 1 writable plist -> busts cache even without content change.
        let chmodURL = userDir.appendingPathComponent("com.example.user.agent.001.plist")
        XCTAssertEqual(Darwin.chmod(chmodURL.path, 0o600), 0)
        let afterChmodJobs = await service.discoverAll()
        let afterChmodStats = await service.lastScanStats
        XCTAssertEqual(afterChmodStats.parsedFromDisk, 1)
        XCTAssertEqual(afterChmodStats.writableCacheHits, writableCount - 1)
        let chmodJob = try XCTUnwrap(afterChmodJobs.first(where: { $0.label == "com.example.user.agent.001" }))
        XCTAssertEqual(chmodJob.filePermissions, "0600")

        // Invalidation 3: add 1 new writable plist -> parses only the new file.
        let addedURL = userDir.appendingPathComponent("com.example.user.agent.new.plist")
        try writePlist(makeValidPlistXML(label: "com.example.user.agent.new"), to: addedURL)
        let afterAddJobs = await service.discoverAll()
        let afterAddStats = await service.lastScanStats
        XCTAssertEqual(afterAddJobs.count, 501)
        XCTAssertEqual(afterAddStats.parsedFromDisk, 1)
        XCTAssertEqual(afterAddStats.writableCacheHits, writableCount)
        XCTAssertTrue(afterAddJobs.contains(where: { $0.label == "com.example.user.agent.new" }))

        // Invalidation 4: delete the added plist -> 0 parses, count returns to 500.
        try FileManager.default.removeItem(at: addedURL)
        let afterDeleteJobs = await service.discoverAll()
        let afterDeleteStats = await service.lastScanStats
        XCTAssertEqual(afterDeleteJobs.count, 500)
        XCTAssertEqual(afterDeleteStats.parsedFromDisk, 0)
        XCTAssertEqual(afterDeleteStats.writableCacheHits, writableCount)
        XCTAssertFalse(afterDeleteJobs.contains(where: { $0.label == "com.example.user.agent.new" }))
    }

    // MARK: - 2. Live XML Lint Benchmark + Error Reporting

    func testValidateXMLBenchmarkAndMalformedErrorReporting() async throws {
        let validXML = makeValidPlistXML(
            label: "com.example.live.editor",
            executable: "/usr/bin/env",
            args: ["python3", "-m", "http.server", "8080"],
            interval: 60,
            keepAlive: true
        )
        let malformedUnclosedXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.example.broken
        </dict>
        </plist>
        """
        let missingLabelXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <dict>
            <key>RunAtLoad</key>
            <true/>
        </dict>
        </plist>
        """
        let arrayRootXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
        <array><string>not-a-dict</string></array>
        </plist>
        """
        let openStepNonXML = "{ Label = \"com.example.openstep\"; }"

        // Verify zero subprocesses are spawned by validateXML.
        let recordingRunner = RecordingLaunchdRunner()

        let emptyResult = await LaunchdPlistCodec.validateXML("   \n\t ", runner: recordingRunner)
        XCTAssertFalse(emptyResult.isValid)
        XCTAssertEqual(emptyResult.errors, ["Plist XML is empty."])

        let validResult = await LaunchdPlistCodec.validateXML(validXML, runner: recordingRunner)
        XCTAssertTrue(validResult.isValid)
        XCTAssertTrue(validResult.errors.isEmpty)

        let malformedResult = await LaunchdPlistCodec.validateXML(malformedUnclosedXML, runner: recordingRunner)
        XCTAssertFalse(malformedResult.isValid)
        XCTAssertFalse(malformedResult.errors.isEmpty)
        XCTAssertFalse(malformedResult.errors[0].isEmpty)

        let missingLabelResult = await LaunchdPlistCodec.validateXML(missingLabelXML, runner: recordingRunner)
        XCTAssertFalse(missingLabelResult.isValid)
        XCTAssertEqual(missingLabelResult.errors, ["Missing required key: Label"])

        let arrayRootResult = await LaunchdPlistCodec.validateXML(arrayRootXML, runner: recordingRunner)
        XCTAssertFalse(arrayRootResult.isValid)
        XCTAssertEqual(arrayRootResult.errors, ["Root plist element must be a dictionary."])

        let openStepResult = await LaunchdPlistCodec.validateXML(openStepNonXML, runner: recordingRunner)
        XCTAssertFalse(openStepResult.isValid)
        XCTAssertEqual(openStepResult.errors, ["Property list must be in XML format."])

        XCTAssertTrue(
            recordingRunner.invocations.isEmpty,
            "validateXML must validate in-process without spawning /usr/bin/plutil"
        )

        // Benchmark: 50 iterations (alternating valid & malformed XML).
        let iterations = 50
        let inProcessStart = ContinuousClock.now
        for i in 0..<iterations {
            let sample = (i % 2 == 0) ? validXML : malformedUnclosedXML
            let result = await LaunchdPlistCodec.validateXML(sample, runner: recordingRunner)
            XCTAssertEqual(result.isValid, i % 2 == 0)
        }
        let inProcessMs = elapsedMilliseconds(since: inProcessStart)

        // Compare against real /usr/bin/plutil -lint baseline (10 runs scaled to 50) for CI benchmark reporting.
        let baselineIters = 10
        let realRunner = LaunchdProcessRunner()
        let plutilStart = ContinuousClock.now
        for i in 0..<baselineIters {
            let sample = (i % 2 == 0) ? validXML : malformedUnclosedXML
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("anydoor-bench-plutil-\(UUID().uuidString).plist")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Data(sample.utf8).write(to: tmp, options: .atomic)
            _ = try await realRunner.run(
                URL(fileURLWithPath: "/usr/bin/plutil"),
                arguments: ["-lint", tmp.path],
                timeout: .seconds(5)
            )
        }
        let plutilScaled50Ms = elapsedMilliseconds(since: plutilStart) * Double(iterations) / Double(baselineIters)
        let speedup = plutilScaled50Ms / max(inProcessMs, 0.001)

        print(String(
            format: "10WH_BENCH: xml_lint_50_iters in_process_ms=%.3f plutil_50_equiv_ms=%.3f speedup=%.1fx",
            inProcessMs, plutilScaled50Ms, speedup
        ))
    }

    // MARK: - 3. filteredJobs & browseListItems Memoization Benchmark (700 jobs x 100 reads)

    @MainActor
    func testFilteredJobsMemoizationBenchmark700Jobs100Reads() throws {
        let host = try makeHostContext()
        let pinStore = makeIsolatedPinStore()
        let store = LaunchdStore(hostContext: host, pinStore: pinStore)
        let syntheticJobs = makeSyntheticJobs(count: 700)
        store.setJobsForTesting(syntheticJobs)

        // Warm once with a non-trivial query, then measure 100 repeated reads (simulating SwiftUI renders + arrow keys).
        store.searchQuery = "service"
        let baselineCount = store.filteredJobs.count
        XCTAssertEqual(baselineCount, 700)

        // Reset via a fresh query to isolate exactly 1 compute + 99 cache hits.
        store.searchQuery = "worker"
        let initialFilterComputes = store.filterComputeCount
        let initialBrowseComputes = store.browseComputeCount

        let cachedStart = ContinuousClock.now
        var checksum = 0
        for _ in 0..<100 {
            checksum += store.filteredJobs.count
            checksum += store.browseListItems.count
            checksum += store.orderedVisibleJobs.count
        }
        let cachedMs = elapsedMilliseconds(since: cachedStart)

        XCTAssertGreaterThan(checksum, 0)
        XCTAssertEqual(store.filterComputeCount, initialFilterComputes, "100 repeated reads must hit filter cache")
        XCTAssertEqual(store.browseComputeCount, initialBrowseComputes, "100 repeated reads must hit browse cache")

        // Measure 100 uncached recomputes by changing query each iteration (invalidates cache every time).
        let uncachedStart = ContinuousClock.now
        for i in 0..<100 {
            store.searchQuery = (i % 2 == 0) ? "service" : "worker"
            checksum += store.filteredJobs.count
            checksum += store.browseListItems.count
        }
        let uncachedMs = elapsedMilliseconds(since: uncachedStart)
        let speedup = uncachedMs / max(cachedMs, 0.001)

        XCTAssertEqual(store.filterComputeCount, initialFilterComputes + 100)
        XCTAssertEqual(store.browseComputeCount, initialBrowseComputes + 100)

        print(String(
            format: "10WH_BENCH: filtered_jobs_700x100 cached_ms=%.3f uncached_100x_ms=%.3f speedup=%.1fx",
            cachedMs, uncachedMs, speedup
        ))

        // Verify cache invalidation on chip change, pin toggle, and jobs replacement.
        store.searchQuery = ""
        store.activeChip = .broken
        let brokenVisible = store.filteredJobs
        XCTAssertTrue(brokenVisible.allSatisfy { !$0.domain.isReadOnly && $0.status == .error })
        XCTAssertFalse(brokenVisible.isEmpty)

        store.activeChip = .all
        store.searchQuery = "@pinned"
        XCTAssertTrue(store.filteredJobs.isEmpty)
        pinStore.pin(syntheticJobs[0].label)
        XCTAssertEqual(store.filteredJobs.map(\.label), [syntheticJobs[0].label])

        store.searchQuery = ""
        store.setJobsForTesting(Array(syntheticJobs.prefix(10)))
        XCTAssertEqual(store.filteredJobs.count, 10)
        XCTAssertEqual(store.orderedVisibleJobs.count, 10)
    }

    // MARK: - 4. Cold Launch, Hidden Page Guard, and Lazy Unified Log Fetch

    @MainActor
    func testColdLaunchZeroSubprocessesAndLazyUnifiedLogsOnLogsTabOnly() async throws {
        let root = try makeTempRoot(name: "launchd-lifecycle")
        defer { try? FileManager.default.removeItem(at: root) }

        let userDir = root.appendingPathComponent("UserLaunchAgents", isDirectory: true)
        try FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)

        let job1Path = userDir.appendingPathComponent("com.example.alpha.plist")
        let job2Path = userDir.appendingPathComponent("com.example.beta.plist")
        try writePlist(makeValidPlistXML(label: "com.example.alpha"), to: job1Path)
        try writePlist(makeValidPlistXML(label: "com.example.beta"), to: job2Path)

        let runner = RecordingLaunchdRunner()
        runner.setLaunchctlListStdout("1234\t0\tcom.example.alpha\n-\t0\tcom.example.beta\n")
        let discoveryService = LaunchdDiscoveryService(
            runner: runner,
            directories: [
                .init(path: userDir.path, domain: .userAgent, domainTarget: "gui/501", isImmutableSessionCache: false),
            ]
        )

        let host = try makeHostContext()
        let pinStore = makeIsolatedPinStore()
        let store = LaunchdStore(
            hostContext: host,
            pinStore: pinStore,
            discoveryService: discoveryService
        )
        let plugin = LaunchdNativePlugin(hostContext: host, store: store)

        // 1) Cold-launch activate() must spawn ZERO subprocesses and read ZERO plists.
        plugin.activate()
        try? await Task.sleep(for: .milliseconds(80))
        XCTAssertTrue(
            runner.invocations.isEmpty,
            "Cold-launch activate() must not spawn launchctl or log subprocesses; got: \(runner.invocations)"
        )
        XCTAssertFalse(store.hasLoadedOnce)

        // 2) Menu-bar panelRowBadge triggers lazy discovery, still ZERO detail/log spawns while hidden.
        _ = plugin.panelRowBadge(for: .launchdManager)
        await waitUntil("lazy discovery triggered by panelRowBadge") {
            store.hasLoadedOnce
        }
        try? await Task.sleep(for: .milliseconds(100))

        let hiddenInvocations = runner.invocations
        XCTAssertFalse(hiddenInvocations.isEmpty)
        XCTAssertFalse(
            hiddenInvocations.contains { $0.executablePath == "/usr/bin/log" },
            "Hidden page must never invoke /usr/bin/log show"
        )
        XCTAssertFalse(
            hiddenInvocations.contains {
                $0.executablePath == "/bin/launchctl"
                    && $0.arguments.first == "print"
                    && $0.arguments != ["print", "system"]
            },
            "Hidden page must never invoke launchctl print <service>"
        )

        // 3) Open Launchd palette page (browse mode) -> detail loads WITHOUT /usr/bin/log show.
        runner.resetInvocations()
        let page = try XCTUnwrap(plugin.palettePage(for: .launchdManager, route: nil))
        await page.onAppear?()
        await waitUntil("detail snapshot loaded for selected job in browse mode") {
            store.detailSnapshot != nil && !store.isLoadingDetail
        }
        XCTAssertFalse(
            runner.invocations.contains { $0.executablePath == "/usr/bin/log" },
            "Browsing jobs must not spawn /usr/bin/log show"
        )

        // 4) Switch to another job while browsing & open Plist XML + Env tabs -> still ZERO /usr/bin/log show.
        let secondJob = try XCTUnwrap(store.jobs.first(where: { $0.id != store.selectedJobID }))
        store.selectJob(secondJob, immediate: true)
        await waitUntil("detail loaded for second job") {
            store.detailSnapshot?.label == secondJob.label && !store.isLoadingDetail
        }
        store.openDetail(tab: .plistXML)
        store.switchDetailTab(.envAndDiagnostics)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(
            runner.invocations.contains { $0.executablePath == "/usr/bin/log" },
            "General, Plist XML, and Env tabs must never spawn /usr/bin/log show"
        )

        // 5) Select the Logs tab -> unified logs load lazily ONCE and populate logEntries.
        store.switchDetailTab(.logs)
        await waitUntil("unified logs loaded lazily on Logs tab") {
            !store.logEntries.isEmpty
        }
        let logSpawnsAfterFirstVisit = runner.invocations.filter { $0.executablePath == "/usr/bin/log" }.count
        XCTAssertEqual(logSpawnsAfterFirstVisit, 1)
        XCTAssertTrue(store.logEntries.contains { $0.text.contains("unified log entry") })

        // Switching away and back to Logs for the same job must NOT spawn /usr/bin/log again.
        store.switchDetailTab(.plistXML)
        store.switchDetailTab(.logs)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(
            runner.invocations.filter { $0.executablePath == "/usr/bin/log" }.count,
            1
        )

        // 6) Page disappears -> background refresh must not spawn detail or log subprocesses.
        page.onDisappear?()
        runner.resetInvocations()
        await store.refresh(force: true)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(runner.invocations.contains { $0.executablePath == "/usr/bin/log" })
        XCTAssertFalse(
            runner.invocations.contains {
                $0.executablePath == "/bin/launchctl"
                    && $0.arguments.first == "print"
                    && $0.arguments != ["print", "system"]
            }
        )

        try await plugin.deactivate()
    }

    // MARK: - 5. Bad Conditions: 650-Plist Tree & Diagnostics SIP Guard

    func testBadConditionsHuge650PlistTreeAndSIPDiagnosticsGuard() async throws {
        let root = try makeTempRoot(name: "launchd-650-bad")
        defer { try? FileManager.default.removeItem(at: root) }

        let sipDir = root.appendingPathComponent("SIP", isDirectory: true)
        let writableDir = root.appendingPathComponent("Writable", isDirectory: true)
        try FileManager.default.createDirectory(at: sipDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: writableDir, withIntermediateDirectories: true)

        for i in 0..<500 {
            let label = String(format: "com.apple.huge.%03d", i)
            let xml = makeValidPlistXML(
                label: label,
                executable: "/System/Library/Nonexistent/tool-\(i)"
            )
            try writePlist(xml, to: sipDir.appendingPathComponent("\(label).plist"))
        }
        for i in 0..<149 {
            let label = String(format: "com.user.huge.%03d", i)
            let xml = makeValidPlistXML(label: label, executable: "/bin/echo")
            try writePlist(xml, to: writableDir.appendingPathComponent("\(label).plist"))
        }
        // Include 1 corrupted plist in the 650-plist tree.
        let corruptURL = writableDir.appendingPathComponent("com.user.corrupt.plist")
        try Data("<plist><dict><key>Label</key><string>broken".utf8).write(to: corruptURL)

        let runner = RecordingLaunchdRunner()
        let service = LaunchdDiscoveryService(
            runner: runner,
            directories: [
                .init(path: writableDir.path, domain: .userAgent, domainTarget: "gui/501", isImmutableSessionCache: false),
                .init(path: sipDir.path, domain: .appleSystem, domainTarget: "system", isImmutableSessionCache: true),
            ]
        )

        let coldJobs = await service.discoverAll()
        let coldStats = await service.lastScanStats
        XCTAssertEqual(coldJobs.count, 650)
        XCTAssertEqual(coldStats.parsedFromDisk, 650)

        let corruptJob = try XCTUnwrap(coldJobs.first(where: { $0.plistPath == corruptURL.path }))
        XCTAssertNotNil(corruptJob.plistParseError)
        XCTAssertEqual(corruptJob.status, .error)
        XCTAssertTrue(corruptJob.diagnostics.contains { $0.code == .invalidPlistSyntax })

        // Warm re-scan of 650 plists parses 0 files from disk.
        let warmJobs = await service.discoverAll()
        let warmStats = await service.lastScanStats
        XCTAssertEqual(warmJobs.count, 650)
        XCTAssertEqual(warmStats.parsedFromDisk, 0)
        XCTAssertEqual(warmStats.immutableCacheHits, 500)
        XCTAssertEqual(warmStats.writableCacheHits, 150)

        // Diagnostics SIP guard: read-only job with nonexistent path & exit 0 produces no exit127;
        // read-only job with exit 127 produces warning; writable loaded job with nonexistent path produces error.
        let sipHealthyDiags = LaunchdDiagnosticsEngine.evaluate(
            label: "com.apple.sip.ok",
            domain: .appleSystem,
            plistPath: "/System/Library/LaunchDaemons/com.apple.sip.ok.plist",
            loaded: true,
            keepAlive: false,
            pid: nil,
            lastExitCode: 0,
            fileOwnerUID: 0,
            fileMode: 0o644,
            programArguments: ["/definitely/does/not/exist/sip-binary"],
            plistParseError: nil
        )
        XCTAssertTrue(sipHealthyDiags.isEmpty)

        let sipExit127Diags = LaunchdDiagnosticsEngine.evaluate(
            label: "com.apple.sip.missing",
            domain: .appleSystem,
            plistPath: "/System/Library/LaunchDaemons/com.apple.sip.missing.plist",
            loaded: true,
            keepAlive: false,
            pid: nil,
            lastExitCode: 127,
            fileOwnerUID: 0,
            fileMode: 0o644,
            programArguments: ["/definitely/does/not/exist/sip-binary"],
            plistParseError: nil
        )
        XCTAssertEqual(sipExit127Diags.map(\.code), [.exit127MissingBinary])
        XCTAssertEqual(sipExit127Diags.first?.severity, .warning)

        let userMissingDiags = LaunchdDiagnosticsEngine.evaluate(
            label: "com.user.missing",
            domain: .userAgent,
            plistPath: "/tmp/com.user.missing.plist",
            loaded: true,
            keepAlive: false,
            pid: nil,
            lastExitCode: 0,
            fileOwnerUID: 501,
            fileMode: 0o644,
            programArguments: ["/definitely/does/not/exist/user-binary"],
            plistParseError: nil
        )
        XCTAssertEqual(userMissingDiags.map(\.code), [.exit127MissingBinary])
        XCTAssertEqual(userMissingDiags.first?.severity, .error)
    }
}
