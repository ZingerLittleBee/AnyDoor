import AppKit
import CoreGraphics
import Darwin
import Foundation
import PluginSupport
import os

@MainActor
@Observable
final class CPUControlStore {
    private struct AutoYieldGroupState {
        let groupID: String
        let rootIdentity: CPUProcessIdentity
        let displayName: String
        let bundlePath: String?
        let throttledAt: Date
        var lowDemandSince: Date?
    }

    private(set) var topology: CPUHardwareTopology
    private(set) var snapshot: CPUSystemSnapshot
    private(set) var processGroups: [CPUProcessGroup] = []
    @ObservationIgnored private(set) var allUserProcesses: [CPUProcessSample] = []
    private(set) var detectedTools: [DetectedCPUTool] = []
    private(set) var rules: [CPURule] = []
    private(set) var autoYieldEnabled: Bool = false
    private(set) var isPausedForUserIdle: Bool = false
    private(set) var trackedThrottles: [CPUProcessIdentity: CPUTrackedThrottle] = [:]
    private(set) var systemOverriddenPIDs: Set<pid_t> = []
    private(set) var activityLog: [CPUThrottleEvent] = []
    private(set) var lastBanner: CPUActionBanner? = nil
    private(set) var lastError: String? = nil
    private(set) var isMonitoring: Bool = false
    private(set) var isBackgroundGuardianRunning: Bool = false

    var activeThrottledProcessCount: Int {
        trackedThrottles.count
    }

    var activeThrottledGroupCount: Int {
        _ = trackedThrottles.count
        return trackedIdentitiesByGroupID.count
    }

    var autoYieldThrottledGroupCount: Int {
        Set(
            trackedThrottles.values
                .filter { $0.source == .autoYield }
                .map(\.groupID)
        ).count
    }

    var processRules: [CPURule] {
        rules.filter { !$0.isConfigurableTool }
    }

    var alwaysThrottleRules: [CPURule] {
        rules.filter(\.isAlwaysThrottle)
    }

    var neverThrottleRules: [CPURule] {
        rules.filter(\.isNeverThrottle)
    }

    var toolRules: [CPURule] {
        rules.filter(\.isConfigurableTool)
    }

    var enabledRuleCount: Int {
        rules.filter(\.isEnabled).count
    }

    private let monitor: CPUTopologyMonitor
    private let throttleService: CPUThrottleService
    private let interactionProbe: CPUInteractionProbe
    private let defaults: UserDefaults
    private let throttleProcessAction: @Sendable (CPUProcessIdentity) async throws -> Bool
    private let isProcessKernelBGCheck: @Sendable (CPUProcessIdentity) -> Bool
    private let currentUIDProvider: @Sendable () -> uid_t
    private let nowProvider: @Sendable () -> Date

    private var uiPollingTask: Task<Void, Never>?
    private var guardianTask: Task<Void, Never>?
    private var monitoringConsumers: Set<String> = []
    private var undoAction: (@MainActor () async -> Void)?
    private var manuallyRestoredIdentities: Set<CPUProcessIdentity> = []
    private var systemOverriddenIdentities: Set<CPUProcessIdentity> = []
    private var autoYieldGroupStates: [String: AutoYieldGroupState] = [:]
    private var consecutiveLagHits: Int = 0
    private var lastFullScanDate: Date? = nil
    private var hasRecoveredOrphans: Bool = false
    @ObservationIgnored private var trackedIdentitiesByGroupID: [String: Set<CPUProcessIdentity>] = [:]
    @ObservationIgnored private var latestSnapshot: CPUSystemSnapshot?
    @ObservationIgnored private var latestProcessGroups: [CPUProcessGroup] = []
    @ObservationIgnored private var isWarmForProbe: Bool = false
    @ObservationIgnored private var consecutiveCoolProbeTicks: Int = 0
    @ObservationIgnored private var workspaceObserver: CPUWorkspaceObserverToken?

    private static let rulesKey = "CPUControlStore.rules"
    private static let autoYieldEnabledKey = "CPUControlStore.autoYieldEnabled"
    private static let trackedThrottlesKey = "CPUControlStore.trackedThrottles"
    private static let legacyGlobalCoreCapKey = "CPUControlStore.globalCoreCap"

    private static let uiPollIntervalMilliseconds = 1500
    private static let guardianAlwaysRuleIntervalMilliseconds = 1500
    private static let guardianFastAutoYieldIntervalMilliseconds = 2000
    private static let probeWarmupPCoreThreshold = 0.40
    private static let probeCooldownPCoreThreshold = 0.25
    private static let probeCooldownTicksRequired = 5
    private static let autoYieldPCorePrecondition = 0.55
    private static let autoYieldJitterThresholdMs = 4.0
    private static let autoYieldRunnableRatioThreshold = 0.12
    private static let autoYieldConsecutiveHitsRequired = 2
    private static let autoYieldCandidateMinPCoreUsage = 0.5
    private static let autoYieldMaxGroupsPerTick = 2
    private static let autoYieldReleaseDemandThreshold = 0.25
    private static let autoYieldReleaseLowDemandDurationSec: TimeInterval = 15.0
    private static let autoYieldReleaseCooldownSec: TimeInterval = 20.0
    private static let userIdleReleaseThresholdSec: TimeInterval = 60.0
    private static let staleScanThresholdSec: TimeInterval = 5.0
    private static let systemOverrideGraceSec: TimeInterval = 1.0
    private static let maxActivityLogCount = 30

    private static let logger = Logger(subsystem: "dev.bybee.AnyDoor", category: "CPUControlStore")

    static let shared: CPUControlStore = MainThreadIsolation.run { CPUControlStore() }

    init(
        monitor: CPUTopologyMonitor = CPUTopologyMonitor(),
        throttleService: CPUThrottleService = CPUThrottleService(),
        interactionProbe: CPUInteractionProbe = CPUInteractionProbe(),
        defaults: UserDefaults = .standard,
        throttleProcessAction: (@Sendable (CPUProcessIdentity) async throws -> Bool)? = nil,
        isProcessKernelBGCheck: @escaping @Sendable (CPUProcessIdentity) -> Bool = {
            CPUThrottleService.isProcessKernelBG(identity: $0)
        },
        currentUIDProvider: @escaping @Sendable () -> uid_t = { getuid() },
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.monitor = monitor
        self.throttleService = throttleService
        self.interactionProbe = interactionProbe
        self.defaults = defaults
        self.throttleProcessAction = throttleProcessAction ?? { identity in
            try await throttleService.throttleProcess(identity: identity)
        }
        self.isProcessKernelBGCheck = isProcessKernelBGCheck
        self.currentUIDProvider = currentUIDProvider
        self.nowProvider = nowProvider
        defaults.removeObject(forKey: Self.legacyGlobalCoreCapKey)

        let detectedTopology = CPUTopologyMonitor.readHardwareTopology()
        self.topology = detectedTopology
        self.snapshot = CPUSystemSnapshot.empty(for: detectedTopology)
        self.autoYieldEnabled = defaults.bool(forKey: Self.autoYieldEnabledKey)

        if let data = defaults.data(forKey: Self.rulesKey),
           let decoded = try? JSONDecoder().decode([CPURule].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = []
        }

        if let data = defaults.data(forKey: Self.trackedThrottlesKey),
           let decoded = try? JSONDecoder().decode([CPUTrackedThrottle].self, from: data) {
            var map: [CPUProcessIdentity: CPUTrackedThrottle] = [:]
            var groupIndex: [String: Set<CPUProcessIdentity>] = [:]
            map.reserveCapacity(decoded.count)
            for record in decoded {
                map[record.identity] = record
                groupIndex[record.groupID, default: []].insert(record.identity)
            }
            self.trackedThrottles = map
            self.trackedIdentitiesByGroupID = groupIndex
        } else {
            self.trackedThrottles = [:]
            self.trackedIdentitiesByGroupID = [:]
        }

        installWorkspaceObserver()
    }

    deinit {
        interactionProbe.stop()
    }

