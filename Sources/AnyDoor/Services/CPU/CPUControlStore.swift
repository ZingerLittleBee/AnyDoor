import Darwin
import Foundation
import PluginSupport
import os

@MainActor
@Observable
final class CPUControlStore {
    private(set) var topology: CPUHardwareTopology
    private(set) var snapshot: CPUSystemSnapshot
    private(set) var processes: [CPUProcessInfo] = []
    private(set) var detectedTools: [DetectedCPUTool] = []
    private(set) var globalCoreCap: Int
    private(set) var rules: [CPURule] = []
    private(set) var throttledPIDs: Set<pid_t> = []
    private(set) var lastBanner: CPUActionBanner? = nil
    private(set) var lastError: String? = nil
    private(set) var isMonitoring: Bool = false

    var isGlobalCapUnlimited: Bool {
        globalCoreCap >= topology.totalCores
    }

    var activeThrottledCount: Int {
        throttledPIDs.count
    }

    private let monitor: CPUTopologyMonitor
    private let throttleService: CPUThrottleService
    private let defaults: UserDefaults
    private var pollingTask: Task<Void, Never>?
    private var monitoringConsumers: Set<String> = []
    private var undoAction: (@MainActor () async -> Void)?
    private var manuallyRestoredPIDs: Set<pid_t> = []
    private var lastScannedAllUserProcesses: [CPUProcessInfo] = []

