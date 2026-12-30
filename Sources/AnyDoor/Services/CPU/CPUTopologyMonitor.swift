import Darwin
import Foundation
import IOKit

struct CPUProcessScanResult: Sendable {
    let groups: [CPUProcessGroup]
    let allUserProcesses: [CPUProcessSample]
    let aliveUserIdentities: Set<CPUProcessIdentity>
    let aliveUserPIDs: Set<pid_t>
    let sampleDurationSec: Double
}

struct CPUProcessBSDInfo: Sendable, Equatable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    let status: UInt32
    let flags: UInt32
    let startTimeSec: UInt64
    let fallbackName: String
}

struct CPUProcessRusageSample: Sendable, Equatable {
    let totalTicks: UInt64
    let pTicks: UInt64
    let memoryMB: Double
}

protocol CPUProcessInspector: Sendable {
    func selfPID() -> pid_t
    func listAllPIDs() -> [pid_t]
    func readBSDInfo(pid: pid_t) -> CPUProcessBSDInfo?
    func resolveExecutablePath(pid: pid_t) -> String?
    func readRusage(pid: pid_t) -> CPUProcessRusageSample?
}

struct DarwinCPUProcessInspector: CPUProcessInspector {
    func selfPID() -> pid_t {
        getpid()
    }

    func listAllPIDs() -> [pid_t] {
        CPUTopologyMonitor.listAllPIDs()
    }

    func readBSDInfo(pid: pid_t) -> CPUProcessBSDInfo? {
        guard let info = CPUTopologyMonitor.readBSDInfo(pid: pid) else { return nil }
        let name = CPUTopologyMonitor.cStringFromTuple(info.pbi_name)
        let fallback = name.isEmpty ? CPUTopologyMonitor.cStringFromTuple(info.pbi_comm) : name
        return CPUProcessBSDInfo(
            pid: pid,
            ppid: pid_t(info.pbi_ppid),
            uid: info.pbi_uid,
            status: info.pbi_status,
            flags: info.pbi_flags,
            startTimeSec: info.pbi_start_tvsec,
            fallbackName: fallback
        )
    }

    func resolveExecutablePath(pid: pid_t) -> String? {
        CPUTopologyMonitor.resolveExecutablePath(for: pid)
    }

    func readRusage(pid: pid_t) -> CPUProcessRusageSample? {
        guard let rusage = CPUTopologyMonitor.readProcessRusage(pid: pid) else { return nil }
        let totalTicks = rusage.ri_user_time &+ rusage.ri_system_time
        let pTicks = rusage.ri_user_ptime &+ rusage.ri_system_ptime
        let memBytes = rusage.ri_phys_footprint > 0 ? rusage.ri_phys_footprint : rusage.ri_resident_size
        let memoryMB = Double(memBytes) / (1024.0 * 1024.0)
        return CPUProcessRusageSample(
            totalTicks: totalTicks,
            pTicks: pTicks,
            memoryMB: memoryMB
        )
    }
}

struct CPUProcessDeltaProcess: Sendable, Equatable {
    let identity: CPUProcessIdentity
    let ppid: pid_t
    let name: String
    let executablePath: String?
    let bundlePath: String?
    let bundleDisplayName: String?
    let isKernelBG: Bool
}

struct CPUProcessDeltaTrackedState: Sendable, Equatable {
    let identity: CPUProcessIdentity
    let isKernelBG: Bool
}

struct CPUProcessDeltaResult: Sendable {
    let newProcesses: [CPUProcessDeltaProcess]
    let deadWatchedIdentities: [CPUProcessIdentity]
    let liveTrackedStates: [CPUProcessDeltaTrackedState]
    let alivePIDs: Set<pid_t>
    let inspectedPIDCount: Int
    let rusageCallCount: Int
}

