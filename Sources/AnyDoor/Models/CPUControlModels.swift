import Darwin
import Foundation

enum CPUCoreCluster: String, Sendable, Equatable, Codable, Hashable {
    case performance
    case efficiency
}

struct CPUHardwareTopology: Sendable, Equatable {
    let brandName: String
    let totalCores: Int
    let performanceCores: Int
    let efficiencyCores: Int
    let coreClusters: [CPUCoreCluster]

    init(
        brandName: String,
        totalCores: Int,
        performanceCores: Int,
        efficiencyCores: Int,
        coreClusters: [CPUCoreCluster]? = nil
    ) {
        self.brandName = brandName
        self.totalCores = totalCores
        self.performanceCores = performanceCores
        self.efficiencyCores = efficiencyCores
        if let coreClusters, coreClusters.count == totalCores {
            self.coreClusters = coreClusters
        } else if efficiencyCores > 0 && performanceCores + efficiencyCores == totalCores {
            self.coreClusters =
                Array(repeating: .efficiency, count: efficiencyCores) +
                Array(repeating: .performance, count: performanceCores)
        } else {
            self.coreClusters = Array(repeating: .performance, count: max(1, totalCores))
        }
    }

    var hasEfficiencyCluster: Bool {
        efficiencyCores > 0
    }

    var shortSummary: String {
        if efficiencyCores > 0 {
            return "\(brandName) · \(performanceCores)P + \(efficiencyCores)E"
        }
        return "\(brandName) · \(totalCores)C"
    }
}

struct CPUCoreSample: Sendable, Equatable, Identifiable {
    let id: Int
    let cluster: CPUCoreCluster
    let clusterIndex: Int
    let label: String
    let utilization: Double
}

enum CPULagLevel: String, Sendable, Equatable, Codable {
    case smooth
    case warn
    case risk
}

enum CPULagReason: String, Sendable, Equatable, Codable {
    case none
    case highPCoreLoad
    case frontmostQueueDelay
    case interactionJitter
    case thermalPressure
}

enum CPULagSignal: Sendable, Equatable, Codable {
    case smooth
    case warn(CPULagReason)
    case risk(CPULagReason)

    var level: CPULagLevel {
        switch self {
        case .smooth:
            return .smooth
        case .warn:
            return .warn
        case .risk:
            return .risk
        }
    }

    var reason: CPULagReason {
        switch self {
        case .smooth:
            return .none
        case .warn(let reason), .risk(let reason):
            return reason
        }
    }
}

struct CPUSystemSnapshot: Sendable, Equatable {
    let cores: [CPUCoreSample]
    let pCoreAverage: Double
    let eCoreAverage: Double
    let loadAverage1m: Double
    let thermalState: ProcessInfo.ThermalState
    let frontmostRunnableRatio: Double
    let interactionJitterP95Ms: Double
    let lagSignal: CPULagSignal
    let lagLevel: CPULagLevel
    let lagReason: CPULagReason
    let headroomCores: Int

    init(
        cores: [CPUCoreSample],
        pCoreAverage: Double,
        eCoreAverage: Double,
        loadAverage1m: Double,
        thermalState: ProcessInfo.ThermalState,
        frontmostRunnableRatio: Double = 0,
        interactionJitterP95Ms: Double = 0,
        lagSignal: CPULagSignal = .smooth,
        headroomCores: Int
    ) {
        self.cores = cores
        self.pCoreAverage = pCoreAverage
        self.eCoreAverage = eCoreAverage
        self.loadAverage1m = loadAverage1m
        self.thermalState = thermalState
        self.frontmostRunnableRatio = frontmostRunnableRatio
        self.interactionJitterP95Ms = interactionJitterP95Ms
        self.lagSignal = lagSignal
        self.lagLevel = lagSignal.level
        self.lagReason = lagSignal.reason
        self.headroomCores = headroomCores
    }

    var performanceCoreSamples: [CPUCoreSample] {
        cores.filter { $0.cluster == .performance }
    }

    var efficiencyCoreSamples: [CPUCoreSample] {
        cores.filter { $0.cluster == .efficiency }
    }

    var headroomExact: Double {
        let pCount = performanceCoreSamples.count
        let count = pCount > 0 ? pCount : cores.count
        return Double(count) * max(0.0, 1.0 - pCoreAverage)
    }

