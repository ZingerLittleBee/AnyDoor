import Darwin
import Foundation

enum CPUThrottleError: Error, Equatable, Sendable, LocalizedError {
    case commandFailed(command: String, exitCode: Int32, stderr: String)
    case commandTimedOut(command: String)
    case toolNotInstalled(CPUToolID)
    case fileOperationFailed(String)
    case syscallFailed(operation: String, pid: pid_t, errnoCode: Int32)
    case identityMismatch(pid: pid_t)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let command, let exitCode, let stderr):
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return "\(command) failed (exit \(exitCode))"
            }
            return "\(command) failed: \(detail)"
        case .commandTimedOut(let command):
            return "\(command) timed out"
        case .toolNotInstalled(let tool):
            return "\(tool.displayName) is not installed"
        case .fileOperationFailed(let message):
            return message
        case .syscallFailed(let operation, let pid, let errnoCode):
            let detail = String(cString: strerror(errnoCode))
            return "\(operation) failed for PID \(pid): \(detail) (\(errnoCode))"
        case .identityMismatch(let pid):
            return "Process identity changed for PID \(pid)"
        }
    }
}

struct CPUTreeThrottleResult: Sendable, Equatable {
    let affectedIdentities: [CPUProcessIdentity]
    let skippedIdentities: [CPUProcessIdentity]
    let failedPIDs: [pid_t]
}

