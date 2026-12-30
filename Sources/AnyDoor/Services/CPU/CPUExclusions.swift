import CoreAudio
import CoreGraphics
import Darwin
import Foundation

struct CPUExclusionSnapshot: Sendable, Equatable {
    let selfPID: pid_t
    let visibleWindowOwnerPIDs: Set<pid_t>
    let visibleWindowBundlePaths: Set<String>
    let eventTapPIDs: Set<pid_t>
    let activeAudioPIDs: Set<pid_t>
    let capturedAt: Date

    static func empty() -> CPUExclusionSnapshot {
        CPUExclusionSnapshot(
            selfPID: getpid(),
            visibleWindowOwnerPIDs: [],
            visibleWindowBundlePaths: [],
            eventTapPIDs: [],
            activeAudioPIDs: [],
            capturedAt: Date()
        )
    }
}

enum CPUExclusions {
    static func captureSnapshot(allProcesses: [CPUProcessSample] = []) -> CPUExclusionSnapshot {
        let selfPID = getpid()
        let processByPID = Dictionary(
            allProcesses.map { ($0.pid, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        let visiblePIDs = queryVisibleWindowOwnerPIDs()
        var visibleBundles = Set<String>()
        for pid in visiblePIDs {
            if let sample = processByPID[pid] {
                if let bundle = sample.bundlePath {
                    visibleBundles.insert(bundle)
                }
            } else if let path = resolvePIDPath(pid),
                      let bundle = appBundleHostPath(from: path) {
                visibleBundles.insert(bundle)
            }
        }

        let eventTapPIDs = queryEventTapPIDs()
        let activeAudioPIDs = queryActiveAudioPIDs()

        return CPUExclusionSnapshot(
            selfPID: selfPID,
            visibleWindowOwnerPIDs: visiblePIDs,
            visibleWindowBundlePaths: visibleBundles,
            eventTapPIDs: eventTapPIDs,
            activeAudioPIDs: activeAudioPIDs,
            capturedAt: Date()
        )
    }

    static func isProtectedSystemPath(_ path: String?) -> Bool {
        guard let path, !path.isEmpty else { return false }
        if path.hasPrefix("/System/") {
            return true
        }
        if path.hasPrefix("/usr/") && !path.hasPrefix("/usr/local/") {
            return true
        }
        if path.hasPrefix("/Library/Developer/CoreSimulator/") || path.contains("/CoreSimulator/") {
            return true
        }
        if path.contains("com.apple.Virtualization.VirtualMachine") {
            return true
        }
        return false
    }

    static func isProtectedProcessName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "com.apple.Virtualization.VirtualMachine"
            || trimmed.contains("Virtualization.VirtualMachine")
            || trimmed == "kernel_task"
            || trimmed == "WindowServer" {
            return true
        }
        return false
    }

    static func isAutoYieldExcluded(
        group: CPUProcessGroup,
        frontmostPID: pid_t?,
        frontmostBundlePath: String?,
        whitelistRules: [CPURule],
        snapshot: CPUExclusionSnapshot
    ) -> Bool {
        let memberPIDs = Set(group.memberIdentities.map(\.pid))

        if group.rootIdentity.pid == snapshot.selfPID || memberPIDs.contains(snapshot.selfPID) {
            return true
        }

        if let frontmostPID, frontmostPID > 1 {
            if group.rootIdentity.pid == frontmostPID || memberPIDs.contains(frontmostPID) {
                return true
            }
        }

        if let frontmostBundlePath, !frontmostBundlePath.isEmpty,
           let groupBundle = group.bundlePath,
           groupBundle == frontmostBundlePath {
            return true
        }

        if isProtectedSystemPath(group.executablePath)
            || isProtectedSystemPath(group.bundlePath)
            || isProtectedProcessName(group.displayName) {
            return true
        }

        for member in group.memberSamples {
            if isProtectedProcessName(member.name) {
                return true
            }
            if let path = member.executablePath {
                if path.contains("com.apple.Virtualization.VirtualMachine")
                    || path.hasPrefix("/Library/Developer/CoreSimulator/")
                    || path.contains("/CoreSimulator/") {
                    return true
                }
            }
        }

        if snapshot.visibleWindowOwnerPIDs.contains(group.rootIdentity.pid) {
            return true
        }

        if let groupBundle = group.bundlePath,
           snapshot.visibleWindowBundlePaths.contains(groupBundle) {
            return true
        }

        if snapshot.eventTapPIDs.contains(group.rootIdentity.pid)
            || !snapshot.eventTapPIDs.isDisjoint(with: memberPIDs) {
            return true
        }

        if snapshot.activeAudioPIDs.contains(group.rootIdentity.pid)
            || !snapshot.activeAudioPIDs.isDisjoint(with: memberPIDs) {
            return true
        }

        for rule in whitelistRules where rule.isEnabled {
            if case .neverThrottle(let target, let matchPath) = rule.kind {
                if Self.group(group, matchesTarget: target, matchPath: matchPath) {
                    return true
                }
            }
        }

        return false
    }

    static func group(
        _ group: CPUProcessGroup,
        matchesTarget target: String,
        matchPath: String?
    ) -> Bool {
        if let normalizedMatchPath = normalizedPath(matchPath) {
            if pathMatches(candidate: group.bundlePath, matchPath: normalizedMatchPath)
                || pathMatches(candidate: group.executablePath, matchPath: normalizedMatchPath) {
                return true
            }
            for member in group.memberSamples {
                if pathMatches(candidate: member.bundlePath, matchPath: normalizedMatchPath)
                    || pathMatches(candidate: member.executablePath, matchPath: normalizedMatchPath) {
                    return true
                }
            }
        }

        if CPUTopologyMonitor.processName(group.displayName, matchesRuleTarget: target) {
            return true
        }

        for member in group.memberSamples {
            if CPUTopologyMonitor.processName(member.name, matchesRuleTarget: target) {
                return true
            }
        }

        return false
    }

    static func process(
        _ sample: CPUProcessSample,
        matchesTarget target: String,
        matchPath: String?
    ) -> Bool {
        process(
            name: sample.name,
            executablePath: sample.executablePath,
            bundlePath: sample.bundlePath,
            matchesTarget: target,
            matchPath: matchPath
        )
    }

    static func process(
        name: String,
        executablePath: String?,
        bundlePath: String?,
        bundleDisplayName: String? = nil,
        matchesTarget target: String,
        matchPath: String?
    ) -> Bool {
        if let normalizedMatchPath = normalizedPath(matchPath) {
            if pathMatches(candidate: bundlePath, matchPath: normalizedMatchPath)
                || pathMatches(candidate: executablePath, matchPath: normalizedMatchPath) {
                return true
            }
        }
        if CPUTopologyMonitor.processName(name, matchesRuleTarget: target) {
            return true
        }
        if let bundleDisplayName,
           !bundleDisplayName.isEmpty,
           CPUTopologyMonitor.processName(bundleDisplayName, matchesRuleTarget: target) {
            return true
        }
        return false
    }

    static func appBundleHostPath(from executablePath: String?) -> String? {
        guard let executablePath, !executablePath.isEmpty else { return nil }
        guard executablePath.range(of: ".app", options: .caseInsensitive) != nil else {
            return nil
        }
        let components = (executablePath as NSString).pathComponents
        var built: [String] = []
        built.reserveCapacity(components.count)
        for component in components {
            built.append(component)
            if component.count > 4 && component.lowercased().hasSuffix(".app") {
                let candidate = NSString.path(withComponents: built)
                if candidate.contains(".framework/") {
                    return nil
                }
                return candidate
            }
        }
        return nil
    }

    private static func normalizedPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func pathMatches(candidate: String?, matchPath: String) -> Bool {
        guard let candidate, !candidate.isEmpty else { return false }
        if candidate == matchPath {
            return true
        }
        if matchPath.lowercased().hasSuffix(".app") {
            return candidate.hasPrefix(matchPath + "/")
        }
        return false
    }

    private static func queryVisibleWindowOwnerPIDs() -> Set<pid_t> {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        var result = Set<pid_t>()
        for entry in infoList {
            guard let layer = entry[kCGWindowLayer as String] as? Int,
                  layer >= 0 && layer <= 20 else {
                continue
            }
            if let alpha = entry[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            if let bounds = entry[kCGWindowBounds as String] as? [String: Any] {
                let width = (bounds["Width"] as? Double) ?? 0
                let height = (bounds["Height"] as? Double) ?? 0
                if width < 50 || height < 50 {
                    continue
                }
            }
            if let pidNumber = entry[kCGWindowOwnerPID as String] as? NSNumber {
                let pid = pid_t(pidNumber.int32Value)
                if pid > 1 {
                    result.insert(pid)
                }
            }
        }
        return result
    }

    private static func queryEventTapPIDs() -> Set<pid_t> {
        var tapCount: UInt32 = 0
        guard CGGetEventTapList(0, nil, &tapCount) == .success, tapCount > 0 else {
            return []
        }

        let capacity = Int(tapCount) + 8
        var taps = [CGEventTapInformation](
            repeating: CGEventTapInformation(
                eventTapID: 0,
                tapPoint: .cghidEventTap,
                options: .defaultTap,
                eventsOfInterest: 0,
                tappingProcess: 0,
                processBeingTapped: 0,
                enabled: false,
                minUsecLatency: 0,
                avgUsecLatency: 0,
                maxUsecLatency: 0
            ),
            count: capacity
        )
        var actualCount: UInt32 = 0
        guard CGGetEventTapList(UInt32(capacity), &taps, &actualCount) == .success else {
            return []
        }

        var result = Set<pid_t>()
        let limit = min(Int(actualCount), taps.count)
        for index in 0..<limit {
            let tap = taps[index]
            if tap.enabled && tap.tappingProcess > 1 {
                result.insert(tap.tappingProcess)
            }
        }
        return result
    }

    private static func queryActiveAudioPIDs() -> Set<pid_t> {
        guard #available(macOS 14.2, *) else {
            return []
        }
        return queryActiveAudioPIDsModern()
    }

    @available(macOS 14.2, *)
    private static func queryActiveAudioPIDsModern() -> Set<pid_t> {
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddress,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        guard count > 0 else { return [] }

        var processObjects = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &listAddress,
            0,
            nil,
            &dataSize,
            &processObjects
        ) == noErr else {
            return []
        }

        let actualCount = min(count, Int(dataSize) / MemoryLayout<AudioObjectID>.stride)
        var activePIDs = Set<pid_t>()

        var inputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var outputAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningOutput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyPID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        for index in 0..<actualCount {
            let objectID = processObjects[index]
            var isInput: UInt32 = 0
            var isInputSize = UInt32(MemoryLayout<UInt32>.size)
            let hasInput = AudioObjectGetPropertyData(
                objectID,
                &inputAddress,
                0,
                nil,
                &isInputSize,
                &isInput
            ) == noErr && isInput != 0

            var isOutput: UInt32 = 0
            var isOutputSize = UInt32(MemoryLayout<UInt32>.size)
            let hasOutput = AudioObjectGetPropertyData(
                objectID,
                &outputAddress,
                0,
                nil,
                &isOutputSize,
                &isOutput
            ) == noErr && isOutput != 0

            guard hasInput || hasOutput else { continue }

            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            if AudioObjectGetPropertyData(
                objectID,
                &pidAddress,
                0,
                nil,
                &pidSize,
                &pid
            ) == noErr, pid > 1 {
                activePIDs.insert(pid)
            }
        }

        return activePIDs
    }

    private static func resolvePIDPath(_ pid: pid_t) -> String? {
        let bufferSize = 4 * Int(MAXPATHLEN)
        var buffer = [CChar](repeating: 0, count: bufferSize)
        let length = proc_pidpath(pid, &buffer, UInt32(bufferSize))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let path = String(decoding: bytes, as: UTF8.self)
        return path.isEmpty ? nil : path
    }
}
