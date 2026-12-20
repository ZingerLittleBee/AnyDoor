import Darwin
import Foundation

struct CPUHardwareTopology: Sendable, Equatable {
    let brandName: String
    let totalCores: Int
    let performanceCores: Int
    let efficiencyCores: Int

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

enum CPUCoreCluster: String, Sendable, Equatable, Codable {
    case performance
    case efficiency
}

struct CPUCoreSample: Sendable, Equatable, Identifiable {
    let id: Int
    let cluster: CPUCoreCluster
    let clusterIndex: Int
    let label: String
    let utilization: Double
}

enum CPULagLevel: String, Sendable, Equatable {
    case smooth
    case warn
    case risk
}

struct CPUSystemSnapshot: Sendable, Equatable {
    let cores: [CPUCoreSample]
    let pCoreAverage: Double
    let eCoreAverage: Double
    let loadAverage1m: Double
    let thermalState: ProcessInfo.ThermalState
    let lagLevel: CPULagLevel
    let headroomCores: Int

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
        var samples: [CPUCoreSample] = []
        samples.reserveCapacity(topology.totalCores)
        for index in 0..<topology.performanceCores {
            samples.append(
                CPUCoreSample(
                    id: topology.efficiencyCores + index,
                    cluster: .performance,
                    clusterIndex: index,
                    label: "P\(index)",
                    utilization: 0
                )
            )
        }
        for index in 0..<topology.efficiencyCores {
            samples.append(
                CPUCoreSample(
                    id: index,
                    cluster: .efficiency,
                    clusterIndex: index,
                    label: "E\(index)",
                    utilization: 0
                )
            )
        }
        return CPUSystemSnapshot(
            cores: samples,
            pCoreAverage: 0,
            eCoreAverage: 0,
            loadAverage1m: 0,
            thermalState: ProcessInfo.processInfo.thermalState,
            lagLevel: .smooth,
            headroomCores: topology.performanceCores
        )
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
    case configurableTool(CPUToolID)
    case processThrottle(String)
}

enum CPUToolCapMode: Codable, Equatable, Sendable, Hashable {
    case followGlobal
    case customCores(Int)
}

struct CPURule: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    var kind: CPURuleKind
    var isEnabled: Bool
    var toolCapMode: CPUToolCapMode

    init(
        id: UUID = UUID(),
        kind: CPURuleKind,
        isEnabled: Bool = true,
        toolCapMode: CPUToolCapMode = .followGlobal
    ) {
        self.id = id
        self.kind = kind
        self.isEnabled = isEnabled
        self.toolCapMode = toolCapMode
    }

    var displayName: String {
        switch kind {
        case .configurableTool(let tool):
            return tool.displayName
        case .processThrottle(let name):
            return name
        }
    }

    var isConfigurableTool: Bool {
        if case .configurableTool = kind {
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