    private static let globalCapKey = "CPUControlStore.globalCoreCap"
    private static let rulesKey = "CPUControlStore.rules"
    private static let pollIntervalMilliseconds = 1500
    private static let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "CPUControlStore")

    static let shared: CPUControlStore = MainThreadIsolation.run { CPUControlStore() }

    init(
        monitor: CPUTopologyMonitor = CPUTopologyMonitor(),
        throttleService: CPUThrottleService = CPUThrottleService(),
        defaults: UserDefaults = .standard
    ) {
        self.monitor = monitor
        self.throttleService = throttleService
        self.defaults = defaults

        let detectedTopology = CPUTopologyMonitor.readHardwareTopology()
        self.topology = detectedTopology
        self.snapshot = CPUSystemSnapshot.empty(for: detectedTopology)

        let storedCap = defaults.integer(forKey: Self.globalCapKey)
        if storedCap >= 1 && storedCap <= detectedTopology.totalCores {
            self.globalCoreCap = storedCap
        } else {
            self.globalCoreCap = detectedTopology.totalCores
        }

        if let data = defaults.data(forKey: Self.rulesKey),
           let decoded = try? JSONDecoder().decode([CPURule].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = []
        }
    }

    func startMonitoring(consumer: String = "default") {
        let wasEmpty = monitoringConsumers.isEmpty
        monitoringConsumers.insert(consumer)
        guard wasEmpty || !isMonitoring else { return }
        isMonitoring = true
        pollingTask?.cancel()
        pollingTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshDetectedTools()
            await self.refreshOnce()
            while !Task.isCancelled && self.isMonitoring {
                do {
                    try await Task.sleep(for: .milliseconds(Self.pollIntervalMilliseconds))
                } catch {
                    break
                }
                guard !Task.isCancelled && self.isMonitoring else { break }
                await self.refreshOnce()
            }
        }
    }

    func stopMonitoring(consumer: String = "default") {
        monitoringConsumers.remove(consumer)
        guard monitoringConsumers.isEmpty else { return }
        guard isMonitoring || pollingTask != nil else { return }
        isMonitoring = false
        pollingTask?.cancel()
        pollingTask = nil
        let monitor = self.monitor
        Task {
            await monitor.resetBaseline()
        }
    }

    func refreshOnce() async {
        let currentTopology = topology
        let currentThrottled = throttledPIDs

        async let nextSnapshot = monitor.sampleSystem(topology: currentTopology)
        async let scan = monitor.scanProcesses(throttledPIDs: currentThrottled)

        let resolvedSnapshot = await nextSnapshot
        let resolvedScan = await scan

        throttledPIDs.formIntersection(resolvedScan.aliveUserPIDs)
        manuallyRestoredPIDs.formIntersection(resolvedScan.aliveUserPIDs)
        lastScannedAllUserProcesses = resolvedScan.allUserProcesses

        await enforceActiveProcessRules(using: resolvedScan.allUserProcesses)

        snapshot = resolvedSnapshot
        processes = resolvedScan.topProcesses.map { proc in
            CPUProcessInfo(
                pid: proc.pid,
                name: proc.name,
                executablePath: proc.executablePath,
                cpuPercent: proc.cpuPercent,
                memoryMB: proc.memoryMB,
                isThrottled: throttledPIDs.contains(proc.pid)
            )
        }
    }

    func refreshDetectedTools() async {
        detectedTools = await throttleService.detectInstalledTools()
    }

    func hasRule(forTool tool: CPUToolID) -> Bool {
        rules.contains { $0.kind == .configurableTool(tool) }
    }

    func hasRule(forProcessName name: String) -> Bool {
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return false }
        return rules.contains { rule in
            if case .processThrottle(let existing) = rule.kind {
                return existing.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == target
            }
            return false
        }
    }

    func matchingProcess(forRuleTarget name: String) -> CPUProcessInfo? {
        if let match = processes.first(where: { CPUTopologyMonitor.processName($0.name, matchesRuleTarget: name) }) {
            return match
        }
        return lastScannedAllUserProcesses.first(where: { CPUTopologyMonitor.processName($0.name, matchesRuleTarget: name) })
    }

    func effectiveCores(for rule: CPURule) -> Int? {
        guard case .configurableTool = rule.kind else { return nil }
        switch rule.toolCapMode {
        case .followGlobal:
            return globalCoreCap
        case .customCores(let custom):
            return clampCores(custom)
        }
    }

    func setGlobalCoreCap(_ cores: Int) async {
        let clamped = clampCores(cores)
        let previousCap = globalCoreCap
        guard clamped != previousCap else { return }

        globalCoreCap = clamped
        persistGlobalCoreCap()
        lastError = nil

        let followingTools = rules.compactMap { rule -> CPUToolID? in
            guard rule.isEnabled,
                  rule.toolCapMode == .followGlobal,
                  case .configurableTool(let tool) = rule.kind else {
                return nil
            }
            return tool
        }

        var commands: [String] = []
        for tool in followingTools {
            do {
                let cmd = try await applyOrRestoreTool(tool: tool, cores: clamped)
                commands.append(cmd)
            } catch {
                recordError(error)
            }
        }

        if !followingTools.isEmpty {
            await refreshDetectedTools()
        }

        if !commands.isEmpty {
            let capLabel = clamped >= topology.totalCores ? "Unlimited" : "\(clamped) cores"
            setBanner(
                message: "Global cap set to \(capLabel) (\(commands.count) tool(s) updated)",
                commandPreview: commands.first,
                undo: { [weak self] in
                    await self?.setGlobalCoreCap(previousCap)
                }
            )
        }
    }

    func toggleProcessThrottle(pid: pid_t) async {
        lastError = nil
        let processName = processes.first(where: { $0.pid == pid })?.name
            ?? lastScannedAllUserProcesses.first(where: { $0.pid == pid })?.name
            ?? "PID \(pid)"

        if throttledPIDs.contains(pid) {
            do {
                try await throttleService.restoreProcess(pid: pid)
                throttledPIDs.remove(pid)
                manuallyRestoredPIDs.insert(pid)
                syncProcessThrottledFlags()
                setBanner(
                    message: "Restored \(processName) to default scheduling",
                    commandPreview: "taskpolicy -B -p \(pid)",
                    undo: { [weak self] in
                        await self?.applyProcessThrottle(pid: pid, name: processName, recordBanner: false)
                    }
                )
            } catch {
                recordError(error)
            }
        } else {
            await applyProcessThrottle(pid: pid, name: processName, recordBanner: true)
        }
    }

    func throttleHighCPUProcesses() async {
        lastError = nil
        var candidates = processes.filter { !$0.isThrottled && $0.cpuPercent >= 10.0 }
        if candidates.isEmpty {
            candidates = processes.filter { !$0.isThrottled }
        }
        guard !candidates.isEmpty else { return }

        var newlyThrottled: [pid_t] = []
        for proc in candidates {
            do {
                try await throttleService.throttleProcess(pid: proc.pid)
                throttledPIDs.insert(proc.pid)
                manuallyRestoredPIDs.remove(proc.pid)
                newlyThrottled.append(proc.pid)
            } catch {
                Self.logger.debug("failed to throttle pid \(proc.pid): \(error.localizedDescription)")
            }
        }

        syncProcessThrottledFlags()

        guard !newlyThrottled.isEmpty else { return }
        let batchPIDs = newlyThrottled
        setBanner(
            message: "Moved \(batchPIDs.count) process(es) to E-cores",
            commandPreview: "taskpolicy -b -p \(batchPIDs.map(String.init).joined(separator: ","))",
            undo: { [weak self] in
                await self?.restorePIDs(batchPIDs)
            }
        )
    }

    func throttleAllHighCPU() async {
        await throttleHighCPUProcesses()
    }

    func restoreAllThrottledProcesses() async {
        lastError = nil
        let targetPIDs = Array(throttledPIDs)
        guard !targetPIDs.isEmpty else { return }

        await restorePIDs(targetPIDs)
        setBanner(
            message: "Restored \(targetPIDs.count) process(es) to default scheduling",
            commandPreview: "taskpolicy -B",
            undo: { [weak self] in
                guard let self else { return }
                for pid in targetPIDs {
                    if (try? await self.throttleService.throttleProcess(pid: pid)) != nil {
                        self.throttledPIDs.insert(pid)
                        self.manuallyRestoredPIDs.remove(pid)
                    }
                }
                self.syncProcessThrottledFlags()
            }
        )
    }

    func addToolRule(tool: CPUToolID, mode: CPUToolCapMode) async {
        lastError = nil
        let normalizedMode = normalizeToolMode(mode)

        if let existingIndex = rules.firstIndex(where: { $0.kind == .configurableTool(tool) }) {
            rules[existingIndex].isEnabled = true
            rules[existingIndex].toolCapMode = normalizedMode
            persistRules()
            let targetCores = effectiveCores(for: rules[existingIndex]) ?? globalCoreCap
            do {
                let cmd = try await applyOrRestoreTool(tool: tool, cores: targetCores)
                await refreshDetectedTools()
                setBanner(message: "Updated \(tool.displayName) rule", commandPreview: cmd, undo: nil)
            } catch {
                recordError(error)
            }
            return
        }

        let newRule = CPURule(kind: .configurableTool(tool), isEnabled: true, toolCapMode: normalizedMode)
        rules.insert(newRule, at: 0)
        persistRules()

        let targetCores = effectiveCores(for: newRule) ?? globalCoreCap
        do {
            let cmd = try await applyOrRestoreTool(tool: tool, cores: targetCores)
            await refreshDetectedTools()
            let addedID = newRule.id
            setBanner(
                message: "Added \(tool.displayName) rule",
                commandPreview: cmd,
                undo: { [weak self] in
                    await self?.removeRule(id: addedID)
                }
            )
        } catch {
            recordError(error)
        }
    }

    func addProcessRule(name: String) async {
        lastError = nil
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let existingIndex = rules.firstIndex(where: {
            if case .processThrottle(let existing) = $0.kind {
                return existing.caseInsensitiveCompare(trimmed) == .orderedSame
            }
            return false
        }) {
            if !rules[existingIndex].isEnabled {
                await setRuleEnabled(id: rules[existingIndex].id, enabled: true)
            }
            return
        }

        let newRule = CPURule(kind: .processThrottle(trimmed), isEnabled: true, toolCapMode: .followGlobal)
        rules.insert(newRule, at: 0)
        persistRules()

        let appliedPIDs = await throttleMatchingProcesses(named: trimmed)
        let addedID = newRule.id
        let preview = appliedPIDs.isEmpty
            ? "taskpolicy -b (\(trimmed))"
            : "taskpolicy -b -p \(appliedPIDs.map(String.init).joined(separator: ","))"
        setBanner(
            message: "Added E-core rule for \(trimmed)",
            commandPreview: preview,
            undo: { [weak self] in
                await self?.removeRule(id: addedID)
            }
        )
    }

    func setRuleEnabled(id: UUID, enabled: Bool) async {
        lastError = nil
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        guard rules[index].isEnabled != enabled else { return }

        rules[index].isEnabled = enabled
        let rule = rules[index]
        persistRules()

        switch rule.kind {
        case .configurableTool(let tool):
            do {
                let cmd: String
                if enabled {
                    let targetCores = effectiveCores(for: rule) ?? globalCoreCap
                    cmd = try await applyOrRestoreTool(tool: tool, cores: targetCores)
                } else {
                    cmd = try await throttleService.restoreToolDefault(tool: tool, totalCores: topology.totalCores)
                }
                await refreshDetectedTools()
                setBanner(
                    message: enabled ? "Enabled \(tool.displayName) rule" : "Paused \(tool.displayName) rule",
                    commandPreview: cmd,
                    undo: { [weak self] in
                        await self?.setRuleEnabled(id: id, enabled: !enabled)
                    }
                )
            } catch {
                recordError(error)
            }

        case .processThrottle(let processName):
            if enabled {
                let applied = await throttleMatchingProcesses(named: processName)
                let preview = applied.isEmpty ? nil : "taskpolicy -b -p \(applied.map(String.init).joined(separator: ","))"
                setBanner(
                    message: "Enabled E-core rule for \(processName)",
                    commandPreview: preview,
                    undo: { [weak self] in
                        await self?.setRuleEnabled(id: id, enabled: false)
                    }
                )
            } else {
                let restored = await restoreMatchingProcesses(named: processName)
                let preview = restored.isEmpty ? nil : "taskpolicy -B -p \(restored.map(String.init).joined(separator: ","))"
                setBanner(
                    message: "Paused E-core rule for \(processName)",
                    commandPreview: preview,
                    undo: { [weak self] in
                        await self?.setRuleEnabled(id: id, enabled: true)
                    }
                )
            }
        }
    }

    func setToolRuleMode(id: UUID, mode: CPUToolCapMode) async {
        lastError = nil
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        guard case .configurableTool(let tool) = rules[index].kind else { return }

        let normalized = normalizeToolMode(mode)
        let previousMode = rules[index].toolCapMode
        guard normalized != previousMode else { return }

        rules[index].toolCapMode = normalized
        persistRules()

        guard rules[index].isEnabled else { return }
        let targetCores = effectiveCores(for: rules[index]) ?? globalCoreCap
        do {
            let cmd = try await applyOrRestoreTool(tool: tool, cores: targetCores)
            await refreshDetectedTools()
            setBanner(
                message: "Updated \(tool.displayName) core cap",
                commandPreview: cmd,
                undo: { [weak self] in
                    await self?.setToolRuleMode(id: id, mode: previousMode)
                }
            )
        } catch {
            recordError(error)
        }
    }

    func updateRule(_ rule: CPURule) async {
        guard let existing = rules.first(where: { $0.id == rule.id }) else { return }
        if existing.toolCapMode != rule.toolCapMode {
            await setToolRuleMode(id: rule.id, mode: rule.toolCapMode)
        }
        if existing.isEnabled != rule.isEnabled {
            await setRuleEnabled(id: rule.id, enabled: rule.isEnabled)
        }
    }

    func removeRule(id: UUID) async {
        lastError = nil
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        let removed = rules.remove(at: index)
        persistRules()

        var preview: String?
        switch removed.kind {
        case .configurableTool(let tool):
            do {
                preview = try await throttleService.restoreToolDefault(tool: tool, totalCores: topology.totalCores)
                await refreshDetectedTools()
            } catch {
                recordError(error)
            }
        case .processThrottle(let processName):
            let restored = await restoreMatchingProcesses(named: processName)
            if !restored.isEmpty {
                preview = "taskpolicy -B -p \(restored.map(String.init).joined(separator: ","))"
            }
        }

        setBanner(
            message: "Removed \(removed.displayName) rule and restored default",
            commandPreview: preview,
            undo: { [weak self] in
                guard let self else { return }
                let insertionIndex = min(index, self.rules.count)
                self.rules.insert(removed, at: insertionIndex)
                self.persistRules()
                if removed.isEnabled {
                    switch removed.kind {
                    case .configurableTool(let tool):
                        let cores = self.effectiveCores(for: removed) ?? self.globalCoreCap
                        _ = try? await self.applyOrRestoreTool(tool: tool, cores: cores)
                        await self.refreshDetectedTools()
                    case .processThrottle(let processName):
                        _ = await self.throttleMatchingProcesses(named: processName)
                    }
                }
            }
        )
    }

    func restoreAllDefaults() async {
        lastError = nil
        let previousCap = globalCoreCap
        let previousRules = rules
        let previousThrottled = Array(throttledPIDs)

        globalCoreCap = topology.totalCores
        persistGlobalCoreCap()

        for index in rules.indices {
            rules[index].isEnabled = false
        }
        persistRules()

        var restoredAnyTool = false
        for rule in previousRules {
            if case .configurableTool(let tool) = rule.kind {
                do {
                    _ = try await throttleService.restoreToolDefault(tool: tool, totalCores: topology.totalCores)
                    restoredAnyTool = true
                } catch {
                    recordError(error)
                }
            }
        }

        if restoredAnyTool {
            await refreshDetectedTools()
        }

        await restorePIDs(previousThrottled)

        setBanner(
            message: "Restored all defaults",
            commandPreview: nil,
            undo: { [weak self] in
                guard let self else { return }
                self.globalCoreCap = previousCap
                self.persistGlobalCoreCap()
                self.rules = previousRules
                self.persistRules()
                for rule in previousRules where rule.isEnabled {
                    switch rule.kind {
                    case .configurableTool(let tool):
                        let cores = self.effectiveCores(for: rule) ?? previousCap
                        _ = try? await self.applyOrRestoreTool(tool: tool, cores: cores)
                    case .processThrottle(let name):
                        _ = await self.throttleMatchingProcesses(named: name)
                    }
                }
                for pid in previousThrottled {
                    if (try? await self.throttleService.throttleProcess(pid: pid)) != nil {
                        self.throttledPIDs.insert(pid)
                        self.manuallyRestoredPIDs.remove(pid)
                    }
                }
                self.syncProcessThrottledFlags()
                await self.refreshDetectedTools()
            }
        )
    }

    func undoLastAction() async {
        guard let action = undoAction else { return }
        undoAction = nil
        lastBanner = nil
        await action()
    }

    func dismissBanner() {
        lastBanner = nil
        undoAction = nil
    }

    func dismissError() {
        lastError = nil
    }

    private func applyProcessThrottle(pid: pid_t, name: String, recordBanner: Bool) async {
        do {
            try await throttleService.throttleProcess(pid: pid)
            throttledPIDs.insert(pid)
            manuallyRestoredPIDs.remove(pid)
            syncProcessThrottledFlags()
            if recordBanner {
                setBanner(
                    message: "Moved \(name) to E-cores",
                    commandPreview: "taskpolicy -b -p \(pid)",
                    undo: { [weak self] in
                        await self?.restorePIDs([pid])
                    }
                )
            }
        } catch {
            recordError(error)
        }
    }

    private func restorePIDs(_ pids: [pid_t]) async {
        for pid in pids {
            do {
                try await throttleService.restoreProcess(pid: pid)
            } catch {
                Self.logger.debug("restore pid \(pid) ignored: \(error.localizedDescription)")
            }
            throttledPIDs.remove(pid)
            manuallyRestoredPIDs.insert(pid)
        }
        syncProcessThrottledFlags()
    }

    private func enforceActiveProcessRules(using allUserProcesses: [CPUProcessInfo]) async {
        let activeTargets = rules.compactMap { rule -> String? in
            guard rule.isEnabled, case .processThrottle(let name) = rule.kind else {
                return nil
            }
            return name
        }
        guard !activeTargets.isEmpty else { return }

        for proc in allUserProcesses {
            guard !throttledPIDs.contains(proc.pid),
                  !manuallyRestoredPIDs.contains(proc.pid) else {
                continue
            }
            if activeTargets.contains(where: { CPUTopologyMonitor.processName(proc.name, matchesRuleTarget: $0) }) {
                if (try? await throttleService.throttleProcess(pid: proc.pid)) != nil {
                    throttledPIDs.insert(proc.pid)
                }
            }
        }
    }

    private func throttleMatchingProcesses(named target: String) async -> [pid_t] {
        let source = await currentProcessListForRuleMatching()
        var applied: [pid_t] = []
        for proc in source where CPUTopologyMonitor.processName(proc.name, matchesRuleTarget: target) {
            manuallyRestoredPIDs.remove(proc.pid)
            guard !throttledPIDs.contains(proc.pid) else { continue }
            if (try? await throttleService.throttleProcess(pid: proc.pid)) != nil {
                throttledPIDs.insert(proc.pid)
                applied.append(proc.pid)
            }
        }
        syncProcessThrottledFlags()
        return applied
    }

    private func restoreMatchingProcesses(named target: String) async -> [pid_t] {
        let source = await currentProcessListForRuleMatching()
        var restored: [pid_t] = []
        for proc in source where throttledPIDs.contains(proc.pid)
            && CPUTopologyMonitor.processName(proc.name, matchesRuleTarget: target) {
            _ = try? await throttleService.restoreProcess(pid: proc.pid)
            throttledPIDs.remove(proc.pid)
            manuallyRestoredPIDs.insert(proc.pid)
            restored.append(proc.pid)
        }
        syncProcessThrottledFlags()
        return restored
    }

    private func currentProcessListForRuleMatching() async -> [CPUProcessInfo] {
        if !lastScannedAllUserProcesses.isEmpty {
            return lastScannedAllUserProcesses
        }
        let scan = await monitor.scanProcesses(throttledPIDs: throttledPIDs)
        lastScannedAllUserProcesses = scan.allUserProcesses
        return scan.allUserProcesses
    }

    private func applyOrRestoreTool(tool: CPUToolID, cores: Int) async throws -> String {
        let clamped = clampCores(cores)
        if clamped >= topology.totalCores {
            return try await throttleService.restoreToolDefault(tool: tool, totalCores: topology.totalCores)
        }
        return try await throttleService.applyToolCap(tool: tool, cores: clamped)
    }

    private func syncProcessThrottledFlags() {
        processes = processes.map { proc in
            CPUProcessInfo(
                pid: proc.pid,
                name: proc.name,
                executablePath: proc.executablePath,
                cpuPercent: proc.cpuPercent,
                memoryMB: proc.memoryMB,
                isThrottled: throttledPIDs.contains(proc.pid)
            )
        }
    }

    private func setBanner(
        message: String,
        commandPreview: String?,
        undo: (@MainActor () async -> Void)?
    ) {
        undoAction = undo
        lastBanner = CPUActionBanner(
            message: message,
            commandPreview: commandPreview,
            canUndo: undo != nil
        )
    }

    private func recordError(_ error: Error) {
        let message = error.localizedDescription
        lastError = message
        Self.logger.error("CPUControlStore error: \(message)")
    }

    private func clampCores(_ cores: Int) -> Int {
        min(max(1, cores), topology.totalCores)
    }

    private func normalizeToolMode(_ mode: CPUToolCapMode) -> CPUToolCapMode {
        switch mode {
        case .followGlobal:
            return .followGlobal
        case .customCores(let value):
            return .customCores(clampCores(value))
        }
    }

    private func persistGlobalCoreCap() {
        defaults.set(globalCoreCap, forKey: Self.globalCapKey)
    }

    private func persistRules() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.rulesKey)
        }
    }
}