    static func empty(for topology: CPUHardwareTopology) -> CPUSystemSnapshot {
        var performanceSamples: [CPUCoreSample] = []
        var efficiencySamples: [CPUCoreSample] = []
        performanceSamples.reserveCapacity(topology.performanceCores)
        efficiencySamples.reserveCapacity(topology.efficiencyCores)

        var pIndex = 0
        var eIndex = 0
        for (hwIndex, cluster) in topology.coreClusters.enumerated() {
            switch cluster {
            case .performance:
                performanceSamples.append(
                    CPUCoreSample(
                        id: hwIndex,
                        cluster: .performance,
                        clusterIndex: pIndex,
                        label: "P\(pIndex)",
                        utilization: 0
                    )
                )
                pIndex += 1
            case .efficiency:
                efficiencySamples.append(
                    CPUCoreSample(
                        id: hwIndex,
                        cluster: .efficiency,
                        clusterIndex: eIndex,
                        label: "E\(eIndex)",
                        utilization: 0
                    )
                )
                eIndex += 1
            }
        }

        return CPUSystemSnapshot(
            cores: performanceSamples + efficiencySamples,
            pCoreAverage: 0,
            eCoreAverage: 0,
            loadAverage1m: 0,
            thermalState: ProcessInfo.processInfo.thermalState,
            frontmostRunnableRatio: 0,
            interactionJitterP95Ms: 0,
            lagSignal: .smooth,
            headroomCores: topology.performanceCores
        )
    }
}

struct CPUProcessIdentity: Hashable, Codable, Sendable, Equatable, Identifiable {
    let pid: pid_t
    let startTimeSec: UInt64

    var id: String {
        "\(pid):\(startTimeSec)"
    }
}

struct CPUProcessSample: Sendable, Equatable, Identifiable {
    var id: String { identity.id }
    var pid: pid_t { identity.pid }

    let identity: CPUProcessIdentity
    let ppid: pid_t
    let name: String
    let executablePath: String?
    let bundlePath: String?
    let pCoreUsage: Double
    let totalCPUUsage: Double
    let memoryMB: Double
    let isKernelBG: Bool

    var asProcessInfo: CPUProcessInfo {
        CPUProcessInfo(
            pid: identity.pid,
            name: name,
            executablePath: executablePath ?? bundlePath,
            cpuPercent: totalCPUUsage * 100.0,
            memoryMB: memoryMB,
            isThrottled: isKernelBG
        )
    }
}

struct CPUProcessGroup: Sendable, Equatable, Identifiable {
    let id: String
    let rootIdentity: CPUProcessIdentity
    let displayName: String
    let executablePath: String?
    let bundlePath: String?
    let memberIdentities: [CPUProcessIdentity]
    let memberSamples: [CPUProcessSample]
    let memberCount: Int
    let pCoreUsage: Double
    let totalCPUUsage: Double
    let memoryMB: Double
    let isKernelThrottled: Bool
    let kernelThrottledMemberCount: Int

    var hasPartialKernelThrottle: Bool {
        kernelThrottledMemberCount > 0 && kernelThrottledMemberCount < memberCount
    }

    var asProcessInfo: CPUProcessInfo {
        CPUProcessInfo(
            pid: rootIdentity.pid,
            name: displayName,
            executablePath: executablePath ?? bundlePath,
            cpuPercent: totalCPUUsage * 100.0,
            memoryMB: memoryMB,
            isThrottled: isKernelThrottled
        )
    }

    func hasKernelOverrideDrift(trackedIdentities: Set<CPUProcessIdentity>) -> Bool {
        for sample in memberSamples where trackedIdentities.contains(sample.identity) {
            if !sample.isKernelBG {
                return true
            }
        }
        return false
    }
}

struct CPUProcessInfo: Sendable, Equatable, Identifiable {
    var id: pid_t { pid }
    let pid: pid_t
    let name: String
    let executablePath: String?
    let cpuPercent: Double
    let memoryMB: Double
    let isThrottled: Bool

    init(
        pid: pid_t,
        name: String,
        executablePath: String? = nil,
        cpuPercent: Double,
        memoryMB: Double,
        isThrottled: Bool
    ) {
        self.pid = pid
        self.name = name
        self.executablePath = executablePath
        self.cpuPercent = cpuPercent
        self.memoryMB = memoryMB
        self.isThrottled = isThrottled
    }
}

enum CPUThrottleSource: String, Codable, Sendable, Equatable, Hashable {
    case manualOnce
    case manualRule
    case autoYield
}

