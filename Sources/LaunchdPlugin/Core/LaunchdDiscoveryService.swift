import Darwin
import Foundation

public actor LaunchdDiscoveryService {
    public struct ScanDirectory: Sendable, Hashable {
        public let path: String
        public let domain: LaunchdDomain
        public let domainTarget: String
        public let isImmutableSessionCache: Bool

        public init(
            path: String,
            domain: LaunchdDomain,
            domainTarget: String,
            isImmutableSessionCache: Bool? = nil
        ) {
            self.path = path
            self.domain = domain
            self.domainTarget = domainTarget
            self.isImmutableSessionCache = isImmutableSessionCache ?? domain.isReadOnly
        }
    }

    public struct ScanStats: Sendable, Equatable {
        public let totalPlists: Int
        public let immutableCacheHits: Int
        public let writableCacheHits: Int
        public let parsedFromDisk: Int

        public init(
            totalPlists: Int = 0,
            immutableCacheHits: Int = 0,
            writableCacheHits: Int = 0,
            parsedFromDisk: Int = 0
        ) {
            self.totalPlists = totalPlists
            self.immutableCacheHits = immutableCacheHits
            self.writableCacheHits = writableCacheHits
            self.parsedFromDisk = parsedFromDisk
        }
    }

    private struct RuntimeEntry: Sendable {
        let pid: Int32?
        let lastExitCode: Int32?
    }

    private struct ScannedPlist: Sendable {
        let domain: LaunchdDomain
        let domainTarget: String
        let plistPath: String
        let parsed: LaunchdPlistCodec.ParsedPlist
        let fileOwner: String
        let filePermissions: String
        let fileMode: UInt16
        let fileOwnerUID: UInt32
        let fileGroupGID: UInt32
    }

    private struct ImmutableDirectoryKey: Hashable, Sendable {
        let path: String
        let domain: LaunchdDomain
        let domainTarget: String
    }

    private struct PlistStatKey: Hashable, Sendable {
        let dev: Int64
        let ino: UInt64
        let mtimeSec: Int64
        let mtimeNsec: Int64
        let ctimeSec: Int64
        let ctimeNsec: Int64
        let size: Int64
        let mode: UInt16
        let uid: UInt32
        let gid: UInt32

        init(stat st: stat) {
            self.dev = Int64(st.st_dev)
            self.ino = UInt64(st.st_ino)
            self.mtimeSec = Int64(st.st_mtimespec.tv_sec)
            self.mtimeNsec = Int64(st.st_mtimespec.tv_nsec)
            self.ctimeSec = Int64(st.st_ctimespec.tv_sec)
            self.ctimeNsec = Int64(st.st_ctimespec.tv_nsec)
            self.size = Int64(st.st_size)
            self.mode = UInt16(st.st_mode & 0o7777)
            self.uid = UInt32(st.st_uid)
            self.gid = UInt32(st.st_gid)
        }
    }

    private struct CachedWritablePlist: Sendable {
        let statKey: PlistStatKey
        let entry: ScannedPlist
    }

    private struct PlistCacheState: Sendable {
        var immutableDirectories: [ImmutableDirectoryKey: [ScannedPlist]] = [:]
        var writableEntries: [String: CachedWritablePlist] = [:]
        var uidNames: [UInt32: String] = [:]
        var gidNames: [UInt32: String] = [:]
    }

    private struct ScanOutcome: Sendable {
        let plists: [ScannedPlist]
        let updatedCache: PlistCacheState
        let stats: ScanStats
    }

    private let runner: any LaunchdSubprocessRunning
    private let customDirectories: [ScanDirectory]?
    private var plistCache = PlistCacheState()
    public private(set) var lastScanStats = ScanStats()

    public init(
        runner: any LaunchdSubprocessRunning = LaunchdProcessRunner(),
        directories: [ScanDirectory]? = nil
    ) {
        self.runner = runner
        self.customDirectories = directories
    }

    public func clearPlistCache() {
        plistCache = PlistCacheState()
        lastScanStats = ScanStats()
    }

    public func discoverAll() async -> [LaunchdJob] {
        let uid = getuid()
        let username = NSUserName()
        let homeDirectory = FileManager.default.homeDirectoryForCurrentUser.path
        let guiTarget = "gui/\(uid)"
        let directories = customDirectories ?? Self.defaultDirectories(
            homeDirectory: homeDirectory,
            guiTarget: guiTarget
        )
        let cacheSnapshot = plistCache

        async let guiListResult = runUnprivileged(["list"])
        async let systemPrintResult = runUnprivileged(["print", "system"])
        async let guiDisabledResult = runUnprivileged(["print-disabled", guiTarget])
        async let systemDisabledResult = runUnprivileged(["print-disabled", "system"])
        async let scanOutcome = Task.detached(priority: .userInitiated) {
            Self.scanDirectories(directories, cache: cacheSnapshot)
        }.value

        let guiRuntime = Self.parseLaunchctlList(await guiListResult)
        let systemRuntime = Self.parseLaunchctlPrintSystem(await systemPrintResult)
        let guiDisabled = Self.parsePrintDisabled(await guiDisabledResult)
        let systemDisabled = Self.parsePrintDisabled(await systemDisabledResult)
        let outcome = await scanOutcome
        plistCache = outcome.updatedCache
        lastScanStats = outcome.stats
        let plists = outcome.plists

        let now = Date()
        var jobs: [LaunchdJob] = []
        jobs.reserveCapacity(plists.count)

        for entry in plists {
            let label = entry.parsed.label
            let runtime = entry.domainTarget == "system"
                ? systemRuntime[label]
                : guiRuntime[label]
            let disabledOverride = entry.domainTarget == "system"
                ? systemDisabled[label]
                : guiDisabled[label]

            let loaded = runtime != nil
            let isDisabled = disabledOverride ?? (entry.parsed.disabledFlag ?? false)
            let enabled = !isDisabled
            let pid = runtime?.pid
            let lastExitCode = runtime?.lastExitCode

            let scheduleKind = Self.deriveScheduleKind(parsed: entry.parsed)
            let diagnostics = LaunchdDiagnosticsEngine.evaluate(
                label: label,
                domain: entry.domain,
                plistPath: entry.plistPath,
                loaded: loaded,
                keepAlive: entry.parsed.keepAlive,
                pid: pid,
                lastExitCode: lastExitCode,
                fileOwnerUID: entry.fileOwnerUID,
                fileMode: entry.fileMode,
                programArguments: entry.parsed.programArguments,
                plistParseError: entry.parsed.parseError
            )
            let hasError = diagnostics.contains { $0.severity == .error }

            let status: LaunchdJobStatus
            if !enabled && !loaded {
                status = .disabled
            } else if !loaded {
                status = (entry.parsed.parseError != nil || hasError) ? .error : .unloaded
            } else if hasError {
                status = .error
            } else if pid != nil {
                status = .running
            } else if scheduleKind == .calendar || scheduleKind == .interval {
                status = .scheduled
            } else {
                status = .idle
            }

            let nextRunAt: Date?
            if loaded && enabled && (scheduleKind == .calendar || scheduleKind == .interval) {
                nextRunAt = Self.computeNextRunDate(
                    scheduleKind: scheduleKind,
                    calendarIntervals: entry.parsed.calendarIntervals,
                    intervalSeconds: entry.parsed.intervalSeconds,
                    after: now
                )
            } else {
                nextRunAt = nil
            }

            jobs.append(
                LaunchdJob(
                    id: "\(entry.domain.rawValue):\(entry.plistPath)",
                    label: label,
                    displayName: Self.inferDisplayName(from: label),
                    vendor: Self.inferVendor(from: label, currentUsername: username),
                    domain: entry.domain,
                    domainTarget: entry.domainTarget,
                    plistPath: entry.plistPath,
                    status: status,
                    loaded: loaded,
                    enabled: enabled,
                    pid: pid,
                    lastExitCode: lastExitCode,
                    nextRunAt: nextRunAt,
                    fileOwner: entry.fileOwner,
                    filePermissions: entry.filePermissions,
                    fileMode: entry.fileMode,
                    fileOwnerUID: entry.fileOwnerUID,
                    fileGroupGID: entry.fileGroupGID,
                    programArguments: entry.parsed.programArguments,
                    workingDirectory: entry.parsed.workingDirectory,
                    runAtLoad: entry.parsed.runAtLoad,
                    keepAlive: entry.parsed.keepAlive,
                    throttleInterval: entry.parsed.throttleInterval,
                    scheduleKind: scheduleKind,
                    calendarIntervals: entry.parsed.calendarIntervals,
                    intervalSeconds: entry.parsed.intervalSeconds,
                    watchPaths: entry.parsed.watchPaths,
                    environmentVariables: entry.parsed.environmentVariables,
                    stdoutPath: entry.parsed.stdoutPath,
                    stderrPath: entry.parsed.stderrPath,
                    plistParseError: entry.parsed.parseError,
                    diagnostics: diagnostics
                )
            )
        }

        jobs.sort { lhs, rhs in
            let leftRank = Self.domainSortRank(lhs.domain)
            let rightRank = Self.domainSortRank(rhs.domain)
            if leftRank != rightRank {
                return leftRank < rightRank
            }
            return lhs.label.localizedCaseInsensitiveCompare(rhs.label) == .orderedAscending
        }

        return jobs
    }

    public func inspectDetail(
        for job: LaunchdJob,
        includeUnifiedLogs: Bool = false
    ) async -> LaunchdJobDetailSnapshot {
        let serviceTarget = "\(job.domainTarget)/\(job.label)"
        async let printOutput = runUnprivileged(["print", serviceTarget])
        async let plistXML = Task.detached(priority: .userInitiated) {
            LaunchdPlistCodec.readXMLString(at: job.plistPath)
        }.value
        async let fileLogs = Task.detached(priority: .userInitiated) { () -> ([String], [String], Bool) in
            let fm = FileManager()
            let outPath = job.stdoutPath.map { NSString(string: $0).expandingTildeInPath }
            let errPath = job.stderrPath.map { NSString(string: $0).expandingTildeInPath }
            let outExists = outPath.map { fm.fileExists(atPath: $0) } ?? false
            let errExists = errPath.map { fm.fileExists(atPath: $0) } ?? false
            let outLines = outPath.map {
                LaunchdLogStreamer.readTailLines(path: $0, maxBytes: 65_536, maxLines: 120)
            } ?? []
            let errLines = errPath.map {
                LaunchdLogStreamer.readTailLines(path: $0, maxBytes: 65_536, maxLines: 120)
            } ?? []
            return (outLines, errLines, outExists || errExists)
        }.value

        let rawPrint = await printOutput
        let parsedPrint = Self.parseLaunchctlPrintDetail(rawPrint)
        let xml = await plistXML
        var (stdoutLines, stderrLines, hasLogFiles) = await fileLogs

        if includeUnifiedLogs && stdoutLines.isEmpty && stderrLines.isEmpty && !hasLogFiles {
            stdoutLines = await fetchUnifiedLogs(for: job)
        }

        return LaunchdJobDetailSnapshot(
            label: job.label,
            plistXML: xml,
            runtimeState: parsedPrint.state,
            blameReason: parsedPrint.blameReason,
            spawnCount: parsedPrint.spawnCount,
            runtimeEnvironment: parsedPrint.environment,
            rawPrintOutput: rawPrint.isEmpty ? nil : rawPrint,
            stdoutLines: stdoutLines,
            stderrLines: stderrLines
        )
    }

    private func runUnprivileged(_ arguments: [String]) async -> String {
        do {
            let result = try await runner.run(
                URL(fileURLWithPath: "/bin/launchctl"),
                arguments: arguments,
                timeout: .seconds(5)
            )
            return result.stdout
        } catch {
            return ""
        }
    }

    public func fetchUnifiedLogs(for job: LaunchdJob) async -> [String] {
        let predicate = LaunchdCommandBuilder.unifiedLogPredicate(for: job)
        do {
            let result = try await runner.run(
                URL(fileURLWithPath: "/usr/bin/log"),
                arguments: ["show", "--last", "10m", "--style", "compact", "--predicate", predicate],
                timeout: .seconds(3)
            )
            guard !result.stdout.isEmpty else { return [] }
            let lines = result.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { line in
                    !line.isEmpty
                        && !line.hasPrefix("Filtering the log data using")
                        && !line.hasPrefix("Timestamp")
                }
            if lines.count > 80 {
                return Array(lines.suffix(80))
            }
            return lines
        } catch {
            return []
        }
    }

    private static func defaultDirectories(
        homeDirectory: String,
        guiTarget: String
    ) -> [ScanDirectory] {
        [
            ScanDirectory(
                path: "\(homeDirectory)/Library/LaunchAgents",
                domain: .userAgent,
                domainTarget: guiTarget,
                isImmutableSessionCache: false
            ),
            ScanDirectory(
                path: "/Library/LaunchAgents",
                domain: .globalAgent,
                domainTarget: guiTarget,
                isImmutableSessionCache: false
            ),
            ScanDirectory(
                path: "/Library/LaunchDaemons",
                domain: .systemDaemon,
                domainTarget: "system",
                isImmutableSessionCache: false
            ),
            ScanDirectory(
                path: "/System/Library/LaunchAgents",
                domain: .appleSystem,
                domainTarget: guiTarget,
                isImmutableSessionCache: true
            ),
            ScanDirectory(
                path: "/System/Library/LaunchDaemons",
                domain: .appleSystem,
                domainTarget: "system",
                isImmutableSessionCache: true
            ),
        ]
    }

    private static func scanDirectories(
        _ directories: [ScanDirectory],
        cache: PlistCacheState
    ) -> ScanOutcome {
        let fileManager = FileManager()
        var nextImmutableDirectories = cache.immutableDirectories
        var nextWritableEntries: [String: CachedWritablePlist] = [:]
        nextWritableEntries.reserveCapacity(cache.writableEntries.count)
        var uidCache = cache.uidNames
        var gidCache = cache.gidNames
        var results: [ScannedPlist] = []
        var immutableCacheHits = 0
        var writableCacheHits = 0
        var parsedFromDisk = 0

        for directory in directories {
            if directory.isImmutableSessionCache {
                let dirKey = ImmutableDirectoryKey(
                    path: directory.path,
                    domain: directory.domain,
                    domainTarget: directory.domainTarget
                )
                if let cachedEntries = nextImmutableDirectories[dirKey] {
                    results.append(contentsOf: cachedEntries)
                    immutableCacheHits += cachedEntries.count
                    continue
                }

                guard let items = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
                    continue
                }
                var dirEntries: [ScannedPlist] = []
                dirEntries.reserveCapacity(items.count)
                for filename in items where filename.hasSuffix(".plist") {
                    let fullPath = "\(directory.path)/\(filename)"
                    let entry = parsePlistEntry(
                        fullPath: fullPath,
                        domain: directory.domain,
                        domainTarget: directory.domainTarget,
                        uidCache: &uidCache,
                        gidCache: &gidCache
                    )
                    dirEntries.append(entry)
                    parsedFromDisk += 1
                }
                nextImmutableDirectories[dirKey] = dirEntries
                results.append(contentsOf: dirEntries)
                continue
            }

            guard let items = try? fileManager.contentsOfDirectory(atPath: directory.path) else {
                continue
            }
            for filename in items where filename.hasSuffix(".plist") {
                let fullPath = "\(directory.path)/\(filename)"
                var st = stat()
                let statOK = stat(fullPath, &st) == 0
                if statOK {
                    let statKey = PlistStatKey(stat: st)
                    if let cached = cache.writableEntries[fullPath],
                       cached.statKey == statKey,
                       cached.entry.domain == directory.domain,
                       cached.entry.domainTarget == directory.domainTarget
                    {
                        results.append(cached.entry)
                        nextWritableEntries[fullPath] = cached
                        writableCacheHits += 1
                        continue
                    }

                    let entry = parsePlistEntry(
                        fullPath: fullPath,
                        domain: directory.domain,
                        domainTarget: directory.domainTarget,
                        statResult: st,
                        uidCache: &uidCache,
                        gidCache: &gidCache
                    )
                    results.append(entry)
                    nextWritableEntries[fullPath] = CachedWritablePlist(statKey: statKey, entry: entry)
                    parsedFromDisk += 1
                } else {
                    let entry = parsePlistEntry(
                        fullPath: fullPath,
                        domain: directory.domain,
                        domainTarget: directory.domainTarget,
                        uidCache: &uidCache,
                        gidCache: &gidCache
                    )
                    results.append(entry)
                    parsedFromDisk += 1
                }
            }
        }

        let updatedCache = PlistCacheState(
            immutableDirectories: nextImmutableDirectories,
            writableEntries: nextWritableEntries,
            uidNames: uidCache,
            gidNames: gidCache
        )
        let stats = ScanStats(
            totalPlists: results.count,
            immutableCacheHits: immutableCacheHits,
            writableCacheHits: writableCacheHits,
            parsedFromDisk: parsedFromDisk
        )
        return ScanOutcome(plists: results, updatedCache: updatedCache, stats: stats)
    }

    private static func parsePlistEntry(
        fullPath: String,
        domain: LaunchdDomain,
        domainTarget: String,
        uidCache: inout [UInt32: String],
        gidCache: inout [UInt32: String]
    ) -> ScannedPlist {
        var st = stat()
        if stat(fullPath, &st) == 0 {
            return parsePlistEntry(
                fullPath: fullPath,
                domain: domain,
                domainTarget: domainTarget,
                statResult: st,
                uidCache: &uidCache,
                gidCache: &gidCache
            )
        }
        let userName = cachedUserName(uid: 0, uidCache: &uidCache)
        let groupName = cachedGroupName(gid: 0, gidCache: &gidCache)
        let parsed = LaunchdPlistCodec.parseFile(at: fullPath)
        return ScannedPlist(
            domain: domain,
            domainTarget: domainTarget,
            plistPath: fullPath,
            parsed: parsed,
            fileOwner: "\(userName):\(groupName)",
            filePermissions: "0000",
            fileMode: 0,
            fileOwnerUID: 0,
            fileGroupGID: 0
        )
    }

    private static func parsePlistEntry(
        fullPath: String,
        domain: LaunchdDomain,
        domainTarget: String,
        statResult st: stat,
        uidCache: inout [UInt32: String],
        gidCache: inout [UInt32: String]
    ) -> ScannedPlist {
        let fileMode = UInt16(st.st_mode & 0o7777)
        let filePermissions = String(format: "0%03o", UInt32(st.st_mode & 0o777))
        let ownerUID = UInt32(st.st_uid)
        let groupGID = UInt32(st.st_gid)
        let userName = cachedUserName(uid: ownerUID, uidCache: &uidCache)
        let groupName = cachedGroupName(gid: groupGID, gidCache: &gidCache)
        let parsed = LaunchdPlistCodec.parseFile(at: fullPath)
        return ScannedPlist(
            domain: domain,
            domainTarget: domainTarget,
            plistPath: fullPath,
            parsed: parsed,
            fileOwner: "\(userName):\(groupName)",
            filePermissions: filePermissions,
            fileMode: fileMode,
            fileOwnerUID: ownerUID,
            fileGroupGID: groupGID
        )
    }

    private static func cachedUserName(uid: UInt32, uidCache: inout [UInt32: String]) -> String {
        if let cached = uidCache[uid] {
            return cached
        }
        let resolved = resolveUserName(uid: uid)
        uidCache[uid] = resolved
        return resolved
    }

    private static func cachedGroupName(gid: UInt32, gidCache: inout [UInt32: String]) -> String {
        if let cached = gidCache[gid] {
            return cached
        }
        let resolved = resolveGroupName(gid: gid)
        gidCache[gid] = resolved
        return resolved
    }

    private static func resolveUserName(uid: UInt32) -> String {
        var pwd = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        let status = getpwuid_r(uid, &pwd, &buffer, buffer.count, &result)
        if status == 0, let entry = result, let namePtr = entry.pointee.pw_name {
            return String(cString: namePtr)
        }
        return "\(uid)"
    }

    private static func resolveGroupName(gid: UInt32) -> String {
        var grp = group()
        var result: UnsafeMutablePointer<group>?
        var buffer = [CChar](repeating: 0, count: 4096)
        let status = getgrgid_r(gid, &grp, &buffer, buffer.count, &result)
        if status == 0, let entry = result, let namePtr = entry.pointee.gr_name {
            return String(cString: namePtr)
        }
        return "\(gid)"
    }

    private static func parseLaunchctlList(_ output: String) -> [String: RuntimeEntry] {
        var map: [String: RuntimeEntry] = [:]
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("PID\t") {
                continue
            }
            let columns = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { continue }
            let pidStr = columns[0].trimmingCharacters(in: .whitespaces)
            let statusStr = columns[1].trimmingCharacters(in: .whitespaces)
            let label = columns[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }

            let pid: Int32?
            if pidStr == "-" {
                pid = nil
            } else if let parsedPID = Int32(pidStr), parsedPID > 0 {
                pid = parsedPID
            } else {
                pid = nil
            }
            let exitCode = Int32(statusStr)
            map[label] = RuntimeEntry(pid: pid, lastExitCode: exitCode)
        }
        return map
    }

    private static func parseLaunchctlPrintSystem(_ output: String) -> [String: RuntimeEntry] {
        var map: [String: RuntimeEntry] = [:]
        var inServicesBlock = false

        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !inServicesBlock {
                if trimmed == "services = {" {
                    inServicesBlock = true
                }
                continue
            }
            if trimmed == "}" {
                break
            }
            let tokens = trimmed.split(maxSplits: 2, omittingEmptySubsequences: true) {
                $0 == " " || $0 == "\t"
            }
            guard tokens.count == 3 else { continue }
            let pidToken = String(tokens[0])
            let exitToken = String(tokens[1])
            let label = String(tokens[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }

            let pid: Int32?
            if let parsedPID = Int32(pidToken), parsedPID > 0 {
                pid = parsedPID
            } else {
                pid = nil
            }

            let exitCode: Int32?
            if exitToken == "-" || exitToken.hasPrefix("(") {
                exitCode = nil
            } else {
                exitCode = Int32(exitToken)
            }

            map[label] = RuntimeEntry(pid: pid, lastExitCode: exitCode)
        }

        return map
    }

    private static func parsePrintDisabled(_ output: String) -> [String: Bool] {
        var map: [String: Bool] = [:]
        for line in output.components(separatedBy: .newlines) {
            guard let range = line.range(of: "=>") else { continue }
            var labelPart = line[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            if labelPart.hasPrefix("\"") && labelPart.hasSuffix("\"") && labelPart.count >= 2 {
                labelPart = String(labelPart.dropFirst().dropLast())
            }
            let statePart = line[range.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !labelPart.isEmpty else { continue }
            if statePart == "disabled" || statePart == "true" {
                map[labelPart] = true
            } else if statePart == "enabled" || statePart == "false" {
                map[labelPart] = false
            }
        }
        return map
    }

    private struct ParsedPrintDetail {
        let state: String?
        let blameReason: String?
        let spawnCount: Int?
        let environment: [String: String]
    }

    private static func parseLaunchctlPrintDetail(_ output: String) -> ParsedPrintDetail {
        var state: String?
        var blameReason: String?
        var spawnCount: Int?
        var environment: [String: String] = [:]
        var inEnvironmentBlock = false

        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if inEnvironmentBlock {
                if trimmed == "}" {
                    inEnvironmentBlock = false
                    continue
                }
                if let arrow = trimmed.range(of: "=>") {
                    let key = trimmed[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                    let value = trimmed[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
                    if !key.isEmpty {
                        environment[key] = value
                    }
                }
                continue
            }

            if trimmed == "environment = {" {
                inEnvironmentBlock = true
                continue
            }
            if state == nil, trimmed.hasPrefix("state = ") {
                state = String(trimmed.dropFirst("state = ".count))
            } else if blameReason == nil, trimmed.hasPrefix("immediate reason = ") {
                blameReason = String(trimmed.dropFirst("immediate reason = ".count))
            } else if spawnCount == nil, trimmed.hasPrefix("runs = ") {
                spawnCount = Int(trimmed.dropFirst("runs = ".count))
            }
        }

        return ParsedPrintDetail(
            state: state,
            blameReason: blameReason,
            spawnCount: spawnCount,
            environment: environment
        )
    }

    private static func deriveScheduleKind(parsed: LaunchdPlistCodec.ParsedPlist) -> LaunchdScheduleKind {
        if parsed.keepAlive {
            return .keepAlive
        }
        if !parsed.calendarIntervals.isEmpty {
            return .calendar
        }
        if parsed.intervalSeconds != nil {
            return .interval
        }
        if !parsed.watchPaths.isEmpty {
            return .watchPaths
        }
        return .onDemand
    }

    private static func computeNextRunDate(
        scheduleKind: LaunchdScheduleKind,
        calendarIntervals: [LaunchdCalendarInterval],
        intervalSeconds: Int?,
        after now: Date
    ) -> Date? {
        switch scheduleKind {
        case .interval:
            guard let seconds = intervalSeconds, seconds > 0 else { return nil }
            return now.addingTimeInterval(Double(seconds))
        case .calendar:
            let calendar = Calendar.current
            var earliest: Date?
            for interval in calendarIntervals {
                var components = DateComponents()
                components.month = interval.month
                components.day = interval.day
                if let weekday = interval.weekday {
                    if weekday == 0 || weekday == 7 {
                        components.weekday = 1
                    } else if (1...6).contains(weekday) {
                        components.weekday = weekday + 1
                    }
                }
                components.hour = interval.hour
                components.minute = interval.minute
                components.second = 0

                if let next = calendar.nextDate(
                    after: now,
                    matching: components,
                    matchingPolicy: .nextTime
                ) {
                    if let currentEarliest = earliest {
                        if next < currentEarliest {
                            earliest = next
                        }
                    } else {
                        earliest = next
                    }
                }
            }
            return earliest
        case .keepAlive, .watchPaths, .onDemand:
            return nil
        }
    }

    private static func inferVendor(from label: String, currentUsername: String) -> String {
        let lower = label.lowercased()
        if lower.hasPrefix("com.apple.") || lower.hasPrefix("org.apple.") {
            return "Apple"
        }
        if lower.hasPrefix("homebrew.") {
            return "Homebrew"
        }
        if lower.hasPrefix("com.docker.") {
            return "Docker"
        }
        if lower.hasPrefix("com.google.") {
            return "Google"
        }
        if lower.hasPrefix("com.microsoft.") {
            return "Microsoft"
        }
        if lower.hasPrefix("com.github.") {
            return "GitHub"
        }
        if lower.hasPrefix("com.jetbrains.") {
            return "JetBrains"
        }
        if lower.hasPrefix("com.adobe.") {
            return "Adobe"
        }
        if lower.hasPrefix("com.tailscale.") || lower.hasPrefix("io.tailscale.") {
            return "Tailscale"
        }
        if lower.hasPrefix("com.cloudflare.") {
            return "Cloudflare"
        }
        if lower.hasPrefix("org.mozilla.") {
            return "Mozilla"
        }

        let parts = label.split(separator: ".").map(String.init)
        let userLower = currentUsername.lowercased()
        if parts.count >= 2 {
            let secondLower = parts[1].lowercased()
            if secondLower == userLower || secondLower == "user" || secondLower == "local" {
                return currentUsername
            }
            let tlds: Set<String> = ["com", "org", "net", "io", "dev", "app", "co", "me", "ai", "sh", "so", "jp", "cn", "de", "uk"]
            if tlds.contains(parts[0].lowercased()) {
                return prettifyToken(parts[1])
            }
            return prettifyToken(parts[0])
        }
        return currentUsername
    }

    private static func inferDisplayName(from label: String) -> String {
        if label.hasPrefix("homebrew.mxcl.") {
            let formula = String(label.dropFirst("homebrew.mxcl.".count))
            return prettifyCompound(formula)
        }
        let parts = label.split(separator: ".").map(String.init)
        guard let last = parts.last, !last.isEmpty else {
            return label
        }
        let genericSuffixes: Set<String> = ["daemon", "agent", "helper", "service", "launcher", "updater", "monitor"]
        if parts.count >= 3 && genericSuffixes.contains(last.lowercased()) {
            let prev = parts[parts.count - 2]
            return "\(prettifyCompound(prev)) \(prettifyCompound(last))"
        }
        return prettifyCompound(last)
    }

    private static func prettifyCompound(_ raw: String) -> String {
        raw.split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map { prettifyToken(String($0)) }
            .joined(separator: " ")
    }

    private static func prettifyToken(_ token: String) -> String {
        guard !token.isEmpty else { return token }
        let hasUppercase = token.unicodeScalars.contains { CharacterSet.uppercaseLetters.contains($0) }
        if hasUppercase {
            return token
        }
        return token.prefix(1).uppercased() + token.dropFirst()
    }

    private static func domainSortRank(_ domain: LaunchdDomain) -> Int {
        switch domain {
        case .userAgent: return 0
        case .globalAgent: return 1
        case .systemDaemon: return 2
        case .appleSystem: return 3
        }
    }
}