actor CPUThrottleService {
    nonisolated static let procFlagExtDarwinBG: UInt32 = 0x10000

    private let runner: any SubprocessRunning
    private let homeDirectory: String

    private static let xcodeDomain = "com.apple.dt.Xcode"
    private static let xcodeCompileTasksKey = "IDEBuildOperationMaxNumberOfConcurrentCompileTasks"

    init(
        runner: any SubprocessRunning = ProcessRunner(),
        homeDirectory: String = NSHomeDirectory()
    ) {
        self.runner = runner
        self.homeDirectory = homeDirectory
    }

    nonisolated static func readBSDInfo(pid: pid_t) -> proc_bsdinfo? {
        guard pid > 1 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard written == size else { return nil }
        return info
    }

    nonisolated static func verifyIdentity(_ identity: CPUProcessIdentity) -> proc_bsdinfo? {
        guard let info = readBSDInfo(pid: identity.pid) else { return nil }
        guard info.pbi_start_tvsec == identity.startTimeSec else { return nil }
        guard info.pbi_status != 5 else { return nil }
        guard (info.pbi_flags & UInt32(PROC_FLAG_INEXIT)) == 0 else { return nil }
        return info
    }

    nonisolated static func isProcessKernelBG(identity: CPUProcessIdentity) -> Bool {
        guard let info = verifyIdentity(identity) else { return false }
        return (info.pbi_flags & procFlagExtDarwinBG) != 0
    }

    nonisolated func isProcessKernelBG(identity: CPUProcessIdentity) -> Bool {
        Self.isProcessKernelBG(identity: identity)
    }

    @discardableResult
    nonisolated static func applyKernelBackgroundSync(
        identity: CPUProcessIdentity,
        enabled: Bool
    ) throws -> Bool {
        guard verifyIdentity(identity) != nil else {
            return false
        }
        errno = 0
        let priorityValue: Int32 = enabled ? PRIO_DARWIN_BG : 0
        let rc = Darwin.setpriority(PRIO_DARWIN_PROCESS, id_t(identity.pid), priorityValue)
        if rc == 0 {
            return true
        }
        let code = errno
        if code == ESRCH {
            return false
        }
        throw CPUThrottleError.syscallFailed(
            operation: "setpriority",
            pid: identity.pid,
            errnoCode: code
        )
    }

    @discardableResult
    nonisolated static func restoreIdentitiesSync(
        _ identities: [CPUProcessIdentity]
    ) -> [CPUProcessIdentity] {
        var expanded = identities
        var seen = Set(identities)
        var queue = identities.map(\.pid)
        var visitedPIDs = Set(queue)
        var cursor = 0

        while cursor < queue.count {
            let pid = queue[cursor]
            cursor += 1
            for childPID in listDirectChildPIDs(ppid: pid) where !visitedPIDs.contains(childPID) {
                visitedPIDs.insert(childPID)
                if let info = readBSDInfo(pid: childPID),
                   info.pbi_status != 5,
                   (info.pbi_flags & UInt32(PROC_FLAG_INEXIT)) == 0 {
                    let childIdentity = CPUProcessIdentity(
                        pid: childPID,
                        startTimeSec: info.pbi_start_tvsec
                    )
                    if seen.insert(childIdentity).inserted {
                        expanded.append(childIdentity)
                    }
                    queue.append(childPID)
                }
            }
        }

        var restored: [CPUProcessIdentity] = []
        restored.reserveCapacity(expanded.count)
        for identity in expanded {
            if let ok = try? applyKernelBackgroundSync(identity: identity, enabled: false), ok {
                restored.append(identity)
            }
        }
        return restored
    }

    @discardableResult
    func throttleProcess(identity: CPUProcessIdentity) throws -> Bool {
        try Self.applyKernelBackgroundSync(identity: identity, enabled: true)
    }

    @discardableResult
    func restoreProcess(identity: CPUProcessIdentity) throws -> Bool {
        try Self.applyKernelBackgroundSync(identity: identity, enabled: false)
    }

    func throttleTree(
        root: CPUProcessIdentity,
        allProcesses: [CPUProcessSample]
    ) -> CPUTreeThrottleResult {
        var affected: [CPUProcessIdentity] = []
        var skipped: [CPUProcessIdentity] = []
        var failed: [pid_t] = []

        do {
            if try Self.applyKernelBackgroundSync(identity: root, enabled: true) {
                affected.append(root)
            } else {
                skipped.append(root)
            }
        } catch {
            failed.append(root.pid)
        }

        let descendants = Self.collectDescendantIdentities(
            seeds: [root],
            allProcesses: allProcesses,
            includeSeeds: false
        )

        for identity in descendants {
            do {
                if try Self.applyKernelBackgroundSync(identity: identity, enabled: true) {
                    affected.append(identity)
                } else {
                    skipped.append(identity)
                }
            } catch {
                failed.append(identity.pid)
            }
        }

        return CPUTreeThrottleResult(
            affectedIdentities: affected,
            skippedIdentities: skipped,
            failedPIDs: failed
        )
    }

    func throttleGroup(
        _ group: CPUProcessGroup,
        allProcesses: [CPUProcessSample]
    ) -> CPUTreeThrottleResult {
        var affected: [CPUProcessIdentity] = []
        var skipped: [CPUProcessIdentity] = []
        var failed: [pid_t] = []

        do {
            if try Self.applyKernelBackgroundSync(identity: group.rootIdentity, enabled: true) {
                affected.append(group.rootIdentity)
            } else {
                skipped.append(group.rootIdentity)
            }
        } catch {
            failed.append(group.rootIdentity.pid)
        }

        var orderedSeeds: [CPUProcessIdentity] = [group.rootIdentity]
        var seen = Set<CPUProcessIdentity>([group.rootIdentity])
        for member in group.memberIdentities where seen.insert(member).inserted {
            orderedSeeds.append(member)
        }

        let allTargets = Self.collectDescendantIdentities(
            seeds: orderedSeeds,
            allProcesses: allProcesses,
            includeSeeds: true
        )

        for identity in allTargets where identity != group.rootIdentity {
            do {
                if try Self.applyKernelBackgroundSync(identity: identity, enabled: true) {
                    affected.append(identity)
                } else {
                    skipped.append(identity)
                }
            } catch {
                failed.append(identity.pid)
            }
        }

        return CPUTreeThrottleResult(
            affectedIdentities: affected,
            skippedIdentities: skipped,
            failedPIDs: failed
        )
    }

    func restoreTree(
        identities: [CPUProcessIdentity],
        allProcesses: [CPUProcessSample] = []
    ) -> CPUTreeThrottleResult {
        let targets = Self.collectDescendantIdentities(
            seeds: identities,
            allProcesses: allProcesses,
            includeSeeds: true
        )

        var affected: [CPUProcessIdentity] = []
        var skipped: [CPUProcessIdentity] = []
        var failed: [pid_t] = []

        for identity in targets {
            do {
                if try Self.applyKernelBackgroundSync(identity: identity, enabled: false) {
                    affected.append(identity)
                } else {
                    skipped.append(identity)
                }
            } catch {
                failed.append(identity.pid)
            }
        }

        return CPUTreeThrottleResult(
            affectedIdentities: affected,
            skippedIdentities: skipped,
            failedPIDs: failed
        )
    }

    func detectInstalledTools() async -> [DetectedCPUTool] {
        async let xcode = detectXcode()
        async let cargo = detectCargo()
        async let orb = detectOrbStack()

        var results: [DetectedCPUTool] = []
        if let item = await xcode { results.append(item) }
        if let item = await cargo { results.append(item) }
        if let item = await orb { results.append(item) }
        return results
    }

    func readCurrentConfiguredCores(tool: CPUToolID) async -> Int? {
        switch tool {
        case .xcode:
            return await readXcodeCompileTasks()
        case .cargo:
            return readCargoJobs()
        case .orbStack:
            return await readOrbStackCPU()
        }
    }

    @discardableResult
    func applyToolCores(tool: CPUToolID, cores: Int) async throws -> String {
        let clamped = max(1, cores)
        switch tool {
        case .xcode:
            try await runChecked(
                executable: "/usr/bin/defaults",
                arguments: ["write", Self.xcodeDomain, Self.xcodeCompileTasksKey, "-int", String(clamped)],
                label: "defaults write \(Self.xcodeDomain)"
            )
            return "defaults write \(Self.xcodeDomain) \(Self.xcodeCompileTasksKey) -int \(clamped)"

        case .cargo:
            try writeCargoJobs(clamped)
            return "~/.cargo/config.toml -> [build] jobs = \(clamped)"

        case .orbStack:
            guard let orbPath = resolveOrbBinaryPath() else {
                throw CPUThrottleError.toolNotInstalled(.orbStack)
            }
            try await runChecked(
                executable: orbPath,
                arguments: ["config", "set", "cpu", String(clamped)],
                label: "orb config set cpu \(clamped)"
            )
            return "orb config set cpu \(clamped)"
        }
    }

    @discardableResult
    func restoreTool(tool: CPUToolID, originalCores: Int?) async throws -> String {
        switch tool {
        case .xcode:
            if let originalCores, originalCores > 0 {
                return try await applyToolCores(tool: .xcode, cores: originalCores)
            }
            let result = try await runner.run(
                URL(fileURLWithPath: "/usr/bin/defaults"),
                arguments: ["delete", Self.xcodeDomain, Self.xcodeCompileTasksKey],
                timeout: .seconds(3)
            )
            if result.timedOut {
                throw CPUThrottleError.commandTimedOut(command: "defaults delete \(Self.xcodeDomain)")
            }
            if result.exit != 0 {
                let combined = (result.stdout + result.stderr).lowercased()
                let isMissing = combined.contains("not found") || combined.contains("does not exist")
                if !isMissing {
                    throw CPUThrottleError.commandFailed(
                        command: "defaults delete \(Self.xcodeDomain)",
                        exitCode: result.exit,
                        stderr: result.stderr
                    )
                }
            }
            return "defaults delete \(Self.xcodeDomain) \(Self.xcodeCompileTasksKey)"

        case .cargo:
            if let originalCores, originalCores > 0 {
                return try await applyToolCores(tool: .cargo, cores: originalCores)
            }
            try removeCargoJobs()
            return "~/.cargo/config.toml -> remove [build] jobs"

        case .orbStack:
            guard let originalCores, originalCores > 0 else {
                return "orb config cpu unchanged"
            }
            return try await applyToolCores(tool: .orbStack, cores: originalCores)
        }
    }

    private nonisolated static func collectDescendantIdentities(
        seeds: [CPUProcessIdentity],
        allProcesses: [CPUProcessSample],
        includeSeeds: Bool
    ) -> [CPUProcessIdentity] {
        var childrenByPPID: [pid_t: [CPUProcessIdentity]] = [:]
        for sample in allProcesses {
            childrenByPPID[sample.ppid, default: []].append(sample.identity)
        }

        var ordered: [CPUProcessIdentity] = []
        var seenIdentities = Set<CPUProcessIdentity>()
        var visitedPIDs = Set<pid_t>()
        var queue: [pid_t] = []

        for seed in seeds {
            if visitedPIDs.insert(seed.pid).inserted {
                queue.append(seed.pid)
            }
            if includeSeeds && seenIdentities.insert(seed).inserted {
                ordered.append(seed)
            }
        }

        var cursor = 0
        while cursor < queue.count {
            let parentPID = queue[cursor]
            cursor += 1

            if let snapshotChildren = childrenByPPID[parentPID] {
                for child in snapshotChildren {
                    if seenIdentities.insert(child).inserted {
                        ordered.append(child)
                    }
                    if visitedPIDs.insert(child.pid).inserted {
                        queue.append(child.pid)
                    }
                }
            }

            for liveChildPID in listDirectChildPIDs(ppid: parentPID) where !visitedPIDs.contains(liveChildPID) {
                visitedPIDs.insert(liveChildPID)
                if let info = readBSDInfo(pid: liveChildPID),
                   info.pbi_status != 5,
                   (info.pbi_flags & UInt32(PROC_FLAG_INEXIT)) == 0 {
                    let childIdentity = CPUProcessIdentity(
                        pid: liveChildPID,
                        startTimeSec: info.pbi_start_tvsec
                    )
                    if seenIdentities.insert(childIdentity).inserted {
                        ordered.append(childIdentity)
                    }
                    queue.append(liveChildPID)
                }
            }
        }

        return ordered
    }

    private nonisolated static func listDirectChildPIDs(ppid: pid_t) -> [pid_t] {
        guard ppid > 1 else { return [] }
        let capacity = 256
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.stride)
        let count = proc_listchildpids(ppid, &pids, bufferBytes)
        guard count > 0 else { return [] }
        return Array(pids.prefix(min(capacity, Int(count))))
    }

    private func detectXcode() async -> DetectedCPUTool? {
        var installed = FileManager.default.fileExists(atPath: "/Applications/Xcode.app")
        if !installed {
            if let result = try? await runner.run(
                URL(fileURLWithPath: "/usr/bin/xcode-select"),
                arguments: ["-p"],
                timeout: .seconds(2)
            ), !result.timedOut, result.exit == 0 {
                let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                if path.contains("Xcode.app") {
                    installed = true
                }
            }
        }
        guard installed else { return nil }

        let currentCores = await readXcodeCompileTasks()
        return DetectedCPUTool(
            id: .xcode,
            displayName: CPUToolID.xcode.displayName,
            configHint: CPUToolID.xcode.configHint,
            currentConfiguredCores: currentCores
        )
    }

    private func readXcodeCompileTasks() async -> Int? {
        guard let result = try? await runner.run(
            URL(fileURLWithPath: "/usr/bin/defaults"),
            arguments: ["read", Self.xcodeDomain, Self.xcodeCompileTasksKey],
            timeout: .seconds(2)
        ), !result.timedOut, result.exit == 0 else {
            return nil
        }
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed), parsed > 0 else { return nil }
        return parsed
    }

    private func detectCargo() async -> DetectedCPUTool? {
        let fm = FileManager.default
        let candidates = [
            "\(homeDirectory)/.cargo/bin/cargo",
            "/opt/homebrew/bin/cargo",
            "/usr/local/bin/cargo",
            cargoConfigPath
        ]
        guard candidates.contains(where: { fm.fileExists(atPath: $0) }) else {
            return nil
        }

        let currentCores = readCargoJobs()
        return DetectedCPUTool(
            id: .cargo,
            displayName: CPUToolID.cargo.displayName,
            configHint: CPUToolID.cargo.configHint,
            currentConfiguredCores: currentCores
        )
    }

    private func detectOrbStack() async -> DetectedCPUTool? {
        let orbPath = resolveOrbBinaryPath()
        let appInstalled = FileManager.default.fileExists(atPath: "/Applications/OrbStack.app")
        guard orbPath != nil || appInstalled else { return nil }

        let currentCores = await readOrbStackCPU()
        return DetectedCPUTool(
            id: .orbStack,
            displayName: CPUToolID.orbStack.displayName,
            configHint: CPUToolID.orbStack.configHint,
            currentConfiguredCores: currentCores
        )
    }

    private func readOrbStackCPU() async -> Int? {
        guard let orbPath = resolveOrbBinaryPath() else { return nil }
        guard let result = try? await runner.run(
            URL(fileURLWithPath: orbPath),
            arguments: ["config", "show"],
            timeout: .seconds(3)
        ), !result.timedOut, result.exit == 0 else {
            return nil
        }
        return Self.parseOrbConfigCPU(result.stdout)
    }

    private func resolveOrbBinaryPath() -> String? {
        let candidates = [
            "\(homeDirectory)/.orbstack/bin/orb",
            "/opt/homebrew/bin/orb",
            "/usr/local/bin/orb",
            "/Applications/OrbStack.app/Contents/MacOS/bin/orb"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private var cargoDirectoryPath: String {
        "\(homeDirectory)/.cargo"
    }

    private var cargoConfigPath: String {
        "\(homeDirectory)/.cargo/config.toml"
    }

    private func readCargoJobs() -> Int? {
        guard let content = try? String(contentsOfFile: cargoConfigPath, encoding: .utf8) else {
            return nil
        }
        return Self.parseCargoJobs(from: content)
    }

    private func writeCargoJobs(_ jobs: Int) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cargoDirectoryPath) {
            do {
                try fm.createDirectory(atPath: cargoDirectoryPath, withIntermediateDirectories: true)
            } catch {
                throw CPUThrottleError.fileOperationFailed("Failed to create ~/.cargo directory: \(error.localizedDescription)")
            }
        }

        let existing = (try? String(contentsOfFile: cargoConfigPath, encoding: .utf8)) ?? ""
        let updated = Self.upsertCargoJobs(in: existing, jobs: jobs)

        do {
            try updated.write(toFile: cargoConfigPath, atomically: true, encoding: .utf8)
        } catch {
            throw CPUThrottleError.fileOperationFailed("Failed to write ~/.cargo/config.toml: \(error.localizedDescription)")
        }
    }

    private func removeCargoJobs() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cargoConfigPath) else { return }

        let existing: String
        do {
            existing = try String(contentsOfFile: cargoConfigPath, encoding: .utf8)
        } catch {
            throw CPUThrottleError.fileOperationFailed("Failed to read ~/.cargo/config.toml: \(error.localizedDescription)")
        }

        let updated = Self.deleteCargoJobs(in: existing)
        if updated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try? fm.removeItem(atPath: cargoConfigPath)
            return
        }

        do {
            try updated.write(toFile: cargoConfigPath, atomically: true, encoding: .utf8)
        } catch {
            throw CPUThrottleError.fileOperationFailed("Failed to update ~/.cargo/config.toml: \(error.localizedDescription)")
        }
    }

    private func runChecked(executable: String, arguments: [String], label: String) async throws {
        let result = try await runner.run(
            URL(fileURLWithPath: executable),
            arguments: arguments,
            timeout: .seconds(3)
        )
        if result.timedOut {
            throw CPUThrottleError.commandTimedOut(command: label)
        }
        guard result.exit == 0 else {
            throw CPUThrottleError.commandFailed(
                command: label,
                exitCode: result.exit,
                stderr: result.stderr.isEmpty ? result.stdout : result.stderr
            )
        }
    }

    nonisolated static func parseOrbConfigCPU(_ output: String) -> Int? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
            guard key == "cpu" else { continue }
            let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let parsed = Int(value), parsed > 0 {
                return parsed
            }
        }
        return nil
    }

    nonisolated static func parseCargoJobs(from content: String) -> Int? {
        var inBuildSection = false
        for rawLine in content.components(separatedBy: .newlines) {
            let clean = stripTOMLComment(rawLine).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            if let section = parseTOMLSectionHeader(clean) {
                inBuildSection = (section == "build")
                continue
            }
            if inBuildSection, let value = parseJobsAssignment(clean) {
                return value
            }
        }
        return nil
    }

    nonisolated static func upsertCargoJobs(in content: String, jobs: Int) -> String {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "[build]\njobs = \(jobs)\n"
        }

        var lines = normalized.components(separatedBy: "\n")
        let hadTrailingNewline = lines.last == ""
        if hadTrailingNewline {
            lines.removeLast()
        }

        var buildHeaderIndex: Int?
        var inBuildSection = false
        var jobsLineIndex: Int?

        for index in lines.indices {
            let clean = stripTOMLComment(lines[index]).trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            if let section = parseTOMLSectionHeader(clean) {
                if section == "build" {
                    buildHeaderIndex = index
                    inBuildSection = true
                } else {
                    inBuildSection = false
                }
                continue
            }
            if inBuildSection && isJobsKeyLine(clean) {
                jobsLineIndex = index
                break
            }
        }

        if let jobsLineIndex {
            lines[jobsLineIndex] = "jobs = \(jobs)"
        } else if let buildHeaderIndex {
            lines.insert("jobs = \(jobs)", at: buildHeaderIndex + 1)
        } else {
            if let last = lines.last, !last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.append("")
            }
            lines.append("[build]")
            lines.append("jobs = \(jobs)")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    nonisolated static func deleteCargoJobs(in content: String) -> String {
        let normalized = content.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.components(separatedBy: "\n")
        let hadTrailingNewline = lines.last == ""
        if hadTrailingNewline {
            lines.removeLast()
        }

        var buildHeaderIndex: Int?
        var buildEndIndex: Int = lines.count
        var inBuildSection = false
        var jobsIndices: [Int] = []

        for index in lines.indices {
            let clean = stripTOMLComment(lines[index]).trimmingCharacters(in: .whitespaces)
            if let section = parseTOMLSectionHeader(clean) {
                if inBuildSection {
                    buildEndIndex = index
                    inBuildSection = false
                }
                if section == "build" && buildHeaderIndex == nil {
                    buildHeaderIndex = index
                    inBuildSection = true
                }
                continue
            }
            if inBuildSection && isJobsKeyLine(clean) {
                jobsIndices.append(index)
            }
        }

        guard let headerIdx = buildHeaderIndex, !jobsIndices.isEmpty else {
            return content
        }

        let removedCount = jobsIndices.count
        for idx in jobsIndices.reversed() {
            lines.remove(at: idx)
        }

        let adjustedEnd = max(headerIdx + 1, buildEndIndex - removedCount)
        let bodyRange = (headerIdx + 1)..<min(adjustedEnd, lines.count)
        let hasRemainingBodyContent = bodyRange.contains { idx in
            !lines[idx].trimmingCharacters(in: .whitespaces).isEmpty
        }

        if !hasRemainingBodyContent {
            lines.remove(at: headerIdx)
            while headerIdx < lines.count && lines[headerIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                lines.remove(at: headerIdx)
            }
            while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                lines.removeLast()
            }
        }

        if lines.isEmpty {
            return ""
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private nonisolated static func stripTOMLComment(_ line: String) -> String {
        if let hash = line.firstIndex(of: "#") {
            return String(line[..<hash])
        }
        return line
    }

    private nonisolated static func parseTOMLSectionHeader(_ cleanLine: String) -> String? {
        guard cleanLine.hasPrefix("["), cleanLine.hasSuffix("]"), !cleanLine.hasPrefix("[[") else {
            return nil
        }
        let inner = cleanLine.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : inner
    }

    private nonisolated static func isJobsKeyLine(_ cleanLine: String) -> Bool {
        guard let eq = cleanLine.firstIndex(of: "=") else { return false }
        let key = cleanLine[..<eq].trimmingCharacters(in: .whitespaces)
        return key == "jobs"
    }

    private nonisolated static func parseJobsAssignment(_ cleanLine: String) -> Int? {
        guard let eq = cleanLine.firstIndex(of: "=") else { return nil }
        let key = cleanLine[..<eq].trimmingCharacters(in: .whitespaces)
        guard key == "jobs" else { return nil }
        let rawValue = cleanLine[cleanLine.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        return Int(rawValue)
    }
}