struct CPUPersistedThrottleRecord: Codable, Sendable, Equatable, Identifiable {
    var id: String { identity.id }

    let identity: CPUProcessIdentity
    let source: CPUThrottleSource
    let displayName: String
    let rootPath: String?
    let groupID: String
    let throttledAt: Date

    init(
        identity: CPUProcessIdentity,
        source: CPUThrottleSource,
        displayName: String,
        rootPath: String? = nil,
        groupID: String = "",
        throttledAt: Date = Date()
    ) {
        self.identity = identity
        self.source = source
        self.displayName = displayName
        self.rootPath = rootPath
        self.groupID = groupID.isEmpty ? identity.id : groupID
        self.throttledAt = throttledAt
    }
}

typealias CPUTrackedThrottle = CPUPersistedThrottleRecord

enum CPUThrottleEventKind: String, Codable, Sendable, Equatable {
    case throttled
    case restored
    case systemOverride
    case idleReleased
    case toolConfigured
    case toolRestored
}

struct CPUThrottleEvent: Codable, Sendable, Equatable, Identifiable {
    let id: UUID
    let timestamp: Date
    let kind: CPUThrottleEventKind
    let source: CPUThrottleSource?
    let targetName: String
    let targetPath: String?
    let affectedIdentities: [CPUProcessIdentity]
    let processCount: Int
    let reason: String
    let canRestore: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: CPUThrottleEventKind,
        source: CPUThrottleSource? = nil,
        targetName: String,
        targetPath: String? = nil,
        affectedIdentities: [CPUProcessIdentity] = [],
        processCount: Int = 1,
        reason: String,
        canRestore: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.source = source
        self.targetName = targetName
        self.targetPath = targetPath
        self.affectedIdentities = affectedIdentities
        self.processCount = max(processCount, affectedIdentities.count)
        self.reason = reason
        self.canRestore = canRestore
    }
}

enum CPUToolID: String, CaseIterable, Codable, Sendable, Equatable, Identifiable {
    case xcode
    case cargo
    case orbStack

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .xcode:
            return "Xcode"
        case .cargo:
            return "Cargo"
        case .orbStack:
            return "OrbStack"
        }
    }

    var configHint: String {
        switch self {
        case .xcode:
            return "defaults · IDEBuildOperationMaxNumberOfConcurrentCompileTasks"
        case .cargo:
            return "~/.cargo/config.toml · [build] jobs"
        case .orbStack:
            return "orb config set cpu"
        }
    }
}

struct DetectedCPUTool: Sendable, Equatable, Identifiable {
    let id: CPUToolID
    let displayName: String
    let configHint: String
    let currentConfiguredCores: Int?
}

enum CPURuleKind: Codable, Equatable, Sendable, Hashable {
    case alwaysThrottle(target: String, matchPath: String?)
    case neverThrottle(target: String, matchPath: String?)
    case configurableTool(CPUToolID)
}

struct CPURule: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var kind: CPURuleKind
    var isEnabled: Bool
    var targetCores: Int?
    var originalCores: Int?

    init(
        id: UUID = UUID(),
        kind: CPURuleKind,
        isEnabled: Bool = true,
        targetCores: Int? = nil,
        originalCores: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.isEnabled = isEnabled
        self.targetCores = targetCores
        self.originalCores = originalCores
    }

    var displayName: String {
        switch kind {
        case .alwaysThrottle(let target, _):
            return target
        case .neverThrottle(let target, _):
            return target
        case .configurableTool(let tool):
            return tool.displayName
        }
    }

    var matchPath: String? {
        switch kind {
        case .alwaysThrottle(_, let path), .neverThrottle(_, let path):
            return path
        case .configurableTool:
            return nil
        }
    }

    var isConfigurableTool: Bool {
        if case .configurableTool = kind {
            return true
        }
        return false
    }

    var isAlwaysThrottle: Bool {
        if case .alwaysThrottle = kind {
            return true
        }
        return false
    }

    var isNeverThrottle: Bool {
        if case .neverThrottle = kind {
            return true
        }
        return false
    }
}

struct CPUActionBanner: Sendable, Equatable, Identifiable {
    let id: UUID
    let message: String
    let commandPreview: String?
    let canUndo: Bool

    init(
        id: UUID = UUID(),
        message: String,
        commandPreview: String? = nil,
        canUndo: Bool = false
    ) {
        self.id = id
        self.message = message
        self.commandPreview = commandPreview
        self.canUndo = canUndo
    }
}