actor CPUTopologyMonitor {
    private struct CoreTicks: Sendable {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32
    }

    private struct ProcessRusageBaseline: Sendable {
        let totalTicks: UInt64
        let pTicks: UInt64
        let sampleMachTime: UInt64
    }

    private struct FrontmostRusageBaseline: Sendable {
        let pid: pid_t
        let startAbstime: UInt64
        let runnableTicks: UInt64
        let totalCPUTicks: UInt64
        let sampleMachTime: UInt64
    }

    private struct CachedProcessMetadata: Sendable {
        let executablePath: String?
        let bundlePath: String?
        let displayName: String
        let bundleDisplayName: String?
    }

    private struct RawProcessEntry {
        let identity: CPUProcessIdentity
        let ppid: pid_t
        let name: String
        let executablePath: String?
        let bundlePath: String?
        let totalTicks: UInt64
        let pTicks: UInt64
        let memoryMB: Double
        let isKernelBG: Bool
        let sampleMachTime: UInt64
    }

    nonisolated static let procFlagExtDarwinBG: UInt32 = 0x10000

    private static let machTicksToSeconds: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let numer = Double(info.numer == 0 ? 1 : info.numer)
        let denom = Double(info.denom == 0 ? 1 : info.denom)
        return (numer / denom) / 1_000_000_000.0
    }()

    private static let shellBoundaryNames: Set<String> = [
        "zsh",
        "bash",
        "fish",
        "sh",
        "tcsh",
        "csh",
        "dash",
        "ksh",
        "login",
        "tmux",
        "screen",
        "sshd",
        "su",
        "sudo",
        "launchd"
    ]

    private static let scriptWrapperNames: Set<String> = [
        "python",
        "python3",
        "ruby",
        "perl",
        "env"
    ]

    private static let excludedProcessNames: Set<String> = [
        "kernel_task"
    ]

    private let inspector: any CPUProcessInspector
    private var previousTicks: [CoreTicks]?
    private var previousFrontmost: FrontmostRusageBaseline?
    private var previousRusageByIdentity: [CPUProcessIdentity: ProcessRusageBaseline] = [:]
    private var cachedProcessMetadata: [CPUProcessIdentity: CachedProcessMetadata] = [:]
    private var cachedExcludedIdentities: Set<CPUProcessIdentity> = []
    private var knownLivePIDs: Set<pid_t> = []
    private var knownUserIdentityByPID: [pid_t: CPUProcessIdentity] = [:]
    private var lastScanMachTime: UInt64 = 0

    init(inspector: any CPUProcessInspector = DarwinCPUProcessInspector()) {
        self.inspector = inspector
    }

    nonisolated static func readHardwareTopology() -> CPUHardwareTopology {
        let rawBrand = sysctlString("machdep.cpu.brand_string")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let brandName = (rawBrand?.isEmpty == false) ? rawBrand! : "Mac CPU"
        let total = max(1, sysctlInt("hw.ncpu") ?? ProcessInfo.processInfo.processorCount)

        if let deviceTreeClusters = readDeviceTreeCoreClusters(expectedCount: total) {
            let pCores = deviceTreeClusters.filter { $0 == .performance }.count
            let eCores = deviceTreeClusters.filter { $0 == .efficiency }.count
            if pCores + eCores == total {
                return CPUHardwareTopology(
                    brandName: brandName,
                    totalCores: total,
                    performanceCores: pCores,
                    efficiencyCores: eCores,
                    coreClusters: deviceTreeClusters
                )
            }
        }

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
                let fallbackClusters =
                    Array(repeating: CPUCoreCluster.efficiency, count: eCores) +
                    Array(repeating: CPUCoreCluster.performance, count: pCores)
                return CPUHardwareTopology(
                    brandName: brandName,
                    totalCores: total,
                    performanceCores: pCores,
                    efficiencyCores: eCores,
                    coreClusters: fallbackClusters
                )
            }
        }

        return CPUHardwareTopology(
            brandName: brandName,
            totalCores: total,
            performanceCores: total,
            efficiencyCores: 0,
            coreClusters: Array(repeating: .performance, count: total)
        )
    }

    func resetBaseline() {
        previousTicks = nil
        previousFrontmost = nil
        previousRusageByIdentity.removeAll()
        cachedProcessMetadata.removeAll()
        cachedExcludedIdentities.removeAll()
        knownLivePIDs.removeAll()
        knownUserIdentityByPID.removeAll()
        lastScanMachTime = 0
    }

    func sampleFastFrontmostAndSystem(
        topology: CPUHardwareTopology,
        frontmostPID: pid_t? = nil,
        interactionJitterP95Ms: Double = 0
    ) async -> CPUSystemSnapshot {
        if previousTicks == nil {
            previousTicks = Self.readCoreTicks()
            if let pid = frontmostPID, pid > 1 {
                _ = sampleFrontmostRunnableRatio(pid: pid)
            }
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
        performanceSamples.reserveCapacity(topology.performanceCores)
        efficiencySamples.reserveCapacity(topology.efficiencyCores)

        var pOrdinal = 0
        var eOrdinal = 0
        for hwIndex in 0..<currentTicks.count {
            let cluster: CPUCoreCluster
            if hwIndex < topology.coreClusters.count {
                cluster = topology.coreClusters[hwIndex]
            } else {
                cluster = .performance
            }
            switch cluster {
            case .performance:
                performanceSamples.append(
                    CPUCoreSample(
                        id: hwIndex,
                        cluster: .performance,
                        clusterIndex: pOrdinal,
                        label: "P\(pOrdinal)",
                        utilization: utilizations[hwIndex]
                    )
                )
                pOrdinal += 1
            case .efficiency:
                efficiencySamples.append(
                    CPUCoreSample(
                        id: hwIndex,
                        cluster: .efficiency,
                        clusterIndex: eOrdinal,
                        label: "E\(eOrdinal)",
                        utilization: utilizations[hwIndex]
                    )
                )
                eOrdinal += 1
            }
        }

        let pAverage = performanceSamples.isEmpty
            ? 0.0
            : performanceSamples.reduce(0.0) { $0 + $1.utilization } / Double(performanceSamples.count)
        let eAverage = efficiencySamples.isEmpty
            ? 0.0
            : efficiencySamples.reduce(0.0) { $0 + $1.utilization } / Double(efficiencySamples.count)

        let frontmostRatio: Double
        if let pid = frontmostPID, pid > 1 {
            frontmostRatio = sampleFrontmostRunnableRatio(pid: pid)
        } else {
            previousFrontmost = nil
            frontmostRatio = 0.0
        }

        let load1m = Self.readLoadAverage1m()
        let thermal = ProcessInfo.processInfo.thermalState
        let clampedJitter = max(0.0, interactionJitterP95Ms)
        let lagSignal = Self.computeLagSignal(
            pCoreAverage: pAverage,
            frontmostRunnableRatio: frontmostRatio,
            interactionJitterP95Ms: clampedJitter,
            thermalState: thermal
        )

        let pCount = performanceSamples.isEmpty ? max(1, currentTicks.count) : performanceSamples.count
        let headroomExact = Double(pCount) * max(0.0, 1.0 - pAverage)
        let headroomCores = max(0, Int(headroomExact.rounded()))

        return CPUSystemSnapshot(
            cores: performanceSamples + efficiencySamples,
            pCoreAverage: pAverage,
            eCoreAverage: eAverage,
            loadAverage1m: load1m,
            thermalState: thermal,
            frontmostRunnableRatio: frontmostRatio,
            interactionJitterP95Ms: clampedJitter,
            lagSignal: lagSignal,
            headroomCores: headroomCores
        )
    }

    func scanProcessSnapshot(
        currentUID: uid_t = getuid(),
        warmUpIfEmpty: Bool = true,
        trackedIdentities: Set<CPUProcessIdentity> = []
    ) async -> CPUProcessScanResult {
        if warmUpIfEmpty && previousRusageByIdentity.isEmpty {
            let seedEntries = collectRawUserProcesses(
                currentUID: currentUID,
                trackedIdentities: trackedIdentities
            )
            for entry in seedEntries {
                previousRusageByIdentity[entry.identity] = ProcessRusageBaseline(
                    totalTicks: entry.totalTicks,
                    pTicks: entry.pTicks,
                    sampleMachTime: entry.sampleMachTime
                )
            }
            lastScanMachTime = mach_absolute_time()
            try? await Task.sleep(for: .milliseconds(160))
        }

        let scanMachTime = mach_absolute_time()
        let scanDurationSec = lastScanMachTime > 0
            ? Double(scanMachTime &- lastScanMachTime) * Self.machTicksToSeconds
            : 0.0
        lastScanMachTime = scanMachTime

        let rawEntries = collectRawUserProcesses(
            currentUID: currentUID,
            trackedIdentities: trackedIdentities
        )

        var nextBaselines: [CPUProcessIdentity: ProcessRusageBaseline] = [:]
        nextBaselines.reserveCapacity(rawEntries.count)

        var aliveIdentities = Set<CPUProcessIdentity>()
        aliveIdentities.reserveCapacity(rawEntries.count)
        var alivePIDs = Set<pid_t>()
        alivePIDs.reserveCapacity(rawEntries.count)

        var samples: [CPUProcessSample] = []
        samples.reserveCapacity(rawEntries.count)

        for entry in rawEntries {
            aliveIdentities.insert(entry.identity)
            alivePIDs.insert(entry.identity.pid)

            var totalCPUUsage = 0.0
            var pCoreUsage = 0.0

            if let prev = previousRusageByIdentity[entry.identity] {
                let dtTicks = entry.sampleMachTime >= prev.sampleMachTime
                    ? (entry.sampleMachTime - prev.sampleMachTime)
                    : 0
                let dtSec = Double(dtTicks) * Self.machTicksToSeconds
                if dtSec >= 0.05 {
                    let deltaTotalTicks = entry.totalTicks >= prev.totalTicks
                        ? (entry.totalTicks - prev.totalTicks)
                        : 0
                    let deltaPTicks = entry.pTicks >= prev.pTicks
                        ? (entry.pTicks - prev.pTicks)
                        : 0
                    let deltaTotalSec = Double(deltaTotalTicks) * Self.machTicksToSeconds
                    let deltaPSec = Double(deltaPTicks) * Self.machTicksToSeconds
                    totalCPUUsage = max(0.0, deltaTotalSec / dtSec)
                    pCoreUsage = min(totalCPUUsage, max(0.0, deltaPSec / dtSec))
                }
            }

            nextBaselines[entry.identity] = ProcessRusageBaseline(
                totalTicks: entry.totalTicks,
                pTicks: entry.pTicks,
                sampleMachTime: entry.sampleMachTime
            )

            samples.append(
                CPUProcessSample(
                    identity: entry.identity,
                    ppid: entry.ppid,
                    name: entry.name,
                    executablePath: entry.executablePath,
                    bundlePath: entry.bundlePath,
                    pCoreUsage: pCoreUsage,
                    totalCPUUsage: totalCPUUsage,
                    memoryMB: entry.memoryMB,
                    isKernelBG: entry.isKernelBG
                )
            )
        }

        previousRusageByIdentity = nextBaselines

        let groups = Self.buildProcessGroups(from: samples)
        let sortedSamples = samples.sorted { lhs, rhs in
            if lhs.pCoreUsage != rhs.pCoreUsage {
                return lhs.pCoreUsage > rhs.pCoreUsage
            }
            if lhs.totalCPUUsage != rhs.totalCPUUsage {
                return lhs.totalCPUUsage > rhs.totalCPUUsage
            }
            if lhs.memoryMB != rhs.memoryMB {
                return lhs.memoryMB > rhs.memoryMB
            }
            return lhs.pid < rhs.pid
        }

        return CPUProcessScanResult(
            groups: groups,
            allUserProcesses: sortedSamples,
            aliveUserIdentities: aliveIdentities,
            aliveUserPIDs: alivePIDs,
            sampleDurationSec: scanDurationSec
        )
    }

    /// Lightweight delta-PID scan for background Always-Throttle-only ticks when UI monitoring
    /// and Auto-Yield are both inactive.
    ///
    /// Calls `listAllPIDs`, diffs against `knownLivePIDs`, and calls `readBSDInfo` ONLY for newly
    /// spawned PIDs plus currently tracked/watched PIDs. Completely skips `proc_pid_rusage`, full
    /// group construction, and sorting.
    func scanProcessDelta(
        currentUID: uid_t = getuid(),
        trackedIdentities: Set<CPUProcessIdentity> = [],
        watchedIdentities: Set<CPUProcessIdentity> = []
    ) -> CPUProcessDeltaResult {
        let selfPID = inspector.selfPID()
        let rawPIDs = inspector.listAllPIDs()

        var currentPIDSet = Set<pid_t>()
        currentPIDSet.reserveCapacity(rawPIDs.count)
        for pid in rawPIDs where pid > 1 && pid != selfPID {
            currentPIDSet.insert(pid)
        }

        var watchedByPID: [pid_t: [CPUProcessIdentity]] = [:]
        watchedByPID.reserveCapacity(trackedIdentities.count + watchedIdentities.count)
        for identity in trackedIdentities {
            watchedByPID[identity.pid, default: []].append(identity)
        }
        for identity in watchedIdentities where !trackedIdentities.contains(identity) {
            watchedByPID[identity.pid, default: []].append(identity)
        }

        var deadWatchedIdentities: [CPUProcessIdentity] = []
        var watchedPIDsToInspect: [pid_t] = []
        watchedPIDsToInspect.reserveCapacity(watchedByPID.count)

        for (pid, identities) in watchedByPID {
            if currentPIDSet.contains(pid) {
                watchedPIDsToInspect.append(pid)
            } else {
                deadWatchedIdentities.append(contentsOf: identities)
            }
        }

        if !knownLivePIDs.isEmpty {
            for oldPID in knownLivePIDs where !currentPIDSet.contains(oldPID) {
                if let oldIdentity = knownUserIdentityByPID.removeValue(forKey: oldPID) {
                    cachedProcessMetadata.removeValue(forKey: oldIdentity)
                    cachedExcludedIdentities.remove(oldIdentity)
                    previousRusageByIdentity.removeValue(forKey: oldIdentity)
                }
            }
        }

        var newPIDsToInspect: [pid_t] = []
        for pid in currentPIDSet where !knownLivePIDs.contains(pid) && watchedByPID[pid] == nil {
            newPIDsToInspect.append(pid)
        }

        var liveTrackedStates: [CPUProcessDeltaTrackedState] = []
        liveTrackedStates.reserveCapacity(trackedIdentities.count)
        var newProcesses: [CPUProcessDeltaProcess] = []
        var inspectedPIDCount = 0

        for pid in watchedPIDsToInspect {
            let expectedIdentities = watchedByPID[pid] ?? []
            inspectedPIDCount += 1
            guard let bsdInfo = inspector.readBSDInfo(pid: pid),
                  bsdInfo.status != 5,
                  (bsdInfo.flags & UInt32(PROC_FLAG_INEXIT)) == 0 else {
                deadWatchedIdentities.append(contentsOf: expectedIdentities)
                if let oldIdentity = knownUserIdentityByPID.removeValue(forKey: pid) {
                    cachedProcessMetadata.removeValue(forKey: oldIdentity)
                    cachedExcludedIdentities.remove(oldIdentity)
                    previousRusageByIdentity.removeValue(forKey: oldIdentity)
                }
                continue
            }

            let liveIdentity = CPUProcessIdentity(
                pid: pid,
                startTimeSec: bsdInfo.startTimeSec
            )

            var matchedExpected = false
            for expected in expectedIdentities {
                if expected == liveIdentity {
                    matchedExpected = true
                } else {
                    deadWatchedIdentities.append(expected)
                    cachedProcessMetadata.removeValue(forKey: expected)
                    cachedExcludedIdentities.remove(expected)
                    previousRusageByIdentity.removeValue(forKey: expected)
                }
            }

            let isKernelBG = (bsdInfo.flags & Self.procFlagExtDarwinBG) != 0

            if matchedExpected {
                if trackedIdentities.contains(liveIdentity) {
                    liveTrackedStates.append(
                        CPUProcessDeltaTrackedState(
                            identity: liveIdentity,
                            isKernelBG: isKernelBG
                        )
                    )
                }
                if knownUserIdentityByPID[pid] == nil && bsdInfo.uid == currentUID {
                    knownUserIdentityByPID[pid] = liveIdentity
                }
            } else {
                // PID was reused by a new process since the last tick.
                if let prevKnown = knownUserIdentityByPID[pid], prevKnown != liveIdentity {
                    cachedProcessMetadata.removeValue(forKey: prevKnown)
                    cachedExcludedIdentities.remove(prevKnown)
                    previousRusageByIdentity.removeValue(forKey: prevKnown)
                    knownUserIdentityByPID.removeValue(forKey: pid)
                }
                if let process = buildDeltaProcessIfEligible(
                    identity: liveIdentity,
                    bsdInfo: bsdInfo,
                    currentUID: currentUID,
                    isKernelBG: isKernelBG
                ) {
                    newProcesses.append(process)
                }
            }
        }

        for pid in newPIDsToInspect {
            inspectedPIDCount += 1
            guard let bsdInfo = inspector.readBSDInfo(pid: pid),
                  bsdInfo.uid == currentUID,
                  bsdInfo.status != 5,
                  (bsdInfo.flags & UInt32(PROC_FLAG_INEXIT)) == 0 else {
                continue
            }

            let identity = CPUProcessIdentity(
                pid: pid,
                startTimeSec: bsdInfo.startTimeSec
            )
            let isKernelBG = (bsdInfo.flags & Self.procFlagExtDarwinBG) != 0
            if let process = buildDeltaProcessIfEligible(
                identity: identity,
                bsdInfo: bsdInfo,
                currentUID: currentUID,
                isKernelBG: isKernelBG
            ) {
                newProcesses.append(process)
            }
        }

        knownLivePIDs = currentPIDSet

        return CPUProcessDeltaResult(
            newProcesses: newProcesses,
            deadWatchedIdentities: deadWatchedIdentities,
            liveTrackedStates: liveTrackedStates,
            alivePIDs: currentPIDSet,
            inspectedPIDCount: inspectedPIDCount,
            rusageCallCount: 0
        )
    }

    private func buildDeltaProcessIfEligible(
        identity: CPUProcessIdentity,
        bsdInfo: CPUProcessBSDInfo,
        currentUID: uid_t,
        isKernelBG: Bool
    ) -> CPUProcessDeltaProcess? {
        guard bsdInfo.uid == currentUID else { return nil }
        if cachedExcludedIdentities.contains(identity) {
            knownUserIdentityByPID[identity.pid] = identity
            return nil
        }

        let metadata: CachedProcessMetadata
        if let cached = cachedProcessMetadata[identity] {
            metadata = cached
        } else {
            let executablePath = inspector.resolveExecutablePath(pid: identity.pid)
            if Self.isExcludedSystemOrSimulatorPath(executablePath) {
                cachedExcludedIdentities.insert(identity)
                knownUserIdentityByPID[identity.pid] = identity
                return nil
            }
            let displayName = Self.resolveProcessName(
                fallbackName: bsdInfo.fallbackName,
                executablePath: executablePath
            )
            guard !displayName.isEmpty, !Self.excludedProcessNames.contains(displayName) else {
                return nil
            }
            let bundlePath = CPUExclusions.appBundleHostPath(from: executablePath)
            let bundleDisplayName = Self.resolveBundleDisplayName(from: bundlePath)
            metadata = CachedProcessMetadata(
                executablePath: executablePath,
                bundlePath: bundlePath,
                displayName: displayName,
                bundleDisplayName: bundleDisplayName
            )
            cachedProcessMetadata[identity] = metadata
        }

        knownUserIdentityByPID[identity.pid] = identity
        return CPUProcessDeltaProcess(
            identity: identity,
            ppid: bsdInfo.ppid,
            name: metadata.displayName,
            executablePath: metadata.executablePath,
            bundlePath: metadata.bundlePath,
            bundleDisplayName: metadata.bundleDisplayName,
            isKernelBG: isKernelBG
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

    private func sampleFrontmostRunnableRatio(pid: pid_t) -> Double {
        guard let rusage = Self.readProcessRusage(pid: pid) else {
            previousFrontmost = nil
            return 0.0
        }
        let now = mach_absolute_time()
        let totalCPUTicks = rusage.ri_user_time &+ rusage.ri_system_time
        let runnableTicks = rusage.ri_runnable_time
        let current = FrontmostRusageBaseline(
            pid: pid,
            startAbstime: rusage.ri_proc_start_abstime,
            runnableTicks: runnableTicks,
            totalCPUTicks: totalCPUTicks,
            sampleMachTime: now
        )

        defer { previousFrontmost = current }

        guard let prev = previousFrontmost,
              prev.pid == current.pid,
              prev.startAbstime == current.startAbstime else {
            return 0.0
        }

        let dtTicks = now >= prev.sampleMachTime ? (now - prev.sampleMachTime) : 0
        let dtSec = Double(dtTicks) * Self.machTicksToSeconds
        guard dtSec >= 0.08 else { return 0.0 }

        let deltaRunnableTicks = current.runnableTicks >= prev.runnableTicks
            ? (current.runnableTicks - prev.runnableTicks)
            : 0
        let deltaCPUTicks = current.totalCPUTicks >= prev.totalCPUTicks
            ? (current.totalCPUTicks - prev.totalCPUTicks)
            : 0

        let deltaRunnableSec = Double(deltaRunnableTicks) * Self.machTicksToSeconds
        let deltaWaitTicks = deltaRunnableTicks > deltaCPUTicks
            ? (deltaRunnableTicks - deltaCPUTicks)
            : 0
        let deltaWaitSec = Double(deltaWaitTicks) * Self.machTicksToSeconds

        guard deltaRunnableSec >= 0.05 && deltaWaitSec >= 0.015 else {
            return 0.0
        }
        return min(1.0, max(0.0, deltaWaitSec / deltaRunnableSec))
    }

    nonisolated static func isExcludedSystemOrSimulatorPath(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        if path.hasPrefix("/System/Applications/") {
            return false
        }
        return path.hasPrefix("/System/")
            || path.hasPrefix("/usr/libexec/")
            || path.hasPrefix("/usr/sbin/")
            || path.hasPrefix("/sbin/")
            || path.contains("/CoreSimulator/")
            || path.contains("/com.apple.security.cryptexd/")
    }

    private func collectRawUserProcesses(
        currentUID: uid_t,
        trackedIdentities: Set<CPUProcessIdentity>
    ) -> [RawProcessEntry] {
        let selfPID = inspector.selfPID()
        let pids = inspector.listAllPIDs()
        var entries: [RawProcessEntry] = []
        entries.reserveCapacity(min(pids.count, 512))

        var currentPIDSet = Set<pid_t>()
        currentPIDSet.reserveCapacity(pids.count)
        var nextExcludedIdentities = Set<CPUProcessIdentity>()
        nextExcludedIdentities.reserveCapacity(cachedExcludedIdentities.count)
        var nextMetadataCache: [CPUProcessIdentity: CachedProcessMetadata] = [:]
        nextMetadataCache.reserveCapacity(min(pids.count, 512))
        var nextKnownUserIdentityByPID: [pid_t: CPUProcessIdentity] = [:]
        nextKnownUserIdentityByPID.reserveCapacity(min(pids.count, 512))

        for pid in pids {
            guard pid > 1 && pid != selfPID else { continue }
            currentPIDSet.insert(pid)
            guard let bsdInfo = inspector.readBSDInfo(pid: pid) else { continue }
            guard bsdInfo.uid == currentUID else { continue }
            guard bsdInfo.status != 5 else { continue }
            guard (bsdInfo.flags & UInt32(PROC_FLAG_INEXIT)) == 0 else { continue }

            let identity = CPUProcessIdentity(
                pid: pid,
                startTimeSec: bsdInfo.startTimeSec
            )
            let isTracked = trackedIdentities.contains(identity)

            if !isTracked && cachedExcludedIdentities.contains(identity) {
                nextExcludedIdentities.insert(identity)
                nextKnownUserIdentityByPID[pid] = identity
                continue
            }

            let metadata: CachedProcessMetadata
            if let cached = cachedProcessMetadata[identity] {
                metadata = cached
            } else {
                let executablePath = inspector.resolveExecutablePath(pid: pid)
                if !isTracked && Self.isExcludedSystemOrSimulatorPath(executablePath) {
                    nextExcludedIdentities.insert(identity)
                    nextKnownUserIdentityByPID[pid] = identity
                    continue
                }
                let displayName = Self.resolveProcessName(
                    fallbackName: bsdInfo.fallbackName,
                    executablePath: executablePath
                )
                guard !displayName.isEmpty, !Self.excludedProcessNames.contains(displayName) else {
                    continue
                }
                let bundlePath = CPUExclusions.appBundleHostPath(from: executablePath)
                let bundleDisplayName = Self.resolveBundleDisplayName(from: bundlePath)
                metadata = CachedProcessMetadata(
                    executablePath: executablePath,
                    bundlePath: bundlePath,
                    displayName: displayName,
                    bundleDisplayName: bundleDisplayName
                )
            }

            nextMetadataCache[identity] = metadata
            nextKnownUserIdentityByPID[pid] = identity

            let isKernelBG = (bsdInfo.flags & Self.procFlagExtDarwinBG) != 0
            let nowMach = mach_absolute_time()
            let totalTicks: UInt64
            let pTicks: UInt64
            let memoryMB: Double

            if let rusage = inspector.readRusage(pid: pid) {
                totalTicks = rusage.totalTicks
                pTicks = rusage.pTicks
                memoryMB = rusage.memoryMB
            } else {
                totalTicks = 0
                pTicks = 0
                memoryMB = 0
            }

            entries.append(
                RawProcessEntry(
                    identity: identity,
                    ppid: bsdInfo.ppid,
                    name: metadata.displayName,
                    executablePath: metadata.executablePath,
                    bundlePath: metadata.bundlePath,
                    totalTicks: totalTicks,
                    pTicks: pTicks,
                    memoryMB: memoryMB,
                    isKernelBG: isKernelBG,
                    sampleMachTime: nowMach
                )
            )
        }

        cachedProcessMetadata = nextMetadataCache
        cachedExcludedIdentities = nextExcludedIdentities
        knownLivePIDs = currentPIDSet
        knownUserIdentityByPID = nextKnownUserIdentityByPID
        return entries
    }

    private nonisolated static func buildProcessGroups(from samples: [CPUProcessSample]) -> [CPUProcessGroup] {
        guard !samples.isEmpty else { return [] }

        let sampleByPID = Dictionary(
            samples.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var bundleMembers: [String: [CPUProcessSample]] = [:]
        for sample in samples {
            if let bundle = sample.bundlePath {
                bundleMembers[bundle, default: []].append(sample)
            }
        }

        var bundleHostByPath: [String: CPUProcessSample] = [:]
        for (bundlePath, members) in bundleMembers {
            let mainPrefix = bundlePath + "/Contents/MacOS/"
            let best = members.min { lhs, rhs in
                let lhsMain = lhs.executablePath?.hasPrefix(mainPrefix) == true
                let rhsMain = rhs.executablePath?.hasPrefix(mainPrefix) == true
                if lhsMain != rhsMain { return lhsMain }

                let lhsParentSameBundle = sampleByPID[lhs.ppid]?.bundlePath == bundlePath
                let rhsParentSameBundle = sampleByPID[rhs.ppid]?.bundlePath == bundlePath
                if lhsParentSameBundle != rhsParentSameBundle { return !lhsParentSameBundle }

                let lhsLen = lhs.executablePath?.count ?? Int.max
                let rhsLen = rhs.executablePath?.count ?? Int.max
                if lhsLen != rhsLen { return lhsLen < rhsLen }

                return lhs.pid < rhs.pid
            }
            if let best {
                bundleHostByPath[bundlePath] = best
            }
        }

        func resolveRoot(for sample: CPUProcessSample) -> CPUProcessSample {
            var current = sample
            var visited = Set<pid_t>([sample.pid])

            while let parent = sampleByPID[current.ppid], !visited.contains(parent.pid) {
                visited.insert(parent.pid)

                let parentLower = parent.name.lowercased()
                if shellBoundaryNames.contains(parentLower) {
                    break
                }

                if (scriptWrapperNames.contains(parentLower) || parentLower.hasPrefix("python3."))
                    && current.name.lowercased() != parentLower {
                    break
                }

                if let parentBundle = parent.bundlePath {
                    if current.bundlePath == parentBundle {
                        current = parent
                        continue
                    }
                    break
                }

                current = parent
            }

            if let rootBundle = current.bundlePath,
               let host = bundleHostByPath[rootBundle] {
                let parentInMap = sampleByPID[current.ppid]
                let hasExternalParent = parentInMap != nil && parentInMap?.bundlePath != rootBundle
                if !hasExternalParent {
                    return host
                }
            }

            return current
        }

        var membersByRootID: [CPUProcessIdentity: [CPUProcessSample]] = [:]
        var rootByID: [CPUProcessIdentity: CPUProcessSample] = [:]

        for sample in samples {
            let root = resolveRoot(for: sample)
            rootByID[root.identity] = root
            membersByRootID[root.identity, default: []].append(sample)
        }

        var groups: [CPUProcessGroup] = []
        groups.reserveCapacity(rootByID.count)

        for (rootIdentity, root) in rootByID {
            let rawMembers = membersByRootID[rootIdentity] ?? [root]
            let sortedMembers = rawMembers.sorted { lhs, rhs in
                if lhs.identity == rootIdentity { return true }
                if rhs.identity == rootIdentity { return false }
                if lhs.pCoreUsage != rhs.pCoreUsage { return lhs.pCoreUsage > rhs.pCoreUsage }
                if lhs.totalCPUUsage != rhs.totalCPUUsage { return lhs.totalCPUUsage > rhs.totalCPUUsage }
                return lhs.pid < rhs.pid
            }

            let pCoreUsage = sortedMembers.reduce(0.0) { $0 + $1.pCoreUsage }
            let totalCPUUsage = sortedMembers.reduce(0.0) { $0 + $1.totalCPUUsage }
            let memoryMB = sortedMembers.reduce(0.0) { $0 + $1.memoryMB }
            let throttledCount = sortedMembers.filter(\.isKernelBG).count

            let activeMembers = sortedMembers.filter { $0.totalCPUUsage >= 0.02 }
            let basis = activeMembers.isEmpty ? sortedMembers : activeMembers
            let basisThrottled = basis.filter(\.isKernelBG).count
            let isKernelThrottled = root.isKernelBG || (basisThrottled * 2 > basis.count)

            let isBundleHost: Bool
            if let bundlePath = root.bundlePath,
               bundleHostByPath[bundlePath]?.identity == rootIdentity {
                isBundleHost = true
            } else {
                isBundleHost = false
            }

            let groupID: String
            let displayName: String
            if isBundleHost, let bundlePath = root.bundlePath {
                groupID = "bundle:\(bundlePath)"
                displayName = Self.resolveBundleDisplayName(from: bundlePath) ?? root.name
            } else {
                groupID = "proc:\(rootIdentity.id)"
                displayName = root.name
            }

            groups.append(
                CPUProcessGroup(
                    id: groupID,
                    rootIdentity: rootIdentity,
                    displayName: displayName,
                    executablePath: root.executablePath,
                    bundlePath: root.bundlePath,
                    memberIdentities: sortedMembers.map(\.identity),
                    memberSamples: sortedMembers,
                    memberCount: sortedMembers.count,
                    pCoreUsage: pCoreUsage,
                    totalCPUUsage: totalCPUUsage,
                    memoryMB: memoryMB,
                    isKernelThrottled: isKernelThrottled,
                    kernelThrottledMemberCount: throttledCount
                )
            )
        }

        groups.sort { lhs, rhs in
            let lhsPCore = lhs.pCoreUsage >= 0.05 ? lhs.pCoreUsage : 0.0
            let rhsPCore = rhs.pCoreUsage >= 0.05 ? rhs.pCoreUsage : 0.0
            if lhsPCore != rhsPCore {
                return lhsPCore > rhsPCore
            }
            if lhs.totalCPUUsage != rhs.totalCPUUsage {
                return lhs.totalCPUUsage > rhs.totalCPUUsage
            }
            if lhs.memoryMB != rhs.memoryMB {
                return lhs.memoryMB > rhs.memoryMB
            }
            return lhs.rootIdentity.pid < rhs.rootIdentity.pid
        }

        return groups
    }

    private nonisolated static func computeLagSignal(
        pCoreAverage: Double,
        frontmostRunnableRatio: Double,
        interactionJitterP95Ms: Double,
        thermalState: ProcessInfo.ThermalState
    ) -> CPULagSignal {
        if thermalState == .critical || (thermalState == .serious && pCoreAverage >= 0.55) {
            return .risk(.thermalPressure)
        }
        if interactionJitterP95Ms >= 8.0 || (interactionJitterP95Ms >= 4.0 && pCoreAverage >= 0.55) {
            return .risk(.interactionJitter)
        }
        if (frontmostRunnableRatio >= 0.20 && pCoreAverage >= 0.45)
            || (frontmostRunnableRatio >= 0.12 && pCoreAverage >= 0.55) {
            return .risk(.frontmostQueueDelay)
        }
        if pCoreAverage >= 0.85 {
            return .risk(.highPCoreLoad)
        }
        if thermalState == .serious {
            return .warn(.thermalPressure)
        }
        if interactionJitterP95Ms >= 2.5 {
            return .warn(.interactionJitter)
        }
        if frontmostRunnableRatio >= 0.10 && pCoreAverage >= 0.35 {
            return .warn(.frontmostQueueDelay)
        }
        if pCoreAverage >= 0.55 {
            return .warn(.highPCoreLoad)
        }
        return .smooth
    }

    private nonisolated static func readDeviceTreeCoreClusters(expectedCount: Int) -> [CPUCoreCluster]? {
        let cpusEntry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard cpusEntry != 0 else { return nil }
        defer { IOObjectRelease(cpusEntry) }

        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(cpusEntry, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }

        var clusterByLogicalID: [Int: CPUCoreCluster] = [:]
        var child = IOIteratorNext(iterator)
        while child != 0 {
            defer {
                IOObjectRelease(child)
                child = IOIteratorNext(iterator)
            }

            guard let cluster = readClusterType(from: child) else { continue }
            guard let logicalID = readLogicalCPUID(from: child) else { continue }
            if logicalID >= 0 && logicalID < expectedCount {
                clusterByLogicalID[logicalID] = cluster
            }
        }

        guard clusterByLogicalID.count == expectedCount else {
            return nil
        }

        return (0..<expectedCount).compactMap { clusterByLogicalID[$0] }
    }

    private nonisolated static func readClusterType(from entry: io_registry_entry_t) -> CPUCoreCluster? {
        guard let rawProp = IORegistryEntryCreateCFProperty(
            entry,
            "cluster-type" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }

        let label: String
        if let data = rawProp as? Data {
            let trimmed = data.prefix { $0 != 0 }
            label = String(decoding: trimmed, as: UTF8.self)
        } else if let str = rawProp as? String {
            label = str
        } else {
            return nil
        }

        switch label.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
        case "E":
            return .efficiency
        case "P":
            return .performance
        default:
            return nil
        }
    }

    private nonisolated static func readLogicalCPUID(from entry: io_registry_entry_t) -> Int? {
        if let logical = readIntegerProperty(from: entry, key: "logical-cpu-id") {
            return logical
        }
        return readIntegerProperty(from: entry, key: "reg")
    }

    private nonisolated static func readIntegerProperty(
        from entry: io_registry_entry_t,
        key: String
    ) -> Int? {
        guard let rawProp = IORegistryEntryCreateCFProperty(
            entry,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }

        if let number = rawProp as? NSNumber {
            return number.intValue
        }

        if let data = rawProp as? Data, data.count >= 4 {
            let value: UInt32 = data.withUnsafeBytes { raw in
                let b0 = UInt32(raw[0])
                let b1 = UInt32(raw[1]) << 8
                let b2 = UInt32(raw[2]) << 16
                let b3 = UInt32(raw[3]) << 24
                return b0 | b1 | b2 | b3
            }
            return Int(value)
        }

        return nil
    }

    fileprivate nonisolated static func listAllPIDs() -> [pid_t] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        let capacity = Int(estimatedCount) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let bufferBytes = Int32(capacity * MemoryLayout<pid_t>.stride)
        let returnedCount = proc_listallpids(&pids, bufferBytes)
        guard returnedCount > 0 else { return [] }
        let count = min(capacity, Int(returnedCount))
        return Array(pids.prefix(count))
    }

    fileprivate nonisolated static func readBSDInfo(pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let written = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard written == size else { return nil }
        return info
    }

    fileprivate nonisolated static func readProcessRusage(pid: pid_t) -> rusage_info_v6? {
        var info = rusage_info_v6()
        let status = withUnsafeMutableBytes(of: &info) { raw in
            guard let base = raw.baseAddress else { return Int32(-1) }
            return proc_pid_rusage(pid, RUSAGE_INFO_V6, base.assumingMemoryBound(to: rusage_info_t?.self))
        }
        guard status == 0 else { return nil }
        return info
    }

    fileprivate nonisolated static func resolveExecutablePath(for pid: pid_t) -> String? {
        let bufferSize = 4 * Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: bufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(bufferSize))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let path = String(decoding: bytes, as: UTF8.self)
        return path.isEmpty ? nil : path
    }

    private nonisolated static func resolveProcessName(
        fallbackName: String,
        executablePath: String?
    ) -> String {
        if let executablePath, !executablePath.isEmpty {
            let trimmed = executablePath.hasSuffix("/")
                ? executablePath.dropLast()
                : Substring(executablePath)
            if let lastSlash = trimmed.lastIndex(of: "/") {
                let tail = trimmed[trimmed.index(after: lastSlash)...]
                if !tail.isEmpty {
                    return String(tail)
                }
            } else if !trimmed.isEmpty {
                return String(trimmed)
            }
        }
        return fallbackName
    }

    private nonisolated static func resolveBundleDisplayName(from bundlePath: String?) -> String? {
        guard let bundlePath, !bundlePath.isEmpty else { return nil }
        let trimmed = bundlePath.hasSuffix("/") ? bundlePath.dropLast() : Substring(bundlePath)
        let lastComponent: Substring
        if let slash = trimmed.lastIndex(of: "/") {
            lastComponent = trimmed[trimmed.index(after: slash)...]
        } else {
            lastComponent = trimmed
        }
        guard !lastComponent.isEmpty else { return nil }
        if lastComponent.count > 4 && lastComponent.lowercased().hasSuffix(".app") {
            let base = lastComponent.dropLast(4)
            return base.isEmpty ? nil : String(base)
        }
        return String(lastComponent)
    }

    fileprivate nonisolated static func cStringFromTuple<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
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