    func recoverOrphanedThrottlesOnLaunch() {
        guard !hasRecoveredOrphans else { return }
        hasRecoveredOrphans = true

        var sessionIdentities: [CPUProcessIdentity] = []
        var staleManualIdentities: [CPUProcessIdentity] = []
        var deadIdentities: [CPUProcessIdentity] = []
        let enabledAlwaysRules = rules.filter { $0.isEnabled && $0.isAlwaysThrottle }

        for (identity, record) in trackedThrottles {
            guard let info = CPUThrottleService.verifyIdentity(identity) else {
                deadIdentities.append(identity)
                continue
            }

            switch record.source {
            case .autoYield, .manualOnce:
                sessionIdentities.append(identity)
            case .manualRule:
                let stillBG = (info.pbi_flags & CPUThrottleService.procFlagExtDarwinBG) != 0
                if !stillBG {
                    deadIdentities.append(identity)
                } else {
                    let matchesActiveRule = enabledAlwaysRules.contains { rule in
                        guard case .alwaysThrottle(let target, let matchPath) = rule.kind else {
                            return false
                        }
                        if let normalized = normalizeRulePath(matchPath), let rootPath = record.rootPath {
                            if rootPath == normalized
                                || (normalized.lowercased().hasSuffix(".app") && rootPath.hasPrefix(normalized + "/")) {
                                return true
                            }
                        }
                        return CPUTopologyMonitor.processName(record.displayName, matchesRuleTarget: target)
                    }
                    if !matchesActiveRule {
                        staleManualIdentities.append(identity)
                    }
                }
            }
        }

        let toRestore = sessionIdentities + staleManualIdentities
        let restored = toRestore.isEmpty ? [] : CPUThrottleService.restoreIdentitiesSync(toRestore)

        for identity in deadIdentities {
            _ = removeTrackedThrottle(for: identity)
        }
        for identity in toRestore {
            _ = removeTrackedThrottle(for: identity)
        }
        for identity in restored {
            _ = removeTrackedThrottle(for: identity)
        }

        autoYieldGroupStates.removeAll()
        persistTrackedThrottles()

        if !restored.isEmpty {
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .restored,
                    source: nil,
                    targetName: L(.cpuStoreRecoveredTarget, restored.count),
                    affectedIdentities: restored,
                    processCount: restored.count,
                    reason: L(.cpuStoreReasonOrphanRecovered),
                    canRestore: false
                )
            )
        }

        reconcileLoops()
    }

    func restoreSessionThrottlesOnTerminate() {
        uiPollingTask?.cancel()
        uiPollingTask = nil
        guardianTask?.cancel()
        guardianTask = nil
        isMonitoring = false
        isBackgroundGuardianRunning = false
        isWarmForProbe = false
        consecutiveCoolProbeTicks = 0
        interactionProbe.stop()

        let sessionRecords = trackedThrottles.values.filter {
            $0.source == .autoYield || $0.source == .manualOnce
        }
        let sessionIdentities = sessionRecords.map(\.identity)

        if !sessionIdentities.isEmpty {
            _ = CPUThrottleService.restoreIdentitiesSync(sessionIdentities)
            for identity in sessionIdentities {
                _ = removeTrackedThrottle(for: identity)
            }
        }

        autoYieldGroupStates.removeAll()
        persistTrackedThrottles()
    }

    func startMonitoring(consumer: String = "default") {
        let wasEmpty = monitoringConsumers.isEmpty
        monitoringConsumers.insert(consumer)
        if wasEmpty {
            if let latestSnapshot, snapshot != latestSnapshot {
                snapshot = latestSnapshot
            }
            if !latestProcessGroups.isEmpty {
                syncProcessGroupFlags(publishToUI: true)
            }
        }
        guard wasEmpty || !isMonitoring else { return }
        reconcileLoops()
    }

    func stopMonitoring(consumer: String = "default") {
        monitoringConsumers.remove(consumer)
        guard monitoringConsumers.isEmpty else { return }
        reconcileLoops()
    }

    func refreshOnce() async {
        await performUIPollTick()
    }

    func refreshDetectedTools() async {
        detectedTools = await throttleService.detectInstalledTools()
    }

    func detectedTool(for id: CPUToolID) -> DetectedCPUTool? {
        detectedTools.first { $0.id == id }
    }

    func setAutoYieldEnabled(_ enabled: Bool) async {
        guard autoYieldEnabled != enabled else { return }
        lastError = nil
        autoYieldEnabled = enabled
        defaults.set(enabled, forKey: Self.autoYieldEnabledKey)
        consecutiveLagHits = 0

        if !enabled {
            isPausedForUserIdle = false
            isWarmForProbe = false
            consecutiveCoolProbeTicks = 0
            await releaseAllAutoYieldThrottles(
                kind: .restored,
                reason: L(.cpuStoreReasonAutoYieldDisabled)
            )
        }

        reconcileLoops()
    }

    func toggleAutoYield() async {
        await setAutoYieldEnabled(!autoYieldEnabled)
    }

    func isGroupThrottled(_ group: CPUProcessGroup) -> Bool {
        for identity in group.memberIdentities {
            if trackedThrottles[identity] != nil && !systemOverriddenIdentities.contains(identity) {
                return true
            }
        }
        if let groupIdentities = trackedIdentitiesByGroupID[group.id] {
            for identity in groupIdentities {
                if trackedThrottles[identity] != nil && !systemOverriddenIdentities.contains(identity) {
                    return true
                }
            }
        }
        return false
    }

    func throttleSource(for group: CPUProcessGroup) -> CPUThrottleSource? {
        let records = trackedRecords(for: group)
        if records.contains(where: { $0.source == .manualRule }) {
            return .manualRule
        }
        if records.contains(where: { $0.source == .manualOnce }) {
            return .manualOnce
        }
        if records.contains(where: { $0.source == .autoYield }) {
            return .autoYield
        }
        return nil
    }

    func isGroupSystemOverridden(_ group: CPUProcessGroup) -> Bool {
        if systemOverriddenIdentities.contains(group.rootIdentity)
            || systemOverriddenPIDs.contains(group.rootIdentity.pid) {
            return true
        }
        return group.memberIdentities.contains {
            systemOverriddenIdentities.contains($0) || systemOverriddenPIDs.contains($0.pid)
        }
    }

    func hasRule(forTool tool: CPUToolID) -> Bool {
        rules.contains { $0.kind == .configurableTool(tool) }
    }

    func hasAlwaysThrottleRule(target: String, matchPath: String? = nil) -> Bool {
        let normalizedTarget = normalizeRuleTarget(target)
        let normalizedPath = normalizeRulePath(matchPath)
        return rules.contains { rule in
            guard case .alwaysThrottle(let existingTarget, let existingPath) = rule.kind else {
                return false
            }
            return sameRuleTarget(
                lhsTarget: existingTarget,
                lhsPath: existingPath,
                rhsTarget: normalizedTarget,
                rhsPath: normalizedPath
            )
        }
    }

    func hasNeverThrottleRule(target: String, matchPath: String? = nil) -> Bool {
        let normalizedTarget = normalizeRuleTarget(target)
        let normalizedPath = normalizeRulePath(matchPath)
        return rules.contains { rule in
            guard case .neverThrottle(let existingTarget, let existingPath) = rule.kind else {
                return false
            }
            return sameRuleTarget(
                lhsTarget: existingTarget,
                lhsPath: existingPath,
                rhsTarget: normalizedTarget,
                rhsPath: normalizedPath
            )
        }
    }

    func hasProcessRule(target: String, matchPath: String? = nil) -> Bool {
        hasAlwaysThrottleRule(target: target, matchPath: matchPath)
            || hasNeverThrottleRule(target: target, matchPath: matchPath)
    }

    func hasAlwaysThrottleRule(for group: CPUProcessGroup) -> Bool {
        rules.contains { rule in
            guard case .alwaysThrottle(let target, let matchPath) = rule.kind else {
                return false
            }
            return CPUExclusions.group(group, matchesTarget: target, matchPath: matchPath)
        }
    }

    func hasNeverThrottleRule(for group: CPUProcessGroup) -> Bool {
        rules.contains { rule in
            guard case .neverThrottle(let target, let matchPath) = rule.kind else {
                return false
            }
            return CPUExclusions.group(group, matchesTarget: target, matchPath: matchPath)
        }
    }

    func matchingGroup(for rule: CPURule) -> CPUProcessGroup? {
        switch rule.kind {
        case .alwaysThrottle(let target, let matchPath), .neverThrottle(let target, let matchPath):
            return processGroups.first {
                CPUExclusions.group($0, matchesTarget: target, matchPath: matchPath)
            }
        case .configurableTool:
            return nil
        }
    }

    func toggleGroupThrottle(_ group: CPUProcessGroup) async {
        lastError = nil
        if isGroupThrottled(group) {
            await restoreGroup(group, recordBanner: true, reason: L(.cpuStoreReasonManualRestore))
        } else {
            await throttleGroup(group, source: .manualOnce, recordBanner: true, reason: L(.cpuStoreReasonManualThrottle))
        }
    }

    func throttleGroup(_ group: CPUProcessGroup) async {
        lastError = nil
        await throttleGroup(group, source: .manualOnce, recordBanner: true, reason: L(.cpuStoreReasonManualThrottle))
    }

    func restoreGroup(_ group: CPUProcessGroup) async {
        lastError = nil
        await restoreGroup(group, recordBanner: true, reason: L(.cpuStoreReasonManualRestore))
    }

    func yieldHeavyBackgroundGroups() async {
        lastError = nil
        let scan = await ensureRecentProcessScan()
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmostApp?.processIdentifier
        let frontmostBundlePath = frontmostApp?.bundleURL?.path
        let exclusionSnapshot = CPUExclusions.captureSnapshot(allProcesses: scan.allUserProcesses)
        let whitelistRules = neverThrottleRules

        let eligible = scan.groups.filter { group in
            guard !isGroupThrottled(group) else { return false }
            guard !isGroupSystemOverridden(group) else { return false }
            return !CPUExclusions.isAutoYieldExcluded(
                group: group,
                frontmostPID: frontmostPID,
                frontmostBundlePath: frontmostBundlePath,
                whitelistRules: whitelistRules,
                snapshot: exclusionSnapshot
            )
        }

        var candidates = eligible.filter { $0.pCoreUsage >= Self.autoYieldCandidateMinPCoreUsage }
        if candidates.isEmpty {
            candidates = eligible.filter { $0.totalCPUUsage >= 0.15 }
        }

        guard !candidates.isEmpty else {
            setBanner(
                message: L(.cpuStoreBannerNoEligibleGroups),
                commandPreview: nil,
                undo: nil
            )
            return
        }

        var throttledIdentities: [CPUProcessIdentity] = []
        var throttledGroupNames: [String] = []
        let now = Date()

        for group in candidates {
            let result = await throttleService.throttleGroup(group, allProcesses: scan.allUserProcesses)
            guard !result.affectedIdentities.isEmpty else { continue }
            registerTrackedThrottle(
                identities: result.affectedIdentities,
                source: .manualOnce,
                displayName: group.displayName,
                rootPath: group.bundlePath ?? group.executablePath,
                groupID: group.id,
                throttledAt: now
            )
            throttledIdentities.append(contentsOf: result.affectedIdentities)
            throttledGroupNames.append(group.displayName)
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .throttled,
                    source: .manualOnce,
                    targetName: group.displayName,
                    targetPath: group.bundlePath ?? group.executablePath,
                    affectedIdentities: result.affectedIdentities,
                    processCount: result.affectedIdentities.count,
                    reason: L(.cpuStoreReasonSafeBackgroundYield),
                    canRestore: true
                )
            )
        }

        guard !throttledIdentities.isEmpty else {
            setBanner(
                message: L(.cpuStoreBannerNoEligibleGroups),
                commandPreview: nil,
                undo: nil
            )
            return
        }

        persistTrackedThrottles()
        syncProcessGroupFlags()

        let batchIdentities = throttledIdentities
        let groupCount = throttledGroupNames.count
        setBanner(
            message: L(.cpuStoreBannerYieldedGroups, groupCount, batchIdentities.count),
            commandPreview: L(.cpuStorePreviewThrottlePIDs, batchIdentities.count),
            undo: { [weak self] in
                await self?.restoreIdentities(
                    batchIdentities,
                    reason: L(.cpuStoreReasonUndoBackgroundYield),
                    markManuallyRestored: true
                )
            }
        )
    }

    func restoreAllThrottledProcesses() async {
        lastError = nil
        let previousRecords = Array(trackedThrottles.values)
        let targetIdentities = Array(Set(previousRecords.map(\.identity)))
        guard !targetIdentities.isEmpty else { return }
        await restoreIdentities(
            targetIdentities,
            reason: L(.cpuStoreReasonRestoreAllThrottled),
            markManuallyRestored: true
        )

        setBanner(
            message: L(.cpuStoreBannerRestoredCount, targetIdentities.count),
            commandPreview: L(.cpuStorePreviewRestorePIDs, targetIdentities.count),
            undo: { [weak self] in
                await self?.reapplyTrackedRecords(previousRecords)
            }
        )
    }

    func addAlwaysThrottleRule(for group: CPUProcessGroup) async {
        let matchPath = group.bundlePath ?? group.executablePath
        await addAlwaysThrottleRule(target: group.displayName, matchPath: matchPath)
    }

    func addNeverThrottleRule(for group: CPUProcessGroup) async {
        let matchPath = group.bundlePath ?? group.executablePath
        await addNeverThrottleRule(target: group.displayName, matchPath: matchPath)
    }

    func addAlwaysThrottleRule(target: String, matchPath: String? = nil) async {
        lastError = nil
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = normalizeRulePath(matchPath)
        guard !trimmedTarget.isEmpty else { return }

        disableConflictingProcessRules(
            matchingTarget: trimmedTarget,
            matchPath: normalizedPath,
            keepAlwaysThrottle: true
        )

        if let existingIndex = rules.firstIndex(where: { rule in
            guard case .alwaysThrottle(let existingTarget, let existingPath) = rule.kind else {
                return false
            }
            return sameRuleTarget(
                lhsTarget: existingTarget,
                lhsPath: existingPath,
                rhsTarget: trimmedTarget,
                rhsPath: normalizedPath
            )
        }) {
            if !rules[existingIndex].isEnabled {
                await setRuleEnabled(id: rules[existingIndex].id, enabled: true)
            } else {
                _ = await enforceSingleAlwaysThrottleRule(target: trimmedTarget, matchPath: normalizedPath)
            }
            return
        }

        let newRule = CPURule(
            kind: .alwaysThrottle(target: trimmedTarget, matchPath: normalizedPath),
            isEnabled: true
        )
        rules.insert(newRule, at: 0)
        persistRules()

        clearManualRestoresAndOverrides(matchingTarget: trimmedTarget, matchPath: normalizedPath)
        let applied = await enforceSingleAlwaysThrottleRule(target: trimmedTarget, matchPath: normalizedPath)
        reconcileLoops()

        let addedID = newRule.id
        let preview = applied.isEmpty
            ? L(.cpuStorePreviewAlwaysThrottle, trimmedTarget)
            : L(.cpuStorePreviewThrottlePIDs, applied.count)
        setBanner(
            message: L(.cpuStoreBannerAddedAlwaysRule, trimmedTarget),
            commandPreview: preview,
            undo: { [weak self] in
                await self?.removeRule(id: addedID)
            }
        )
    }

    func addNeverThrottleRule(target: String, matchPath: String? = nil) async {
        lastError = nil
        let trimmedTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPath = normalizeRulePath(matchPath)
        guard !trimmedTarget.isEmpty else { return }

        let disabledConflictingAlways = disableConflictingProcessRules(
            matchingTarget: trimmedTarget,
            matchPath: normalizedPath,
            keepAlwaysThrottle: false
        )

        if let existingIndex = rules.firstIndex(where: { rule in
            guard case .neverThrottle(let existingTarget, let existingPath) = rule.kind else {
                return false
            }
            return sameRuleTarget(
                lhsTarget: existingTarget,
                lhsPath: existingPath,
                rhsTarget: trimmedTarget,
                rhsPath: normalizedPath
            )
        }) {
            if !rules[existingIndex].isEnabled {
                await setRuleEnabled(id: rules[existingIndex].id, enabled: true)
            } else {
                await restoreAutoYieldMatching(target: trimmedTarget, matchPath: normalizedPath)
            }
            if disabledConflictingAlways {
                _ = await restoreMatchingProcesses(
                    target: trimmedTarget,
                    matchPath: normalizedPath,
                    sources: [.manualRule],
                    reason: L(.cpuStoreReasonReplacedByWhitelist)
                )
            }
            reconcileLoops()
            return
        }

        let newRule = CPURule(
            kind: .neverThrottle(target: trimmedTarget, matchPath: normalizedPath),
            isEnabled: true
        )
        rules.insert(newRule, at: 0)
        persistRules()

        await restoreAutoYieldMatching(target: trimmedTarget, matchPath: normalizedPath)
        if disabledConflictingAlways {
            _ = await restoreMatchingProcesses(
                target: trimmedTarget,
                matchPath: normalizedPath,
                sources: [.manualRule],
                reason: L(.cpuStoreReasonReplacedByWhitelist)
            )
        }
        reconcileLoops()

        let addedID = newRule.id
        setBanner(
            message: L(.cpuStoreBannerAddedWhitelist, trimmedTarget),
            commandPreview: nil,
            undo: { [weak self] in
                await self?.removeRule(id: addedID)
            }
        )
    }

    func addToolRule(tool: CPUToolID, targetCores: Int) async {
        lastError = nil
        let clamped = clampCores(targetCores)

        if let existingIndex = rules.firstIndex(where: { $0.kind == .configurableTool(tool) }) {
            let previousCores = rules[existingIndex].targetCores
            let wasEnabled = rules[existingIndex].isEnabled
            if !wasEnabled {
                let currentOriginal = await throttleService.readCurrentConfiguredCores(tool: tool)
                rules[existingIndex].originalCores = currentOriginal
            }
            rules[existingIndex].isEnabled = true
            rules[existingIndex].targetCores = clamped
            persistRules()

            do {
                let cmd = try await throttleService.applyToolCores(tool: tool, cores: clamped)
                await refreshDetectedTools()
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .toolConfigured,
                        source: .manualRule,
                        targetName: tool.displayName,
                        processCount: 1,
                        reason: L(.cpuStoreReasonToolConfigured, tool.displayName, clamped),
                        canRestore: false
                    )
                )
                let ruleID = rules[existingIndex].id
                setBanner(
                    message: L(.cpuStoreBannerUpdatedTool, tool.displayName, clamped),
                    commandPreview: cmd,
                    undo: { [weak self] in
                        guard let self else { return }
                        if !wasEnabled {
                            await self.setRuleEnabled(id: ruleID, enabled: false)
                        } else if let previousCores {
                            await self.setToolRuleCores(id: ruleID, cores: previousCores)
                        }
                    }
                )
            } catch {
                recordError(error)
            }
            return
        }

        let originalCores = await throttleService.readCurrentConfiguredCores(tool: tool)
        let newRule = CPURule(
            kind: .configurableTool(tool),
            isEnabled: true,
            targetCores: clamped,
            originalCores: originalCores
        )
        rules.insert(newRule, at: 0)
        persistRules()

        do {
            let cmd = try await throttleService.applyToolCores(tool: tool, cores: clamped)
            await refreshDetectedTools()
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .toolConfigured,
                    source: .manualRule,
                    targetName: tool.displayName,
                    processCount: 1,
                    reason: L(.cpuStoreReasonToolConfigured, tool.displayName, clamped),
                    canRestore: false
                )
            )
            let addedID = newRule.id
            setBanner(
                message: L(.cpuStoreBannerConfiguredTool, tool.displayName, clamped),
                commandPreview: cmd,
                undo: { [weak self] in
                    await self?.removeRule(id: addedID)
                }
            )
        } catch {
            recordError(error)
        }
    }

    func setToolRuleCores(id: UUID, cores: Int) async {
        lastError = nil
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        guard case .configurableTool(let tool) = rules[index].kind else { return }

        let clamped = clampCores(cores)
        let previousCores = rules[index].targetCores ?? topology.totalCores
        guard clamped != rules[index].targetCores else { return }

        rules[index].targetCores = clamped
        persistRules()

        guard rules[index].isEnabled else { return }
        do {
            let cmd = try await throttleService.applyToolCores(tool: tool, cores: clamped)
            await refreshDetectedTools()
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .toolConfigured,
                    source: .manualRule,
                    targetName: tool.displayName,
                    processCount: 1,
                    reason: L(.cpuStoreReasonToolUpdated, tool.displayName, clamped),
                    canRestore: false
                )
            )
            setBanner(
                message: L(.cpuStoreBannerUpdatedTool, tool.displayName, clamped),
                commandPreview: cmd,
                undo: { [weak self] in
                    await self?.setToolRuleCores(id: id, cores: previousCores)
                }
            )
        } catch {
            recordError(error)
        }
    }

    func setRuleEnabled(id: UUID, enabled: Bool) async {
        lastError = nil
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        guard rules[index].isEnabled != enabled else { return }

        let ruleKind = rules[index].kind

        switch ruleKind {
        case .configurableTool(let tool):
            if enabled {
                let currentOriginal = await throttleService.readCurrentConfiguredCores(tool: tool)
                rules[index].originalCores = currentOriginal
                rules[index].isEnabled = true
                let targetCores = clampCores(rules[index].targetCores ?? defaultToolCores())
                rules[index].targetCores = targetCores
                persistRules()

                do {
                    let cmd = try await throttleService.applyToolCores(tool: tool, cores: targetCores)
                    await refreshDetectedTools()
                    appendActivityEvent(
                        CPUThrottleEvent(
                            kind: .toolConfigured,
                            source: .manualRule,
                            targetName: tool.displayName,
                            processCount: 1,
                            reason: L(.cpuStoreReasonToolEnabled, tool.displayName, targetCores),
                            canRestore: false
                        )
                    )
                    setBanner(
                        message: L(.cpuStoreBannerEnabledToolRule, tool.displayName, targetCores),
                        commandPreview: cmd,
                        undo: { [weak self] in
                            await self?.setRuleEnabled(id: id, enabled: false)
                        }
                    )
                } catch {
                    recordError(error)
                }
            } else {
                let savedOriginal = rules[index].originalCores
                rules[index].isEnabled = false
                persistRules()

                do {
                    let cmd = try await throttleService.restoreTool(tool: tool, originalCores: savedOriginal)
                    await refreshDetectedTools()
                    appendActivityEvent(
                        CPUThrottleEvent(
                            kind: .toolRestored,
                            source: .manualRule,
                            targetName: tool.displayName,
                            processCount: 1,
                            reason: L(.cpuStoreReasonToolRestored, tool.displayName),
                            canRestore: false
                        )
                    )
                    setBanner(
                        message: L(.cpuStoreBannerPausedToolRule, tool.displayName),
                        commandPreview: cmd,
                        undo: { [weak self] in
                            await self?.setRuleEnabled(id: id, enabled: true)
                        }
                    )
                } catch {
                    recordError(error)
                }
            }

        case .alwaysThrottle(let target, let matchPath):
            rules[index].isEnabled = enabled
            persistRules()

            if enabled {
                clearManualRestoresAndOverrides(matchingTarget: target, matchPath: matchPath)
                let applied = await enforceSingleAlwaysThrottleRule(target: target, matchPath: matchPath)
                reconcileLoops()
                let preview = applied.isEmpty ? nil : L(.cpuStorePreviewThrottlePIDs, applied.count)
                setBanner(
                    message: L(.cpuStoreBannerEnabledAlwaysRule, target),
                    commandPreview: preview,
                    undo: { [weak self] in
                        await self?.setRuleEnabled(id: id, enabled: false)
                    }
                )
            } else {
                let restored = await restoreMatchingProcesses(
                    target: target,
                    matchPath: matchPath,
                    sources: [.manualRule],
                    reason: L(.cpuStoreReasonPausedAlwaysRule)
                )
                reconcileLoops()
                let preview = restored.isEmpty ? nil : L(.cpuStorePreviewRestorePIDs, restored.count)
                setBanner(
                    message: L(.cpuStoreBannerPausedAlwaysRule, target),
                    commandPreview: preview,
                    undo: { [weak self] in
                        await self?.setRuleEnabled(id: id, enabled: true)
                    }
                )
            }

        case .neverThrottle(let target, let matchPath):
            rules[index].isEnabled = enabled
            persistRules()

            if enabled {
                await restoreAutoYieldMatching(target: target, matchPath: matchPath)
            }
            setBanner(
                message: enabled
                    ? L(.cpuStoreBannerEnabledWhitelist, target)
                    : L(.cpuStoreBannerPausedWhitelist, target),
                commandPreview: nil,
                undo: { [weak self] in
                    await self?.setRuleEnabled(id: id, enabled: !enabled)
                }
            )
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
                preview = try await throttleService.restoreTool(tool: tool, originalCores: removed.originalCores)
                await refreshDetectedTools()
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .toolRestored,
                        source: .manualRule,
                        targetName: tool.displayName,
                        processCount: 1,
                        reason: L(.cpuStoreReasonToolRemoved, tool.displayName),
                        canRestore: false
                    )
                )
            } catch {
                recordError(error)
            }

        case .alwaysThrottle(let target, let matchPath):
            let restored = await restoreMatchingProcesses(
                target: target,
                matchPath: matchPath,
                sources: [.manualRule],
                reason: L(.cpuStoreReasonRemovedAlwaysRule)
            )
            if !restored.isEmpty {
                preview = L(.cpuStorePreviewRestorePIDs, restored.count)
            }

        case .neverThrottle:
            break
        }

        reconcileLoops()

        setBanner(
            message: L(.cpuStoreBannerRemovedRule, removed.displayName),
            commandPreview: preview,
            undo: { [weak self] in
                guard let self else { return }
                let insertionIndex = min(index, self.rules.count)
                self.rules.insert(removed, at: insertionIndex)
                self.persistRules()
                if removed.isEnabled {
                    switch removed.kind {
                    case .configurableTool(let tool):
                        let cores = self.clampCores(removed.targetCores ?? self.defaultToolCores())
                        _ = try? await self.throttleService.applyToolCores(tool: tool, cores: cores)
                        await self.refreshDetectedTools()
                    case .alwaysThrottle(let target, let matchPath):
                        self.clearManualRestoresAndOverrides(matchingTarget: target, matchPath: matchPath)
                        _ = await self.enforceSingleAlwaysThrottleRule(target: target, matchPath: matchPath)
                    case .neverThrottle(let target, let matchPath):
                        await self.restoreAutoYieldMatching(target: target, matchPath: matchPath)
                    }
                }
                self.reconcileLoops()
            }
        )
    }

    func restoreAllDefaults() async {
        lastError = nil
        let previousAutoYield = autoYieldEnabled
        let previousRules = rules
        let previousRecords = Array(trackedThrottles.values)

        autoYieldEnabled = false
        isPausedForUserIdle = false
        isWarmForProbe = false
        consecutiveCoolProbeTicks = 0
        consecutiveLagHits = 0
        defaults.set(false, forKey: Self.autoYieldEnabledKey)

        for index in rules.indices {
            rules[index].isEnabled = false
        }
        persistRules()

        var restoredAnyTool = false
        for rule in previousRules {
            if case .configurableTool(let tool) = rule.kind {
                do {
                    _ = try await throttleService.restoreTool(tool: tool, originalCores: rule.originalCores)
                    restoredAnyTool = true
                    appendActivityEvent(
                        CPUThrottleEvent(
                            kind: .toolRestored,
                            source: .manualRule,
                            targetName: tool.displayName,
                            processCount: 1,
                            reason: L(.cpuStoreReasonRestoreAllDefaults),
                            canRestore: false
                        )
                    )
                } catch {
                    recordError(error)
                }
            }
        }

        if restoredAnyTool {
            await refreshDetectedTools()
        }

        let allIdentities = Array(Set(previousRecords.map(\.identity)))

        if !allIdentities.isEmpty {
            await restoreIdentities(
                allIdentities,
                reason: L(.cpuStoreReasonRestoreAllDefaults),
                markManuallyRestored: true
            )
        }

        reconcileLoops()

        setBanner(
            message: L(.cpuStoreBannerRestoredAllDefaults),
            commandPreview: nil,
            undo: { [weak self] in
                guard let self else { return }
                self.autoYieldEnabled = previousAutoYield
                self.defaults.set(previousAutoYield, forKey: Self.autoYieldEnabledKey)
                self.rules = previousRules
                self.persistRules()
                for rule in previousRules where rule.isEnabled {
                    switch rule.kind {
                    case .configurableTool(let tool):
                        let cores = self.clampCores(rule.targetCores ?? self.defaultToolCores())
                        _ = try? await self.throttleService.applyToolCores(tool: tool, cores: cores)
                    case .alwaysThrottle(let target, let matchPath):
                        self.clearManualRestoresAndOverrides(matchingTarget: target, matchPath: matchPath)
                        _ = await self.enforceSingleAlwaysThrottleRule(target: target, matchPath: matchPath)
                    case .neverThrottle:
                        break
                    }
                }
                await self.reapplyTrackedRecords(previousRecords)
                await self.refreshDetectedTools()
                self.reconcileLoops()
            }
        )
    }

    func canRestoreEvent(_ event: CPUThrottleEvent) -> Bool {
        guard event.canRestore, !event.affectedIdentities.isEmpty else {
            return false
        }
        return event.affectedIdentities.contains { trackedThrottles[$0] != nil }
    }

    func restoreFromEvent(_ event: CPUThrottleEvent) async {
        lastError = nil
        let targets = event.affectedIdentities.filter { trackedThrottles[$0] != nil }
        guard !targets.isEmpty else { return }

        await restoreIdentities(
            targets,
            reason: L(.cpuStoreReasonRestoredFromLog),
            markManuallyRestored: true
        )
        setBanner(
            message: L(.cpuStoreBannerRestoredTarget, event.targetName),
            commandPreview: L(.cpuStorePreviewRestorePIDs, targets.count),
            undo: nil
        )
    }

    func clearActivityLog() {
        activityLog.removeAll()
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

    private var hasEnabledAlwaysThrottleRules: Bool {
        rules.contains { $0.isEnabled && $0.isAlwaysThrottle }
    }

    private var needsBackgroundGuardian: Bool {
        autoYieldEnabled || hasEnabledAlwaysThrottleRules
    }

    private var needsInteractionProbe: Bool {
        !monitoringConsumers.isEmpty || (autoYieldEnabled && !isPausedForUserIdle && isWarmForProbe)
    }

    private func reconcileInteractionProbe() {
        if needsInteractionProbe {
            if !interactionProbe.isRunning {
                interactionProbe.start()
            }
        } else {
            if interactionProbe.isRunning {
                interactionProbe.stop()
            }
        }
    }

    private func updateProbeWarmth(pCoreAverage: Double) {
        if pCoreAverage >= Self.probeWarmupPCoreThreshold {
            isWarmForProbe = true
            consecutiveCoolProbeTicks = 0
        } else if isWarmForProbe {
            if pCoreAverage < Self.probeCooldownPCoreThreshold {
                consecutiveCoolProbeTicks += 1
                if consecutiveCoolProbeTicks >= Self.probeCooldownTicksRequired {
                    isWarmForProbe = false
                    consecutiveCoolProbeTicks = 0
                }
            } else {
                consecutiveCoolProbeTicks = 0
            }
        }
        reconcileInteractionProbe()
    }

    private func reconcileLoops() {
        reconcileInteractionProbe()

        if !monitoringConsumers.isEmpty {
            guardianTask?.cancel()
            guardianTask = nil
            isBackgroundGuardianRunning = false

            isMonitoring = true
            if uiPollingTask == nil {
                uiPollingTask = Task { [weak self] in
                    guard let self else { return }
                    await self.refreshDetectedTools()
                    await self.performUIPollTick()
                    while !Task.isCancelled && self.isMonitoring {
                        do {
                            try await Task.sleep(for: .milliseconds(Self.uiPollIntervalMilliseconds))
                        } catch {
                            break
                        }
                        guard !Task.isCancelled && self.isMonitoring else { break }
                        await self.performUIPollTick()
                    }
                }
            }
            return
        }

        isMonitoring = false
        uiPollingTask?.cancel()
        uiPollingTask = nil

        if needsBackgroundGuardian {
            isBackgroundGuardianRunning = true
            if guardianTask == nil {
                guardianTask = Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && !self.isMonitoring && self.needsBackgroundGuardian {
                        await self.performBackgroundGuardianTick()
                        guard !Task.isCancelled && !self.isMonitoring && self.needsBackgroundGuardian else {
                            break
                        }
                        let intervalMs = self.hasEnabledAlwaysThrottleRules
                            ? Self.guardianAlwaysRuleIntervalMilliseconds
                            : Self.guardianFastAutoYieldIntervalMilliseconds
                        do {
                            try await Task.sleep(for: .milliseconds(intervalMs))
                        } catch {
                            break
                        }
                    }
                    self.guardianTask = nil
                    self.isBackgroundGuardianRunning = false
                }
            }
        } else {
            guardianTask?.cancel()
            guardianTask = nil
            isBackgroundGuardianRunning = false
            isWarmForProbe = false
            consecutiveCoolProbeTicks = 0
            consecutiveLagHits = 0
            lastFullScanDate = nil
            reconcileInteractionProbe()
            let monitor = self.monitor
            Task {
                await monitor.resetBaseline()
            }
        }
    }

    private func performUIPollTick() async {
        let currentTopology = topology
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmostApp?.processIdentifier
        let jitter = interactionProbe.isRunning ? interactionProbe.p95JitterMs : 0.0
        let trackedBeforeScan = Set(trackedThrottles.keys)

        async let nextSnapshot = monitor.sampleFastFrontmostAndSystem(
            topology: currentTopology,
            frontmostPID: frontmostPID,
            interactionJitterP95Ms: jitter
        )
        async let nextScan = monitor.scanProcessSnapshot(
            currentUID: currentUIDProvider(),
            warmUpIfEmpty: true,
            trackedIdentities: trackedBeforeScan
        )

        let resolvedSnapshot = await nextSnapshot
        let resolvedScan = await nextScan
        lastFullScanDate = nowProvider()

        processScanResults(resolvedScan, trackedBeforeScan: trackedBeforeScan)

        if hasEnabledAlwaysThrottleRules {
            await enforceActiveAlwaysThrottleRules(using: resolvedScan)
        }

        if autoYieldEnabled {
            await evaluateAutoYield(
                snapshot: resolvedSnapshot,
                scan: resolvedScan,
                syncFlagsOnRelease: false
            )
        }

        updateProbeWarmth(pCoreAverage: resolvedSnapshot.pCoreAverage)
        latestSnapshot = resolvedSnapshot
        if snapshot != resolvedSnapshot {
            snapshot = resolvedSnapshot
        }
        syncProcessGroupFlags(publishToUI: true)
    }

    func runBackgroundGuardianTickForTesting() async {
        await performBackgroundGuardianTick()
    }

    func runFullBackgroundGuardianTickForTesting() async {
        let hasAlwaysRules = hasEnabledAlwaysThrottleRules
        let trackedBeforeScan = Set(trackedThrottles.keys)
        let scan = await monitor.scanProcessSnapshot(
            currentUID: currentUIDProvider(),
            warmUpIfEmpty: false,
            trackedIdentities: trackedBeforeScan
        )
        lastFullScanDate = nowProvider()
        processScanResults(scan, trackedBeforeScan: trackedBeforeScan)

        if hasAlwaysRules {
            await enforceActiveAlwaysThrottleRules(using: scan)
        }
        syncProcessGroupFlags(publishToUI: false)
    }

    private func performBackgroundGuardianTick() async {
        let hasAlwaysRules = hasEnabledAlwaysThrottleRules

        // Lightweight delta-PID path when UI monitoring and Auto-Yield are both off.
        // Avoids proc_pid_rusage, full group rebuilding, sorting, and untouched PID inspection.
        if !autoYieldEnabled && hasAlwaysRules {
            await performBackgroundAlwaysRuleDeltaTick()
            return
        }

        guard autoYieldEnabled || hasAlwaysRules else {
            return
        }

        if autoYieldEnabled {
            await evaluateUserIdleIfNeeded(syncFlagsOnRelease: false)
        }

        if autoYieldEnabled && !hasAlwaysRules {
            if isPausedForUserIdle {
                return
            }

            let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let jitter = interactionProbe.isRunning ? interactionProbe.p95JitterMs : 0.0
            let nextSnapshot = await monitor.sampleFastFrontmostAndSystem(
                topology: topology,
                frontmostPID: frontmostPID,
                interactionJitterP95Ms: jitter
            )
            latestSnapshot = nextSnapshot
            updateProbeWarmth(pCoreAverage: nextSnapshot.pCoreAverage)

            updateLagHitCounter(for: nextSnapshot)
            let shouldTrigger = consecutiveLagHits >= Self.autoYieldConsecutiveHitsRequired
            let hasActiveAutoYield = hasActiveAutoYieldThrottles()

            guard shouldTrigger || hasActiveAutoYield else {
                return
            }

            let trackedBeforeScan = Set(trackedThrottles.keys)
            let scan = await scanFreshProcessSnapshot(trackedIdentities: trackedBeforeScan)
            processScanResults(scan, trackedBeforeScan: trackedBeforeScan)

            await evaluateAutoYieldAntiOscillationRelease(scan: scan)
            if shouldTrigger {
                await triggerAutoYieldCandidates(snapshot: nextSnapshot, scan: scan)
            }
            syncProcessGroupFlags(publishToUI: false)
            return
        }

        var currentSnapshot = latestSnapshot ?? snapshot
        if autoYieldEnabled && !isPausedForUserIdle {
            let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let jitter = interactionProbe.isRunning ? interactionProbe.p95JitterMs : 0.0
            currentSnapshot = await monitor.sampleFastFrontmostAndSystem(
                topology: topology,
                frontmostPID: frontmostPID,
                interactionJitterP95Ms: jitter
            )
            latestSnapshot = currentSnapshot
            updateProbeWarmth(pCoreAverage: currentSnapshot.pCoreAverage)
        }

        let trackedBeforeScan = Set(trackedThrottles.keys)
        let scan = await monitor.scanProcessSnapshot(
            currentUID: currentUIDProvider(),
            warmUpIfEmpty: false,
            trackedIdentities: trackedBeforeScan
        )
        lastFullScanDate = nowProvider()
        processScanResults(scan, trackedBeforeScan: trackedBeforeScan)

        if hasAlwaysRules {
            await enforceActiveAlwaysThrottleRules(using: scan)
        }

        if autoYieldEnabled && !isPausedForUserIdle {
            updateLagHitCounter(for: currentSnapshot)
            await evaluateAutoYieldAntiOscillationRelease(scan: scan)
            if consecutiveLagHits >= Self.autoYieldConsecutiveHitsRequired {
                await triggerAutoYieldCandidates(snapshot: currentSnapshot, scan: scan)
            }
        }

        syncProcessGroupFlags(publishToUI: false)
    }

    private struct DeltaRuleAnchor {
        let source: CPUThrottleSource
        let ruleTarget: String
        let displayName: String
        let rootPath: String?
        let groupID: String
    }

    private func performBackgroundAlwaysRuleDeltaTick() async {
        let trackedBeforeScan = Set(trackedThrottles.keys)
        let watchedIdentities = manuallyRestoredIdentities.union(systemOverriddenIdentities)

        let delta = await monitor.scanProcessDelta(
            currentUID: currentUIDProvider(),
            trackedIdentities: trackedBeforeScan,
            watchedIdentities: watchedIdentities
        )

        let stateMutated = processDeltaState(delta, trackedBeforeScan: trackedBeforeScan)
        let rulesMutated = await enforceAlwaysThrottleRulesOnDelta(delta)

        if stateMutated || rulesMutated {
            persistTrackedThrottles()
        }
    }

    private func processDeltaState(
        _ delta: CPUProcessDeltaResult,
        trackedBeforeScan: Set<CPUProcessIdentity>
    ) -> Bool {
        var trackedMutated = false

        if !delta.deadWatchedIdentities.isEmpty {
            for identity in delta.deadWatchedIdentities {
                if removeTrackedThrottle(for: identity) != nil {
                    trackedMutated = true
                }
                manuallyRestoredIdentities.remove(identity)
                systemOverriddenIdentities.remove(identity)
            }
            systemOverriddenPIDs = Set(systemOverriddenIdentities.map(\.pid))
        }

        if !autoYieldGroupStates.isEmpty {
            let liveAutoYieldGroupIDs = Set(
                trackedThrottles.values
                    .filter { $0.source == .autoYield }
                    .map(\.groupID)
            )
            for groupID in Array(autoYieldGroupStates.keys) where !liveAutoYieldGroupIDs.contains(groupID) {
                autoYieldGroupStates.removeValue(forKey: groupID)
            }
        }

        let now = nowProvider()
        var newlyOverriddenByGroup: [String: (name: String, path: String?, identities: [CPUProcessIdentity])] = [:]

        for state in delta.liveTrackedStates {
            guard trackedBeforeScan.contains(state.identity),
                  let record = trackedThrottles[state.identity],
                  !state.isKernelBG else {
                continue
            }
            guard now.timeIntervalSince(record.throttledAt) >= Self.systemOverrideGraceSec else {
                continue
            }
            guard !isProcessKernelBGCheck(state.identity) else {
                continue
            }

            systemOverriddenIdentities.insert(state.identity)
            systemOverriddenPIDs.insert(state.identity.pid)
            _ = removeTrackedThrottle(for: state.identity)
            trackedMutated = true

            var entry = newlyOverriddenByGroup[record.groupID] ?? (
                name: record.displayName,
                path: record.rootPath,
                identities: []
            )
            entry.identities.append(state.identity)
            newlyOverriddenByGroup[record.groupID] = entry
        }

        for (groupID, info) in newlyOverriddenByGroup {
            let remainingInGroup = !(trackedIdentitiesByGroupID[groupID]?.isEmpty ?? true)
            if !remainingInGroup {
                autoYieldGroupStates.removeValue(forKey: groupID)
            }
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .systemOverride,
                    source: nil,
                    targetName: info.name,
                    targetPath: info.path,
                    affectedIdentities: info.identities,
                    processCount: info.identities.count,
                    reason: L(.cpuStoreReasonSystemOverride),
                    canRestore: false
                )
            )
        }

        return trackedMutated
    }

    private func enforceAlwaysThrottleRulesOnDelta(_ delta: CPUProcessDeltaResult) async -> Bool {
        guard !delta.newProcesses.isEmpty else { return false }

        let activeAlwaysRules = rules.compactMap { rule -> (target: String, matchPath: String?)? in
            guard rule.isEnabled,
                  case .alwaysThrottle(let target, let matchPath) = rule.kind else {
                return nil
            }
            return (target, matchPath)
        }
        guard !activeAlwaysRules.isEmpty else { return false }

        var trackedByPID: [pid_t: CPUTrackedThrottle] = [:]
        trackedByPID.reserveCapacity(trackedThrottles.count)
        var trackedManualRuleByBundle: [String: CPUTrackedThrottle] = [:]
        for record in trackedThrottles.values where !systemOverriddenIdentities.contains(record.identity) {
            trackedByPID[record.identity.pid] = record
            if record.source == .manualRule, record.groupID.hasPrefix("bundle:") {
                let bundlePath = String(record.groupID.dropFirst("bundle:".count))
                if trackedManualRuleByBundle[bundlePath] == nil {
                    trackedManualRuleByBundle[bundlePath] = record
                }
            }
        }

        var newByPID: [pid_t: CPUProcessDeltaProcess] = [:]
        newByPID.reserveCapacity(delta.newProcesses.count)
        for proc in delta.newProcesses {
            newByPID[proc.identity.pid] = proc
        }

        var directMatchByPID: [pid_t: DeltaRuleAnchor] = [:]
        var newlyMatchedBundleAnchors: [String: DeltaRuleAnchor] = [:]

        for proc in delta.newProcesses {
            for ruleTarget in activeAlwaysRules {
                if CPUExclusions.process(
                    name: proc.name,
                    executablePath: proc.executablePath,
                    bundlePath: proc.bundlePath,
                    bundleDisplayName: proc.bundleDisplayName,
                    matchesTarget: ruleTarget.target,
                    matchPath: ruleTarget.matchPath
                ) {
                    let displayName = proc.bundleDisplayName ?? proc.name
                    let rootPath = proc.bundlePath ?? proc.executablePath
                    let groupID = proc.bundlePath.map { "bundle:\($0)" } ?? "proc:\(proc.identity.id)"
                    let anchor = DeltaRuleAnchor(
                        source: .manualRule,
                        ruleTarget: ruleTarget.target,
                        displayName: displayName,
                        rootPath: rootPath,
                        groupID: groupID
                    )
                    directMatchByPID[proc.identity.pid] = anchor
                    if let bundlePath = proc.bundlePath, newlyMatchedBundleAnchors[bundlePath] == nil {
                        newlyMatchedBundleAnchors[bundlePath] = anchor
                    }
                    break
                }
            }
        }

        enum AnchorResolution {
            case matched(DeltaRuleAnchor)
            case adoptIfKernelBG(CPUTrackedThrottle)
            case unmatched
        }

        var memo: [pid_t: AnchorResolution] = [:]
        memo.reserveCapacity(delta.newProcesses.count)

        func resolveAnchor(for pid: pid_t, visiting: inout Set<pid_t>) -> AnchorResolution {
            if let cached = memo[pid] {
                return cached
            }
            guard let proc = newByPID[pid] else {
                return .unmatched
            }
            if let direct = directMatchByPID[pid] {
                let res = AnchorResolution.matched(direct)
                memo[pid] = res
                return res
            }
            if let bundlePath = proc.bundlePath {
                if let trackedBundle = trackedManualRuleByBundle[bundlePath] {
                    let res = AnchorResolution.matched(
                        DeltaRuleAnchor(
                            source: .manualRule,
                            ruleTarget: trackedBundle.displayName,
                            displayName: trackedBundle.displayName,
                            rootPath: trackedBundle.rootPath,
                            groupID: trackedBundle.groupID
                        )
                    )
                    memo[pid] = res
                    return res
                }
                if let newBundle = newlyMatchedBundleAnchors[bundlePath] {
                    let res = AnchorResolution.matched(newBundle)
                    memo[pid] = res
                    return res
                }
            }

            let ppid = proc.ppid
            if ppid > 1 && ppid != pid {
                if let trackedParent = trackedByPID[ppid] {
                    let res: AnchorResolution
                    if trackedParent.source == .manualRule {
                        res = .matched(
                            DeltaRuleAnchor(
                                source: .manualRule,
                                ruleTarget: trackedParent.displayName,
                                displayName: trackedParent.displayName,
                                rootPath: trackedParent.rootPath,
                                groupID: trackedParent.groupID
                            )
                        )
                    } else {
                        res = .adoptIfKernelBG(trackedParent)
                    }
                    memo[pid] = res
                    return res
                }
                if newByPID[ppid] != nil && visiting.insert(pid).inserted {
                    let parentRes = resolveAnchor(for: ppid, visiting: &visiting)
                    visiting.remove(pid)
                    memo[pid] = parentRes
                    return parentRes
                }
            }

            memo[pid] = .unmatched
            return .unmatched
        }

        let now = nowProvider()
        var anyChanged = false
        var toThrottleByGroup: [String: (anchor: DeltaRuleAnchor, processes: [CPUProcessDeltaProcess])] = [:]

        for proc in delta.newProcesses {
            guard !manuallyRestoredIdentities.contains(proc.identity),
                  !systemOverriddenIdentities.contains(proc.identity) else {
                continue
            }
            var visiting = Set<pid_t>()
            let resolution = resolveAnchor(for: proc.identity.pid, visiting: &visiting)
            switch resolution {
            case .unmatched:
                continue
            case .adoptIfKernelBG(let parentRecord):
                guard proc.isKernelBG, trackedThrottles[proc.identity] == nil else { continue }
                insertTrackedThrottle(
                    CPUTrackedThrottle(
                        identity: proc.identity,
                        source: parentRecord.source,
                        displayName: parentRecord.displayName,
                        rootPath: parentRecord.rootPath,
                        groupID: parentRecord.groupID,
                        throttledAt: now
                    )
                )
                anyChanged = true
            case .matched(let anchor):
                if proc.isKernelBG {
                    if trackedThrottles[proc.identity] == nil {
                        insertTrackedThrottle(
                            CPUTrackedThrottle(
                                identity: proc.identity,
                                source: anchor.source,
                                displayName: anchor.displayName,
                                rootPath: anchor.rootPath,
                                groupID: anchor.groupID,
                                throttledAt: now
                            )
                        )
                        anyChanged = true
                    }
                } else {
                    var bucket = toThrottleByGroup[anchor.groupID] ?? (anchor: anchor, processes: [])
                    bucket.processes.append(proc)
                    toThrottleByGroup[anchor.groupID] = bucket
                }
            }
        }

        for (_, bucket) in toThrottleByGroup {
            let ordered = bucket.processes.sorted { $0.identity.pid < $1.identity.pid }
            var affected: [CPUProcessIdentity] = []
            affected.reserveCapacity(ordered.count)

            for proc in ordered {
                if (try? await throttleProcessAction(proc.identity)) == true {
                    affected.append(proc.identity)
                }
            }

            guard !affected.isEmpty else { continue }

            registerTrackedThrottle(
                identities: affected,
                source: bucket.anchor.source,
                displayName: bucket.anchor.displayName,
                rootPath: bucket.anchor.rootPath,
                groupID: bucket.anchor.groupID,
                throttledAt: now
            )
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .throttled,
                    source: bucket.anchor.source,
                    targetName: bucket.anchor.displayName,
                    targetPath: bucket.anchor.rootPath,
                    affectedIdentities: affected,
                    processCount: affected.count,
                    reason: L(.cpuStoreReasonAlwaysRule, bucket.anchor.ruleTarget),
                    canRestore: true
                )
            )
            anyChanged = true
        }

        return anyChanged
    }

    private func scanFreshProcessSnapshot(
        trackedIdentities: Set<CPUProcessIdentity> = []
    ) async -> CPUProcessScanResult {
        let needsWarmup: Bool
        if let lastScan = lastFullScanDate {
            needsWarmup = nowProvider().timeIntervalSince(lastScan) > Self.staleScanThresholdSec
        } else {
            needsWarmup = true
        }

        if needsWarmup {
            _ = await monitor.scanProcessSnapshot(
                currentUID: currentUIDProvider(),
                warmUpIfEmpty: false,
                trackedIdentities: trackedIdentities
            )
            try? await Task.sleep(for: .milliseconds(180))
        }

        let result = await monitor.scanProcessSnapshot(
            currentUID: currentUIDProvider(),
            warmUpIfEmpty: false,
            trackedIdentities: trackedIdentities
        )
        lastFullScanDate = nowProvider()
        return result
    }

    private func ensureRecentProcessScan() async -> CPUProcessScanResult {
        if let lastScan = lastFullScanDate,
           nowProvider().timeIntervalSince(lastScan) <= Self.staleScanThresholdSec,
           !latestProcessGroups.isEmpty {
            let aliveIdentities = Set(allUserProcesses.map(\.identity))
            let alivePIDs = Set(allUserProcesses.map(\.pid))
            return CPUProcessScanResult(
                groups: latestProcessGroups,
                allUserProcesses: allUserProcesses,
                aliveUserIdentities: aliveIdentities,
                aliveUserPIDs: alivePIDs,
                sampleDurationSec: nowProvider().timeIntervalSince(lastScan)
            )
        }
        let trackedBeforeScan = Set(trackedThrottles.keys)
        let scan = await scanFreshProcessSnapshot(trackedIdentities: trackedBeforeScan)
        processScanResults(scan, trackedBeforeScan: trackedBeforeScan)
        return scan
    }

    private func processScanResults(
        _ scan: CPUProcessScanResult,
        trackedBeforeScan: Set<CPUProcessIdentity>
    ) {
        allUserProcesses = scan.allUserProcesses
        latestProcessGroups = scan.groups

        var trackedMutated = false
        let aliveIdentities = scan.aliveUserIdentities

        let deadTracked = trackedThrottles.keys.filter { !aliveIdentities.contains($0) }
        if !deadTracked.isEmpty {
            for identity in deadTracked {
                _ = removeTrackedThrottle(for: identity)
            }
            trackedMutated = true
        }

        manuallyRestoredIdentities.formIntersection(aliveIdentities)
        systemOverriddenIdentities.formIntersection(aliveIdentities)
        systemOverriddenPIDs = Set(systemOverriddenIdentities.map(\.pid))

        let liveAutoYieldGroupIDs = Set(
            trackedThrottles.values
                .filter { $0.source == .autoYield }
                .map(\.groupID)
        )
        for groupID in Array(autoYieldGroupStates.keys) where !liveAutoYieldGroupIDs.contains(groupID) {
            autoYieldGroupStates.removeValue(forKey: groupID)
        }

        let now = nowProvider()
        var newlyOverriddenByGroup: [String: (name: String, path: String?, identities: [CPUProcessIdentity])] = [:]

        for sample in scan.allUserProcesses {
            guard trackedBeforeScan.contains(sample.identity),
                  let record = trackedThrottles[sample.identity],
                  !sample.isKernelBG else {
                continue
            }
            guard now.timeIntervalSince(record.throttledAt) >= Self.systemOverrideGraceSec else {
                continue
            }
            guard !isProcessKernelBGCheck(sample.identity) else {
                continue
            }

            systemOverriddenIdentities.insert(sample.identity)
            systemOverriddenPIDs.insert(sample.identity.pid)
            _ = removeTrackedThrottle(for: sample.identity)
            trackedMutated = true

            var entry = newlyOverriddenByGroup[record.groupID] ?? (
                name: record.displayName,
                path: record.rootPath,
                identities: []
            )
            entry.identities.append(sample.identity)
            newlyOverriddenByGroup[record.groupID] = entry
        }

        for (groupID, info) in newlyOverriddenByGroup {
            let remainingInGroup = !(trackedIdentitiesByGroupID[groupID]?.isEmpty ?? true)
            if !remainingInGroup {
                autoYieldGroupStates.removeValue(forKey: groupID)
            }
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .systemOverride,
                    source: nil,
                    targetName: info.name,
                    targetPath: info.path,
                    affectedIdentities: info.identities,
                    processCount: info.identities.count,
                    reason: L(.cpuStoreReasonSystemOverride),
                    canRestore: false
                )
            )
        }

        if !trackedThrottles.isEmpty {
            for group in scan.groups {
                guard let anchor = activeTrackedAnchor(for: group) else { continue }
                for sample in group.memberSamples {
                    guard sample.isKernelBG,
                          trackedThrottles[sample.identity] == nil,
                          !manuallyRestoredIdentities.contains(sample.identity),
                          !systemOverriddenIdentities.contains(sample.identity) else {
                        continue
                    }
                    insertTrackedThrottle(
                        CPUTrackedThrottle(
                            identity: sample.identity,
                            source: anchor.source,
                            displayName: anchor.displayName,
                            rootPath: anchor.rootPath,
                            groupID: anchor.groupID,
                            throttledAt: now
                        )
                    )
                    trackedMutated = true
                }
            }
        }

        if trackedMutated {
            persistTrackedThrottles()
        }
    }

    private func evaluateAutoYield(
        snapshot: CPUSystemSnapshot,
        scan: CPUProcessScanResult,
        syncFlagsOnRelease: Bool = true
    ) async {
        await evaluateUserIdleIfNeeded(syncFlagsOnRelease: syncFlagsOnRelease)
        guard !isPausedForUserIdle else { return }

        updateLagHitCounter(for: snapshot)
        await evaluateAutoYieldAntiOscillationRelease(scan: scan)

        if consecutiveLagHits >= Self.autoYieldConsecutiveHitsRequired {
            await triggerAutoYieldCandidates(snapshot: snapshot, scan: scan)
        }
    }

    private func evaluateUserIdleIfNeeded(syncFlagsOnRelease: Bool = true) async {
        let idleSeconds = Self.readUserIdleSeconds()
        if idleSeconds >= Self.userIdleReleaseThresholdSec {
            if !isPausedForUserIdle {
                isPausedForUserIdle = true
                isWarmForProbe = false
                consecutiveCoolProbeTicks = 0
                consecutiveLagHits = 0
                reconcileInteractionProbe()
                await releaseAllAutoYieldThrottles(
                    kind: .idleReleased,
                    reason: L(.cpuStoreReasonIdleReleased),
                    syncFlags: syncFlagsOnRelease
                )
            }
        } else if isPausedForUserIdle {
            isPausedForUserIdle = false
            consecutiveLagHits = 0
            reconcileInteractionProbe()
        }
    }

    private func updateLagHitCounter(for snapshot: CPUSystemSnapshot) {
        if Self.isAutoYieldLagTriggered(snapshot) {
            consecutiveLagHits += 1
        } else {
            consecutiveLagHits = 0
        }
    }

    private static func isAutoYieldLagTriggered(_ snapshot: CPUSystemSnapshot) -> Bool {
        guard snapshot.pCoreAverage >= autoYieldPCorePrecondition else {
            return false
        }
        if snapshot.interactionJitterP95Ms >= autoYieldJitterThresholdMs {
            return true
        }
        if snapshot.frontmostRunnableRatio >= autoYieldRunnableRatioThreshold {
            return true
        }
        if snapshot.thermalState == .serious || snapshot.thermalState == .critical {
            return true
        }
        return false
    }

    private static func lagTriggerDescription(for snapshot: CPUSystemSnapshot) -> String {
        if snapshot.thermalState == .critical || snapshot.thermalState == .serious {
            return L(.cpuStoreReasonAutoYieldThermal)
        }
        if snapshot.interactionJitterP95Ms >= autoYieldJitterThresholdMs {
            return L(.cpuStoreReasonAutoYieldJitter, snapshot.interactionJitterP95Ms)
        }
        if snapshot.frontmostRunnableRatio >= autoYieldRunnableRatioThreshold {
            let pct = Int((snapshot.frontmostRunnableRatio * 100.0).rounded())
            return L(.cpuStoreReasonAutoYieldQueue, pct)
        }
        return L(.cpuStoreReasonAutoYieldContention)
    }

    private func triggerAutoYieldCandidates(
        snapshot: CPUSystemSnapshot,
        scan: CPUProcessScanResult
    ) async {
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmostApp?.processIdentifier
        let frontmostBundlePath = frontmostApp?.bundleURL?.path
        let exclusionSnapshot = CPUExclusions.captureSnapshot(allProcesses: scan.allUserProcesses)
        let whitelistRules = neverThrottleRules

        let candidates = scan.groups
            .filter { group in
                guard group.pCoreUsage >= Self.autoYieldCandidateMinPCoreUsage else { return false }
                guard !isGroupThrottled(group) else { return false }
                guard !isGroupSystemOverridden(group) else { return false }
                return !CPUExclusions.isAutoYieldExcluded(
                    group: group,
                    frontmostPID: frontmostPID,
                    frontmostBundlePath: frontmostBundlePath,
                    whitelistRules: whitelistRules,
                    snapshot: exclusionSnapshot
                )
            }
            .sorted { lhs, rhs in
                if lhs.pCoreUsage != rhs.pCoreUsage {
                    return lhs.pCoreUsage > rhs.pCoreUsage
                }
                return lhs.totalCPUUsage > rhs.totalCPUUsage
            }

        guard !candidates.isEmpty else { return }

        let now = Date()
        let reason = Self.lagTriggerDescription(for: snapshot)
        var throttledGroups = 0

        for group in candidates {
            guard throttledGroups < Self.autoYieldMaxGroupsPerTick else { break }
            let result = await throttleService.throttleGroup(group, allProcesses: scan.allUserProcesses)
            guard !result.affectedIdentities.isEmpty else { continue }

            registerTrackedThrottle(
                identities: result.affectedIdentities,
                source: .autoYield,
                displayName: group.displayName,
                rootPath: group.bundlePath ?? group.executablePath,
                groupID: group.id,
                throttledAt: now
            )
            autoYieldGroupStates[group.id] = AutoYieldGroupState(
                groupID: group.id,
                rootIdentity: group.rootIdentity,
                displayName: group.displayName,
                bundlePath: group.bundlePath,
                throttledAt: now,
                lowDemandSince: nil
            )
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .throttled,
                    source: .autoYield,
                    targetName: group.displayName,
                    targetPath: group.bundlePath ?? group.executablePath,
                    affectedIdentities: result.affectedIdentities,
                    processCount: result.affectedIdentities.count,
                    reason: reason,
                    canRestore: true
                )
            )
            throttledGroups += 1
        }

        if throttledGroups > 0 {
            persistTrackedThrottles()
        }
    }

    private func evaluateAutoYieldAntiOscillationRelease(scan: CPUProcessScanResult) async {
        guard !autoYieldGroupStates.isEmpty else { return }

        let now = Date()
        let groupByID = Dictionary(
            scan.groups.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let sampleByIdentity = Dictionary(
            scan.allUserProcesses.map { ($0.identity, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var groupsToRelease: [(groupID: String, displayName: String, path: String?, identities: [CPUProcessIdentity])] = []

        for (groupID, var state) in autoYieldGroupStates {
            let groupIdentities = trackedIdentitiesByGroupID[groupID] ?? []
            let trackedForGroup = groupIdentities.compactMap { identity -> CPUTrackedThrottle? in
                guard let record = trackedThrottles[identity], record.source == .autoYield else {
                    return nil
                }
                return record
            }
            guard !trackedForGroup.isEmpty else {
                autoYieldGroupStates.removeValue(forKey: groupID)
                continue
            }

            let groupDemand: Double
            if let liveGroup = groupByID[groupID] {
                groupDemand = liveGroup.totalCPUUsage
            } else {
                groupDemand = trackedForGroup.reduce(0.0) { partial, record in
                    partial + (sampleByIdentity[record.identity]?.totalCPUUsage ?? 0.0)
                }
            }

            if groupDemand < Self.autoYieldReleaseDemandThreshold {
                if state.lowDemandSince == nil {
                    state.lowDemandSince = now
                }
                autoYieldGroupStates[groupID] = state

                let elapsedSinceThrottle = now.timeIntervalSince(state.throttledAt)
                let elapsedLowDemand = now.timeIntervalSince(state.lowDemandSince ?? now)
                if elapsedSinceThrottle >= Self.autoYieldReleaseCooldownSec
                    && elapsedLowDemand >= Self.autoYieldReleaseLowDemandDurationSec {
                    var targetIdentities = Set(trackedForGroup.map(\.identity))
                    if let liveGroup = groupByID[groupID] {
                        for id in liveGroup.memberIdentities {
                            targetIdentities.insert(id)
                        }
                    }
                    groupsToRelease.append(
                        (
                            groupID: groupID,
                            displayName: state.displayName,
                            path: state.bundlePath ?? trackedForGroup.first?.rootPath,
                            identities: Array(targetIdentities)
                        )
                    )
                }
            } else {
                if state.lowDemandSince != nil {
                    state.lowDemandSince = nil
                    autoYieldGroupStates[groupID] = state
                }
            }
        }

        for release in groupsToRelease {
            autoYieldGroupStates.removeValue(forKey: release.groupID)
            let result = await throttleService.restoreTree(
                identities: release.identities,
                allProcesses: scan.allUserProcesses
            )
            for identity in release.identities {
                _ = removeTrackedThrottle(for: identity)
            }
            for identity in result.affectedIdentities {
                _ = removeTrackedThrottle(for: identity)
            }
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .restored,
                    source: .autoYield,
                    targetName: release.displayName,
                    targetPath: release.path,
                    affectedIdentities: result.affectedIdentities,
                    processCount: max(1, result.affectedIdentities.count),
                    reason: L(.cpuStoreReasonWorkloadIdle),
                    canRestore: false
                )
            )
        }

        if !groupsToRelease.isEmpty {
            persistTrackedThrottles()
        }
    }

    private func releaseAllAutoYieldThrottles(
        kind: CPUThrottleEventKind,
        reason: String,
        syncFlags: Bool = true
    ) async {
        let autoRecords = trackedThrottles.values.filter { $0.source == .autoYield }
        guard !autoRecords.isEmpty else {
            autoYieldGroupStates.removeAll()
            return
        }

        let grouped = Dictionary(grouping: autoRecords, by: \.groupID)
        let allIdentities = autoRecords.map(\.identity)
        let result = await throttleService.restoreTree(
            identities: allIdentities,
            allProcesses: allUserProcesses
        )

        for identity in allIdentities {
            _ = removeTrackedThrottle(for: identity)
        }
        for identity in result.affectedIdentities {
            _ = removeTrackedThrottle(for: identity)
        }
        autoYieldGroupStates.removeAll()
        persistTrackedThrottles()
        if syncFlags {
            syncProcessGroupFlags(publishToUI: !monitoringConsumers.isEmpty)
        }

        let affectedSet = Set(result.affectedIdentities)
        for (_, records) in grouped {
            guard let first = records.first else { continue }
            let groupAffected = records.map(\.identity).filter { affectedSet.contains($0) }
            let count = groupAffected.isEmpty ? records.count : groupAffected.count
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: kind,
                    source: .autoYield,
                    targetName: first.displayName,
                    targetPath: first.rootPath,
                    affectedIdentities: groupAffected,
                    processCount: count,
                    reason: reason,
                    canRestore: false
                )
            )
        }
    }

    private func enforceActiveAlwaysThrottleRules(using scan: CPUProcessScanResult) async {
        let activeAlwaysRules = rules.compactMap { rule -> (target: String, matchPath: String?)? in
            guard rule.isEnabled,
                  case .alwaysThrottle(let target, let matchPath) = rule.kind else {
                return nil
            }
            return (target, matchPath)
        }
        guard !activeAlwaysRules.isEmpty else { return }

        var anyChanged = false
        let now = Date()

        for ruleTarget in activeAlwaysRules {
            var matchedGroupMemberIDs = Set<CPUProcessIdentity>()

            for group in scan.groups {
                guard groupRootMatches(group, target: ruleTarget.target, matchPath: ruleTarget.matchPath) else {
                    continue
                }
                for id in group.memberIdentities {
                    matchedGroupMemberIDs.insert(id)
                }

                let unthrottledMembers = group.memberSamples.filter { sample in
                    !sample.isKernelBG
                        && !manuallyRestoredIdentities.contains(sample.identity)
                        && !systemOverriddenIdentities.contains(sample.identity)
                }
                guard !unthrottledMembers.isEmpty else { continue }

                let result = await throttleService.throttleGroup(group, allProcesses: scan.allUserProcesses)
                guard !result.affectedIdentities.isEmpty else { continue }

                registerTrackedThrottle(
                    identities: result.affectedIdentities,
                    source: .manualRule,
                    displayName: group.displayName,
                    rootPath: group.bundlePath ?? group.executablePath,
                    groupID: group.id,
                    throttledAt: now
                )
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .throttled,
                        source: .manualRule,
                        targetName: group.displayName,
                        targetPath: group.bundlePath ?? group.executablePath,
                        affectedIdentities: result.affectedIdentities,
                        processCount: result.affectedIdentities.count,
                        reason: L(.cpuStoreReasonAlwaysRule, ruleTarget.target),
                        canRestore: true
                    )
                )
                anyChanged = true
            }

            for sample in scan.allUserProcesses {
                guard !matchedGroupMemberIDs.contains(sample.identity) else { continue }
                guard !sample.isKernelBG,
                      !manuallyRestoredIdentities.contains(sample.identity),
                      !systemOverriddenIdentities.contains(sample.identity) else {
                    continue
                }
                guard CPUExclusions.process(sample, matchesTarget: ruleTarget.target, matchPath: ruleTarget.matchPath) else {
                    continue
                }

                let result = await throttleService.throttleTree(
                    root: sample.identity,
                    allProcesses: scan.allUserProcesses
                )
                guard !result.affectedIdentities.isEmpty else { continue }

                let groupID = sample.bundlePath.map { "bundle:\($0)" } ?? "proc:\(sample.identity.id)"
                registerTrackedThrottle(
                    identities: result.affectedIdentities,
                    source: .manualRule,
                    displayName: sample.name,
                    rootPath: sample.bundlePath ?? sample.executablePath,
                    groupID: groupID,
                    throttledAt: now
                )
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .throttled,
                        source: .manualRule,
                        targetName: sample.name,
                        targetPath: sample.bundlePath ?? sample.executablePath,
                        affectedIdentities: result.affectedIdentities,
                        processCount: result.affectedIdentities.count,
                        reason: L(.cpuStoreReasonAlwaysRule, ruleTarget.target),
                        canRestore: true
                    )
                )
                anyChanged = true
            }
        }

        if anyChanged {
            persistTrackedThrottles()
        }
    }

    private func enforceSingleAlwaysThrottleRule(
        target: String,
        matchPath: String?
    ) async -> [CPUProcessIdentity] {
        let scan = await ensureRecentProcessScan()
        var applied: [CPUProcessIdentity] = []
        var matchedGroupMemberIDs = Set<CPUProcessIdentity>()
        let now = Date()

        for group in scan.groups {
            guard groupRootMatches(group, target: target, matchPath: matchPath) else {
                continue
            }
            for id in group.memberIdentities {
                matchedGroupMemberIDs.insert(id)
            }
            let result = await throttleService.throttleGroup(group, allProcesses: scan.allUserProcesses)
            guard !result.affectedIdentities.isEmpty else { continue }

            registerTrackedThrottle(
                identities: result.affectedIdentities,
                source: .manualRule,
                displayName: group.displayName,
                rootPath: group.bundlePath ?? group.executablePath,
                groupID: group.id,
                throttledAt: now
            )
            applied.append(contentsOf: result.affectedIdentities)
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .throttled,
                    source: .manualRule,
                    targetName: group.displayName,
                    targetPath: group.bundlePath ?? group.executablePath,
                    affectedIdentities: result.affectedIdentities,
                    processCount: result.affectedIdentities.count,
                    reason: L(.cpuStoreReasonAlwaysRule, target),
                    canRestore: true
                )
            )
        }

        for sample in scan.allUserProcesses {
            guard !matchedGroupMemberIDs.contains(sample.identity) else { continue }
            guard CPUExclusions.process(sample, matchesTarget: target, matchPath: matchPath) else {
                continue
            }
            let result = await throttleService.throttleTree(
                root: sample.identity,
                allProcesses: scan.allUserProcesses
            )
            guard !result.affectedIdentities.isEmpty else { continue }

            let groupID = sample.bundlePath.map { "bundle:\($0)" } ?? "proc:\(sample.identity.id)"
            registerTrackedThrottle(
                identities: result.affectedIdentities,
                source: .manualRule,
                displayName: sample.name,
                rootPath: sample.bundlePath ?? sample.executablePath,
                groupID: groupID,
                throttledAt: now
            )
            applied.append(contentsOf: result.affectedIdentities)
            appendActivityEvent(
                CPUThrottleEvent(
                    kind: .throttled,
                    source: .manualRule,
                    targetName: sample.name,
                    targetPath: sample.bundlePath ?? sample.executablePath,
                    affectedIdentities: result.affectedIdentities,
                    processCount: result.affectedIdentities.count,
                    reason: L(.cpuStoreReasonAlwaysRule, target),
                    canRestore: true
                )
            )
        }

        if !applied.isEmpty {
            persistTrackedThrottles()
            syncProcessGroupFlags()
        }
        return applied
    }

    private func throttleGroup(
        _ group: CPUProcessGroup,
        source: CPUThrottleSource,
        recordBanner: Bool,
        reason: String
    ) async {
        for identity in group.memberIdentities {
            manuallyRestoredIdentities.remove(identity)
            systemOverriddenIdentities.remove(identity)
            systemOverriddenPIDs.remove(identity.pid)
        }

        let result = await throttleService.throttleGroup(group, allProcesses: allUserProcesses)
        guard !result.affectedIdentities.isEmpty else {
            if let failedPID = result.failedPIDs.first {
                lastError = L(.cpuStoreErrorThrottleFailed, group.displayName, Int(failedPID))
            }
            return
        }

        let now = Date()
        registerTrackedThrottle(
            identities: result.affectedIdentities,
            source: source,
            displayName: group.displayName,
            rootPath: group.bundlePath ?? group.executablePath,
            groupID: group.id,
            throttledAt: now
        )
        persistTrackedThrottles()
        syncProcessGroupFlags()

        appendActivityEvent(
            CPUThrottleEvent(
                kind: .throttled,
                source: source,
                targetName: group.displayName,
                targetPath: group.bundlePath ?? group.executablePath,
                affectedIdentities: result.affectedIdentities,
                processCount: result.affectedIdentities.count,
                reason: reason,
                canRestore: true
            )
        )

        if recordBanner {
            let affected = result.affectedIdentities
            setBanner(
                message: L(.cpuStoreBannerMovedGroup, group.displayName, affected.count),
                commandPreview: L(.cpuStorePreviewThrottlePIDs, affected.count),
                undo: { [weak self] in
                    await self?.restoreIdentities(
                        affected,
                        reason: L(.cpuStoreReasonUndoManualThrottle),
                        markManuallyRestored: true
                    )
                }
            )
        }
    }

    private func restoreGroup(
        _ group: CPUProcessGroup,
        recordBanner: Bool,
        reason: String
    ) async {
        var targets = Set(group.memberIdentities)
        for record in trackedRecords(for: group) {
            targets.insert(record.identity)
        }
        let targetList = Array(targets)
        guard !targetList.isEmpty else { return }

        let result = await throttleService.restoreTree(
            identities: targetList,
            allProcesses: allUserProcesses
        )

        for identity in targetList {
            _ = removeTrackedThrottle(for: identity)
            manuallyRestoredIdentities.insert(identity)
            systemOverriddenIdentities.remove(identity)
            systemOverriddenPIDs.remove(identity.pid)
        }
        for identity in result.affectedIdentities {
            _ = removeTrackedThrottle(for: identity)
            manuallyRestoredIdentities.insert(identity)
        }
        autoYieldGroupStates.removeValue(forKey: group.id)
        persistTrackedThrottles()
        syncProcessGroupFlags()

        let count = max(1, result.affectedIdentities.count)
        appendActivityEvent(
            CPUThrottleEvent(
                kind: .restored,
                source: .manualOnce,
                targetName: group.displayName,
                targetPath: group.bundlePath ?? group.executablePath,
                affectedIdentities: result.affectedIdentities,
                processCount: count,
                reason: reason,
                canRestore: false
            )
        )

        if recordBanner {
            setBanner(
                message: L(.cpuStoreBannerRestoredGroup, group.displayName),
                commandPreview: L(.cpuStorePreviewRestorePIDs, count),
                undo: { [weak self] in
                    await self?.throttleGroup(
                        group,
                        source: .manualOnce,
                        recordBanner: false,
                        reason: L(.cpuStoreReasonUndoRestore)
                    )
                }
            )
        }
    }

    private func restoreIdentities(
        _ identities: [CPUProcessIdentity],
        reason: String,
        markManuallyRestored: Bool
    ) async {
        guard !identities.isEmpty else { return }

        let recordsByGroup = Dictionary(
            grouping: identities.compactMap { trackedThrottles[$0] },
            by: \.groupID
        )
        let result = await throttleService.restoreTree(
            identities: identities,
            allProcesses: allUserProcesses
        )

        var affectedGroupIDs = Set<String>()
        for identity in identities {
            if let existing = removeTrackedThrottle(for: identity) {
                affectedGroupIDs.insert(existing.groupID)
            }
            if markManuallyRestored {
                manuallyRestoredIdentities.insert(identity)
            }
            systemOverriddenIdentities.remove(identity)
            systemOverriddenPIDs.remove(identity.pid)
        }
        for identity in result.affectedIdentities {
            if let existing = removeTrackedThrottle(for: identity) {
                affectedGroupIDs.insert(existing.groupID)
            }
            if markManuallyRestored {
                manuallyRestoredIdentities.insert(identity)
            }
        }
        for groupID in affectedGroupIDs {
            autoYieldGroupStates.removeValue(forKey: groupID)
        }

        persistTrackedThrottles()
        syncProcessGroupFlags()

        if recordsByGroup.isEmpty {
            if !result.affectedIdentities.isEmpty {
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .restored,
                        source: .manualOnce,
                        targetName: L(.cpuStorePreviewRestorePIDs, result.affectedIdentities.count),
                        affectedIdentities: result.affectedIdentities,
                        processCount: result.affectedIdentities.count,
                        reason: reason,
                        canRestore: false
                    )
                )
            }
        } else {
            for (_, records) in recordsByGroup {
                guard let first = records.first else { continue }
                let groupIDs = records.map(\.identity)
                appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .restored,
                        source: first.source,
                        targetName: first.displayName,
                        targetPath: first.rootPath,
                        affectedIdentities: groupIDs,
                        processCount: groupIDs.count,
                        reason: reason,
                        canRestore: false
                    )
                )
            }
        }
    }

    private func reapplyTrackedRecords(_ records: [CPUTrackedThrottle]) async {
        guard !records.isEmpty else { return }
        let now = nowProvider()
        var reappliedAny = false

        for record in records {
            manuallyRestoredIdentities.remove(record.identity)
            systemOverriddenIdentities.remove(record.identity)
            systemOverriddenPIDs.remove(record.identity.pid)
            if (try? await throttleProcessAction(record.identity)) == true {
                insertTrackedThrottle(
                    CPUTrackedThrottle(
                        identity: record.identity,
                        source: record.source,
                        displayName: record.displayName,
                        rootPath: record.rootPath,
                        groupID: record.groupID,
                        throttledAt: now
                    )
                )
                reappliedAny = true
            }
        }

        if reappliedAny {
            persistTrackedThrottles()
            syncProcessGroupFlags()
        }
    }

    private func restoreMatchingProcesses(
        target: String,
        matchPath: String?,
        sources: Set<CPUThrottleSource>,
        reason: String
    ) async -> [CPUProcessIdentity] {
        var matchingIdentities = Set<CPUProcessIdentity>()

        for record in trackedThrottles.values where sources.contains(record.source) {
            let pathMatched: Bool
            if let normalized = normalizeRulePath(matchPath), let rootPath = record.rootPath {
                pathMatched = rootPath == normalized
                    || (normalized.lowercased().hasSuffix(".app") && rootPath.hasPrefix(normalized + "/"))
            } else {
                pathMatched = false
            }
            if pathMatched || CPUTopologyMonitor.processName(record.displayName, matchesRuleTarget: target) {
                matchingIdentities.insert(record.identity)
            }
        }

        for group in latestProcessGroups where CPUExclusions.group(group, matchesTarget: target, matchPath: matchPath) {
            for id in group.memberIdentities {
                if let record = trackedThrottles[id], sources.contains(record.source) {
                    matchingIdentities.insert(id)
                }
            }
        }

        let targetList = Array(matchingIdentities)
        guard !targetList.isEmpty else { return [] }
        await restoreIdentities(targetList, reason: reason, markManuallyRestored: false)
        return targetList
    }

    private func restoreAutoYieldMatching(target: String, matchPath: String?) async {
        _ = await restoreMatchingProcesses(
            target: target,
            matchPath: matchPath,
            sources: [.autoYield],
            reason: L(.cpuStoreReasonProtectedByWhitelist)
        )
    }

    private func installWorkspaceObserver() {
        let center = NSWorkspace.shared.notificationCenter
        let observer = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            let pid = app.processIdentifier
            let bundlePath = app.bundleURL?.path
            MainThreadIsolation.run {
                self?.handleApplicationActivated(pid: pid, bundlePath: bundlePath)
            }
        }
        workspaceObserver = CPUWorkspaceObserverToken(center: center, observer: observer)
    }

    private func handleApplicationActivated(pid: pid_t, bundlePath: String?) {
        let autoRecords = trackedThrottles.values.filter { $0.source == .autoYield }
        guard !autoRecords.isEmpty else { return }

        var matchedGroupIDs = Set<String>()
        for record in autoRecords {
            if record.identity.pid == pid {
                matchedGroupIDs.insert(record.groupID)
                continue
            }
            if let bundlePath, !bundlePath.isEmpty {
                if record.groupID == "bundle:\(bundlePath)"
                    || record.rootPath == bundlePath
                    || record.rootPath?.hasPrefix(bundlePath + "/") == true {
                    matchedGroupIDs.insert(record.groupID)
                    continue
                }
            }
        }

        for group in latestProcessGroups {
            let pidMatch = group.rootIdentity.pid == pid
                || group.memberIdentities.contains(where: { $0.pid == pid })
            let bundleMatch = bundlePath != nil && !bundlePath!.isEmpty && group.bundlePath == bundlePath
            if pidMatch || bundleMatch {
                if autoRecords.contains(where: { $0.groupID == group.id || group.memberIdentities.contains($0.identity) }) {
                    matchedGroupIDs.insert(group.id)
                }
            }
        }

        guard !matchedGroupIDs.isEmpty else { return }

        var identitiesToRestore: [CPUProcessIdentity] = []
        var restoredNames: [String: (name: String, path: String?)] = [:]
        for record in autoRecords where matchedGroupIDs.contains(record.groupID) {
            identitiesToRestore.append(record.identity)
            restoredNames[record.groupID] = (record.displayName, record.rootPath)
        }
        for group in latestProcessGroups where matchedGroupIDs.contains(group.id) {
            for identity in group.memberIdentities where !identitiesToRestore.contains(identity) {
                identitiesToRestore.append(identity)
            }
        }

        for groupID in matchedGroupIDs {
            autoYieldGroupStates.removeValue(forKey: groupID)
        }
        for identity in identitiesToRestore {
            if trackedThrottles[identity]?.source == .autoYield {
                _ = removeTrackedThrottle(for: identity)
            }
        }
        persistTrackedThrottles()
        syncProcessGroupFlags(publishToUI: !monitoringConsumers.isEmpty)

        let targets = identitiesToRestore
        let names = restoredNames
        let snapshotProcesses = allUserProcesses

        Task { [weak self] in
            guard let self else { return }
            let result = await self.throttleService.restoreTree(
                identities: targets,
                allProcesses: snapshotProcesses
            )
            for identity in result.affectedIdentities {
                if self.trackedThrottles[identity]?.source == .autoYield {
                    _ = self.removeTrackedThrottle(for: identity)
                }
            }
            self.persistTrackedThrottles()
            self.syncProcessGroupFlags(publishToUI: !self.monitoringConsumers.isEmpty)

            for (_, meta) in names {
                self.appendActivityEvent(
                    CPUThrottleEvent(
                        kind: .restored,
                        source: .autoYield,
                        targetName: meta.name,
                        targetPath: meta.path,
                        affectedIdentities: result.affectedIdentities,
                        processCount: max(1, result.affectedIdentities.count),
                        reason: L(.cpuStoreReasonActivatedFrontmost),
                        canRestore: false
                    )
                )
            }
        }
    }

    private func insertTrackedThrottle(_ record: CPUTrackedThrottle) {
        if let previous = trackedThrottles[record.identity], previous.groupID != record.groupID {
            trackedIdentitiesByGroupID[previous.groupID]?.remove(record.identity)
            if trackedIdentitiesByGroupID[previous.groupID]?.isEmpty == true {
                trackedIdentitiesByGroupID.removeValue(forKey: previous.groupID)
            }
        }
        trackedThrottles[record.identity] = record
        trackedIdentitiesByGroupID[record.groupID, default: []].insert(record.identity)
    }

    @discardableResult
    private func removeTrackedThrottle(for identity: CPUProcessIdentity) -> CPUTrackedThrottle? {
        guard let removed = trackedThrottles.removeValue(forKey: identity) else {
            return nil
        }
        trackedIdentitiesByGroupID[removed.groupID]?.remove(identity)
        if trackedIdentitiesByGroupID[removed.groupID]?.isEmpty == true {
            trackedIdentitiesByGroupID.removeValue(forKey: removed.groupID)
        }
        return removed
    }

    private func registerTrackedThrottle(
        identities: [CPUProcessIdentity],
        source: CPUThrottleSource,
        displayName: String,
        rootPath: String?,
        groupID: String,
        throttledAt: Date
    ) {
        for identity in identities {
            insertTrackedThrottle(
                CPUTrackedThrottle(
                    identity: identity,
                    source: source,
                    displayName: displayName,
                    rootPath: rootPath,
                    groupID: groupID,
                    throttledAt: throttledAt
                )
            )
            manuallyRestoredIdentities.remove(identity)
            systemOverriddenIdentities.remove(identity)
            systemOverriddenPIDs.remove(identity.pid)
        }
    }

    private func activeTrackedAnchor(for group: CPUProcessGroup) -> CPUTrackedThrottle? {
        let active = trackedRecords(for: group).filter {
            !systemOverriddenIdentities.contains($0.identity)
        }
        return active.first(where: { $0.source == .manualRule })
            ?? active.first(where: { $0.source == .manualOnce })
            ?? active.first(where: { $0.source == .autoYield })
    }

    private func trackedRecords(for group: CPUProcessGroup) -> [CPUTrackedThrottle] {
        var matched: [CPUTrackedThrottle] = []
        var seen = Set<CPUProcessIdentity>()

        for identity in group.memberIdentities {
            if let record = trackedThrottles[identity], seen.insert(identity).inserted {
                matched.append(record)
            }
        }
        if let groupIdentities = trackedIdentitiesByGroupID[group.id] {
            for identity in groupIdentities {
                if let record = trackedThrottles[identity], seen.insert(identity).inserted {
                    matched.append(record)
                }
            }
        }
        return matched
    }

    private func hasActiveAutoYieldThrottles() -> Bool {
        trackedThrottles.values.contains { $0.source == .autoYield }
    }

    private func applyingTrackedFlags(to groups: [CPUProcessGroup]) -> [CPUProcessGroup] {
        var anyGroupChanged = false
        let mapped = groups.map { group -> CPUProcessGroup in
            var anyMemberChanged = false
            let updatedMembers = group.memberSamples.map { sample -> CPUProcessSample in
                let isTracked = trackedThrottles[sample.identity] != nil
                let isOverridden = systemOverriddenIdentities.contains(sample.identity)
                let nextBG: Bool
                if isOverridden {
                    nextBG = false
                } else if isTracked {
                    nextBG = true
                } else if manuallyRestoredIdentities.contains(sample.identity) {
                    nextBG = false
                } else {
                    nextBG = sample.isKernelBG
                }
                guard nextBG != sample.isKernelBG else { return sample }
                anyMemberChanged = true
                return CPUProcessSample(
                    identity: sample.identity,
                    ppid: sample.ppid,
                    name: sample.name,
                    executablePath: sample.executablePath,
                    bundlePath: sample.bundlePath,
                    pCoreUsage: sample.pCoreUsage,
                    totalCPUUsage: sample.totalCPUUsage,
                    memoryMB: sample.memoryMB,
                    isKernelBG: nextBG
                )
            }

            let throttledCount = updatedMembers.filter(\.isKernelBG).count
            let rootBG = updatedMembers.first(where: { $0.identity == group.rootIdentity })?.isKernelBG ?? false
            let activeMembers = updatedMembers.filter { $0.totalCPUUsage >= 0.02 }
            let basis = activeMembers.isEmpty ? updatedMembers : activeMembers
            let basisThrottled = basis.filter(\.isKernelBG).count
            let isKernelThrottled = rootBG || (basisThrottled * 2 > basis.count)

            if !anyMemberChanged
                && isKernelThrottled == group.isKernelThrottled
                && throttledCount == group.kernelThrottledMemberCount {
                return group
            }
            anyGroupChanged = true
            return CPUProcessGroup(
                id: group.id,
                rootIdentity: group.rootIdentity,
                displayName: group.displayName,
                executablePath: group.executablePath,
                bundlePath: group.bundlePath,
                memberIdentities: group.memberIdentities,
                memberSamples: updatedMembers,
                memberCount: group.memberCount,
                pCoreUsage: group.pCoreUsage,
                totalCPUUsage: group.totalCPUUsage,
                memoryMB: group.memoryMB,
                isKernelThrottled: isKernelThrottled,
                kernelThrottledMemberCount: throttledCount
            )
        }
        return anyGroupChanged ? mapped : groups
    }

    private func syncProcessGroupFlags(publishToUI: Bool = true) {
        guard !latestProcessGroups.isEmpty else { return }
        let updated = applyingTrackedFlags(to: latestProcessGroups)
        latestProcessGroups = updated
        guard publishToUI else { return }
        if processGroups != updated {
            processGroups = updated
        }
    }

    @discardableResult
    private func disableConflictingProcessRules(
        matchingTarget target: String,
        matchPath: String?,
        keepAlwaysThrottle: Bool
    ) -> Bool {
        var changed = false
        for index in rules.indices where rules[index].isEnabled {
            switch rules[index].kind {
            case .alwaysThrottle(let existingTarget, let existingPath) where !keepAlwaysThrottle:
                if sameRuleTarget(
                    lhsTarget: existingTarget,
                    lhsPath: existingPath,
                    rhsTarget: target,
                    rhsPath: matchPath
                ) {
                    rules[index].isEnabled = false
                    changed = true
                }
            case .neverThrottle(let existingTarget, let existingPath) where keepAlwaysThrottle:
                if sameRuleTarget(
                    lhsTarget: existingTarget,
                    lhsPath: existingPath,
                    rhsTarget: target,
                    rhsPath: matchPath
                ) {
                    rules[index].isEnabled = false
                    changed = true
                }
            default:
                break
            }
        }
        if changed {
            persistRules()
        }
        return changed
    }

    private func groupRootMatches(
        _ group: CPUProcessGroup,
        target: String,
        matchPath: String?
    ) -> Bool {
        if let normalized = normalizeRulePath(matchPath) {
            if let bundlePath = group.bundlePath,
               bundlePath == normalized || (normalized.lowercased().hasSuffix(".app") && bundlePath.hasPrefix(normalized + "/")) {
                return true
            }
            if let execPath = group.executablePath,
               execPath == normalized || (normalized.lowercased().hasSuffix(".app") && execPath.hasPrefix(normalized + "/")) {
                return true
            }
        }
        return CPUTopologyMonitor.processName(group.displayName, matchesRuleTarget: target)
    }

    private func clearManualRestoresAndOverrides(matchingTarget target: String, matchPath: String?) {
        for sample in allUserProcesses where CPUExclusions.process(sample, matchesTarget: target, matchPath: matchPath) {
            manuallyRestoredIdentities.remove(sample.identity)
            systemOverriddenIdentities.remove(sample.identity)
            systemOverriddenPIDs.remove(sample.identity.pid)
        }
        for group in latestProcessGroups where CPUExclusions.group(group, matchesTarget: target, matchPath: matchPath) {
            for identity in group.memberIdentities {
                manuallyRestoredIdentities.remove(identity)
                systemOverriddenIdentities.remove(identity)
                systemOverriddenPIDs.remove(identity.pid)
            }
        }
    }

    private func appendActivityEvent(_ event: CPUThrottleEvent) {
        activityLog.insert(event, at: 0)
        if activityLog.count > Self.maxActivityLogCount {
            activityLog.removeLast(activityLog.count - Self.maxActivityLogCount)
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

    private func defaultToolCores() -> Int {
        max(1, topology.totalCores / 2)
    }

    private func normalizeRuleTarget(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func normalizeRulePath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func sameRuleTarget(
        lhsTarget: String,
        lhsPath: String?,
        rhsTarget: String,
        rhsPath: String?
    ) -> Bool {
        if let lhsNormalizedPath = normalizeRulePath(lhsPath),
           let rhsNormalizedPath = normalizeRulePath(rhsPath) {
            return lhsNormalizedPath == rhsNormalizedPath
        }
        return normalizeRuleTarget(lhsTarget) == normalizeRuleTarget(rhsTarget)
    }

    private static func readUserIdleSeconds() -> TimeInterval {
        guard let anyEventType = CGEventType(rawValue: ~0) else {
            return 0
        }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEventType)
    }

    private func persistRules() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Self.rulesKey)
        }
    }

    private func persistTrackedThrottles() {
        let records = Array(trackedThrottles.values)
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: Self.trackedThrottlesKey)
        }
    }
}

private final class CPUWorkspaceObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let observer: NSObjectProtocol

    init(center: NotificationCenter, observer: NSObjectProtocol) {
        self.center = center
        self.observer = observer
    }

    deinit {
        center.removeObserver(observer)
    }
}
