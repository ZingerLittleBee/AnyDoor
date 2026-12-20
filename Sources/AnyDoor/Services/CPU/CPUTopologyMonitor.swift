import Darwin
import Foundation

struct CPUProcessScanResult: Sendable {
    let topProcesses: [CPUProcessInfo]
    let allUserProcesses: [CPUProcessInfo]
    let aliveUserPIDs: Set<pid_t>
}

actor CPUTopologyMonitor {
    private struct CoreTicks: Sendable {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32
    }

    private let runner: any SubprocessRunning
    private var previousTicks: [CoreTicks]?

    private static let excludedProcessNames: Set<String> = [
        "kernel_task",
        "ps",
        "AnyDoor"
    ]

    init(runner: any SubprocessRunning = ProcessRunner()) {
        self.runner = runner
    }

    nonisolated static func readHardwareTopology() -> CPUHardwareTopology {
        let rawBrand = sysctlString("machdep.cpu.brand_string")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let brandName = (rawBrand?.isEmpty == false) ? rawBrand! : "Mac CPU"
        let total = max(1, sysctlInt("hw.ncpu") ?? ProcessInfo.processInfo.processorCount)
        let perfLevels = sysctlInt("hw.nperflevels") ?? 1

        if perfLevels >= 2 {
            let level0Name = sysctlString("hw.perflevel0.name")?.lowercased() ?? "performance"
            let level0Cores = sysctlInt("hw.perflevel0.logicalcpu") ?? 0
            let level1Cores = sysctlInt("hw.perflevel1.logicalcpu") ?? 0

            let pCores: Int
            let eCores: Int
            if level0Name.contains("efficiency") {
                eCores = level0Cores
                pCores = level1Cores
            } else {
                pCores = level0Cores
                eCores = level1Cores
            }

            if pCores > 0 && eCores > 0 && pCores + eCores == total {
                return CPUHardwareTopology(
                    brandName: brandName,
                    totalCores: total,
                    performanceCores: pCores,
                    efficiencyCores: eCores
                )
            }
        }

        return CPUHardwareTopology(
            brandName: brandName,
            totalCores: total,
            performanceCores: total,
            efficiencyCores: 0
        )
    }

    func resetBaseline() {
        previousTicks = nil
    }

    func sampleSystem(topology: CPUHardwareTopology) async -> CPUSystemSnapshot {
        if previousTicks == nil {
            previousTicks = Self.readCoreTicks()
            try? await Task.sleep(for: .milliseconds(160))
        }

        guard let currentTicks = Self.readCoreTicks(), !currentTicks.isEmpty else {
            return CPUSystemSnapshot.empty(for: topology)
        }

        let previous = previousTicks
        previousTicks = currentTicks

        var utilizations = [Double](repeating: 0, count: currentTicks.count)
        if let previous, previous.count == currentTicks.count {
            for index in 0..<currentTicks.count {
                let cur = currentTicks[index]
                let prev = previous[index]
                let deltaUser = UInt64(cur.user &- prev.user)
                let deltaSystem = UInt64(cur.system &- prev.system)
                let deltaIdle = UInt64(cur.idle &- prev.idle)
                let deltaNice = UInt64(cur.nice &- prev.nice)
                let active = deltaUser + deltaSystem + deltaNice
                let total = active + deltaIdle
                if total > 0 {
                    utilizations[index] = min(1.0, max(0.0, Double(active) / Double(total)))
                }
            }
        }

        var performanceSamples: [CPUCoreSample] = []
        var efficiencySamples: [CPUCoreSample] = []

        if topology.efficiencyCores > 0,
           currentTicks.count >= topology.efficiencyCores + topology.performanceCores {
            let eCount = topology.efficiencyCores
            let pCount = topology.performanceCores
            efficiencySamples.reserveCapacity(eCount)
            performanceSamples.reserveCapacity(pCount)

            for idx in 0..<eCount {
                efficiencySamples.append(
                    CPUCoreSample(
                        id: idx,
                        cluster: .efficiency,
                        clusterIndex: idx,
                        label: "E\(idx)",
                        utilization: utilizations[idx]
                    )
                )
            }

            for offset in 0..<pCount {
                let hwIndex = eCount + offset
                performanceSamples.append(
                    CPUCoreSample(
                        id: hwIndex,
                        cluster: .performance,
                        clusterIndex: offset,
                        label: "P\(offset)",
                        utilization: utilizations[hwIndex]
                    )
                )
            }
        } else {
            performanceSamples.reserveCapacity(currentTicks.count)
            for idx in 0..<currentTicks.count {
                performanceSamples.append(
                    CPUCoreSample(
                        id: idx,
                        cluster: .performance,
                        clusterIndex: idx,
                        label: "P\(idx)",
                        utilization: utilizations[idx]
                    )
                )
            }
        }

        let pAverage = performanceSamples.isEmpty
            ? 0.0
            : performanceSamples.reduce(0.0) { $0 + $1.utilization } / Double(performanceSamples.count)
        let eAverage = efficiencySamples.isEmpty
            ? 0.0
            : efficiencySamples.reduce(0.0) { $0 + $1.utilization } / Double(efficiencySamples.count)

        let load1m = Self.readLoadAverage1m()
        let normalizedLoad = load1m / Double(max(1, topology.totalCores))
        let thermal = ProcessInfo.processInfo.thermalState
        let lagLevel = Self.computeLagLevel(
            pCoreAverage: pAverage,
            normalizedLoad: normalizedLoad,
            thermalState: thermal
        )

        let headroomExact = Double(max(1, performanceSamples.count)) * max(0.0, 1.0 - pAverage)
        let headroomCores = max(0, Int(headroomExact.rounded()))

        return CPUSystemSnapshot(
            cores: performanceSamples + efficiencySamples,
            pCoreAverage: pAverage,
            eCoreAverage: eAverage,
            loadAverage1m: load1m,
            thermalState: thermal,
            lagLevel: lagLevel,
            headroomCores: headroomCores
        )
    }

    func scanProcesses(throttledPIDs: Set<pid_t>, limit: Int = 15) async -> CPUProcessScanResult {
        let currentUID = getuid()
        let selfPID = getpid()

        guard let result = try? await runner.run(
            URL(fileURLWithPath: "/bin/ps"),
            arguments: ["-Ao", "pid=,uid=,pcpu=,rss=,comm="],
            timeout: .seconds(2)
        ), !result.timedOut, result.exit == 0 else {
            return CPUProcessScanResult(topProcesses: [], allUserProcesses: [], aliveUserPIDs: [])
        }

        var alivePIDs = Set<pid_t>()
        var userProcesses: [CPUProcessInfo] = []

        for rawLine in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let parsed = Self.parsePSLine(rawLine) else { continue }
            guard parsed.uid == currentUID else { continue }
            guard parsed.pid > 1 && parsed.pid != selfPID else { continue }

            alivePIDs.insert(parsed.pid)

            let displayName = Self.processDisplayName(from: parsed.comm)
            guard !displayName.isEmpty, !Self.excludedProcessNames.contains(displayName) else { continue }
            let executablePath = Self.resolveExecutablePath(for: parsed.pid, comm: parsed.comm)

            userProcesses.append(
                CPUProcessInfo(
                    pid: parsed.pid,
                    name: displayName,
                    executablePath: executablePath,
                    cpuPercent: parsed.cpuPercent,
                    memoryMB: parsed.rssKB / 1024.0,
                    isThrottled: throttledPIDs.contains(parsed.pid)
                )
            )
        }

        userProcesses.sort { lhs, rhs in
            if lhs.cpuPercent != rhs.cpuPercent {
                return lhs.cpuPercent > rhs.cpuPercent
            }
            if lhs.memoryMB != rhs.memoryMB {
                return lhs.memoryMB > rhs.memoryMB
            }
            return lhs.pid < rhs.pid
        }

        var top = Array(userProcesses.prefix(limit))
        let topPIDs = Set(top.map(\.pid))
        let missingThrottled = userProcesses.filter { throttledPIDs.contains($0.pid) && !topPIDs.contains($0.pid) }
        top.append(contentsOf: missingThrottled)

        return CPUProcessScanResult(
            topProcesses: top,
            allUserProcesses: userProcesses,
            aliveUserPIDs: alivePIDs
        )
    }

    nonisolated static func processName(_ processName: String, matchesRuleTarget target: String) -> Bool {
        var normalizedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalizedTarget.lowercased().hasSuffix(".app") {
            normalizedTarget = String(normalizedTarget.dropLast(4))
        }
        guard !normalizedTarget.isEmpty else { return false }

        let procLower = processName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetLower = normalizedTarget.lowercased()
        if procLower == targetLower {
            return true
        }
        return procLower.hasPrefix(targetLower + " ")
    }

    private struct ParsedPSRow {
        let pid: pid_t
        let uid: uid_t
        let cpuPercent: Double
        let rssKB: Double
        let comm: String
    }

    private nonisolated static func parsePSLine(_ line: Substring) -> ParsedPSRow? {
        var cursor = line.startIndex
        let end = line.endIndex

        func nextToken() -> Substring? {
            while cursor < end && line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
            guard cursor < end else { return nil }
            let start = cursor
            while cursor < end && !line[cursor].isWhitespace {
                cursor = line.index(after: cursor)
            }
            return line[start..<cursor]
        }

        guard let pidTok = nextToken(), let pid = pid_t(pidTok),
              let uidTok = nextToken(), let uid = uid_t(uidTok),
              let cpuTok = nextToken(), let cpu = Double(cpuTok),
              let rssTok = nextToken(), let rss = Double(rssTok) else {
            return nil
        }

        while cursor < end && line[cursor].isWhitespace {
            cursor = line.index(after: cursor)
        }
        guard cursor < end else { return nil }
        let comm = String(line[cursor..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !comm.isEmpty else { return nil }

        return ParsedPSRow(pid: pid, uid: uid, cpuPercent: cpu, rssKB: rss, comm: comm)
    }

    private nonisolated static func processDisplayName(from comm: String) -> String {
        let last = (comm as NSString).lastPathComponent
        return last.isEmpty ? comm : last
    }

    private nonisolated static func resolveExecutablePath(for pid: pid_t, comm: String) -> String? {
        if comm.hasPrefix("/") {
            return comm
        }
        let bufferSize = 4 * Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: bufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(bufferSize))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let path = String(decoding: bytes, as: UTF8.self)
        return path.isEmpty ? nil : path
    }

    private nonisolated static func computeLagLevel(
        pCoreAverage: Double,
        normalizedLoad: Double,
        thermalState: ProcessInfo.ThermalState
    ) -> CPULagLevel {
        if pCoreAverage >= 0.78 || normalizedLoad >= 1.15 || thermalState == .serious || thermalState == .critical {
            return .risk
        }
        if pCoreAverage >= 0.45 || normalizedLoad >= 0.70 || thermalState == .fair {
            return .warn
        }
        return .smooth
    }

    private nonisolated static func readCoreTicks() -> [CoreTicks]? {
        var cpuCount: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCPUInfo: mach_msg_type_number_t = 0

        let hostPort = mach_host_self()
        defer {
            mach_port_deallocate(mach_task_self_, hostPort)
        }

        let kr = host_processor_info(
            hostPort,
            PROCESSOR_CPU_LOAD_INFO,
            &cpuCount,
            &cpuInfo,
            &numCPUInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else {
            return nil
        }

        defer {
            let byteCount = vm_size_t(numCPUInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), byteCount)
        }

        let count = Int(cpuCount)
        let stride = Int(CPU_STATE_MAX)
        guard Int(numCPUInfo) >= count * stride else {
            return nil
        }

        var ticks: [CoreTicks] = []
        ticks.reserveCapacity(count)
        for idx in 0..<count {
            let base = idx * stride
            ticks.append(
                CoreTicks(
                    user: UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]),
                    system: UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]),
                    idle: UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]),
                    nice: UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)])
                )
            )
        }
        return ticks
    }

    private nonisolated static func readLoadAverage1m() -> Double {
        var averages = [Double](repeating: 0, count: 3)
        let count = getloadavg(&averages, 3)
        guard count > 0 else { return 0 }
        return max(0, averages[0])
    }

    private nonisolated static func sysctlString(_ name: String) -> String? {
        var size: Int = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            return nil
        }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private nonisolated static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else {
            return nil
        }
        return Int(value)
    }
}
