import Darwin
import Foundation
import os
import XCTest
@testable import AnyDoor

private struct SimulatedProcess: Sendable {
    let pid: pid_t
    let ppid: pid_t
    let uid: uid_t
    var status: UInt32
    var flags: UInt32
    let startTimeSec: UInt64
    let name: String
    let executablePath: String?
    let rusage: CPUProcessRusageSample
}

private struct InspectorCounters: Sendable, Equatable {
    var listAllPIDsCalls: Int = 0
    var readBSDInfoCalls: Int = 0
    var resolveExecutablePathCalls: Int = 0
    var readRusageCalls: Int = 0

    var totalSyscalls: Int {
        listAllPIDsCalls + readBSDInfoCalls + resolveExecutablePathCalls + readRusageCalls
    }
}

private final class SimulatedCPUProcessInspector: CPUProcessInspector, Sendable {
    private struct State: Sendable {
        var selfPID: pid_t = 99_999
        var processes: [pid_t: SimulatedProcess] = [:]
        var counters = InspectorCounters()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setProcess(_ process: SimulatedProcess) {
        state.withLock { $0.processes[process.pid] = process }
    }

    func removeProcess(pid: pid_t) {
        state.withLock { _ = $0.processes.removeValue(forKey: pid) }
    }

    func setKernelBG(pid: pid_t, enabled: Bool) {
        state.withLock { state in
            guard var process = state.processes[pid] else { return }
            if enabled {
                process.flags |= CPUTopologyMonitor.procFlagExtDarwinBG
            } else {
                process.flags &= ~CPUTopologyMonitor.procFlagExtDarwinBG
            }
            state.processes[pid] = process
        }
    }

    func isKernelBG(identity: CPUProcessIdentity) -> Bool {
        state.withLock { state in
            guard let process = state.processes[identity.pid],
                  process.startTimeSec == identity.startTimeSec,
                  process.status != 5,
                  (process.flags & UInt32(PROC_FLAG_INEXIT)) == 0 else {
                return false
            }
            return (process.flags & CPUTopologyMonitor.procFlagExtDarwinBG) != 0
        }
    }

    func resetCounters() {
        state.withLock { $0.counters = InspectorCounters() }
    }

    func counters() -> InspectorCounters {
        state.withLock { $0.counters }
    }

    func selfPID() -> pid_t {
        state.withLock { $0.selfPID }
    }

    func listAllPIDs() -> [pid_t] {
        state.withLock { state in
            state.counters.listAllPIDsCalls += 1
            return Array(state.processes.keys)
        }
    }

    func readBSDInfo(pid: pid_t) -> CPUProcessBSDInfo? {
        state.withLock { state in
            state.counters.readBSDInfoCalls += 1
            guard let process = state.processes[pid] else { return nil }
            return CPUProcessBSDInfo(
                pid: process.pid,
                ppid: process.ppid,
                uid: process.uid,
                status: process.status,
                flags: process.flags,
                startTimeSec: process.startTimeSec,
                fallbackName: process.name
            )
        }
    }

    func resolveExecutablePath(pid: pid_t) -> String? {
        state.withLock { state in
            state.counters.resolveExecutablePathCalls += 1
            return state.processes[pid]?.executablePath
        }
    }

    func readRusage(pid: pid_t) -> CPUProcessRusageSample? {
        state.withLock { state in
            state.counters.readRusageCalls += 1
            return state.processes[pid]?.rusage
        }
    }
}

private final class VirtualClock: Sendable {
    private let storage: OSAllocatedUnfairLock<Date>

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        storage = OSAllocatedUnfairLock(initialState: start)
    }

    func now() -> Date {
        storage.withLock { $0 }
    }

    func advance(by seconds: TimeInterval) {
        storage.withLock { $0 = $0.addingTimeInterval(seconds) }
    }
}

private final class ThrottleCallRecorder: Sendable {
    private let storage = OSAllocatedUnfairLock<[CPUProcessIdentity]>(initialState: [])

    func record(_ identity: CPUProcessIdentity) {
        storage.withLock { $0.append(identity) }
    }

    func snapshot() -> [CPUProcessIdentity] {
        storage.withLock { $0 }
    }

    func reset() {
        storage.withLock { $0.removeAll() }
    }
}

@MainActor
final class CPUGuardianAndWatchdogPerformanceTests: XCTestCase {
    private nonisolated static let testUID: uid_t = 501

    private func seedDefaults(
        rules: [CPURule],
        tracked: [CPUTrackedThrottle] = []
    ) throws -> UserDefaults {
        let defaults = makeTemporaryDefaults("cpu-guardian")
        defaults.set(false, forKey: "CPUControlStore.autoYieldEnabled")
        defaults.set(try JSONEncoder().encode(rules), forKey: "CPUControlStore.rules")
        if !tracked.isEmpty {
            defaults.set(try JSONEncoder().encode(tracked), forKey: "CPUControlStore.trackedThrottles")
        }
        return defaults
    }

    private func makeStore(
        inspector: SimulatedCPUProcessInspector,
        defaults: UserDefaults,
        clock: VirtualClock,
        recorder: ThrottleCallRecorder
    ) -> CPUControlStore {
        let monitor = CPUTopologyMonitor(inspector: inspector)
        return CPUControlStore(
            monitor: monitor,
            defaults: defaults,
            throttleProcessAction: { identity in
                recorder.record(identity)
                inspector.setKernelBG(pid: identity.pid, enabled: true)
                return true
            },
            isProcessKernelBGCheck: { identity in
                inspector.isKernelBG(identity: identity)
            },
            currentUIDProvider: { Self.testUID },
            nowProvider: { clock.now() }
        )
    }

    private func populate800ProcessWorkload(
        in inspector: SimulatedCPUProcessInspector,
        now: Date
    ) -> (rules: [CPURule], tracked: [CPUTrackedThrottle]) {
        let baseRusage = CPUProcessRusageSample(totalTicks: 50_000, pTicks: 10_000, memoryMB: 64.0)
        var nextPID: pid_t = 1_000

        // 200 root/system-UID processes
        for index in 0..<200 {
            let pid = nextPID
            nextPID += 1
            inspector.setProcess(
                SimulatedProcess(
                    pid: pid,
                    ppid: 1,
                    uid: 0,
                    status: 2,
                    flags: 0,
                    startTimeSec: 1_000,
                    name: "sysdaemon\(index)",
                    executablePath: "/usr/sbin/sysdaemon\(index)",
                    rusage: baseRusage
                )
            )
        }

        // 100 excluded user system processes (/System/Library/... and /usr/libexec/...)
        for index in 0..<100 {
            let pid = nextPID
            nextPID += 1
            let path = index.isMultiple(of: 2)
                ? "/System/Library/CoreServices/Agent\(index)"
                : "/usr/libexec/Helper\(index)"
            inspector.setProcess(
                SimulatedProcess(
                    pid: pid,
                    ppid: 1,
                    uid: Self.testUID,
                    status: 2,
                    flags: 0,
                    startTimeSec: 1_000,
                    name: "SysUserAgent\(index)",
                    executablePath: path,
                    rusage: baseRusage
                )
            )
        }

        // 15 Always-Throttle rules owning 40 tracked processes (10 bundles x 3 procs + 5 CLIs x 2 procs = 40)
        var rules: [CPURule] = []
        var tracked: [CPUTrackedThrottle] = []

        for ruleIndex in 0..<15 {
            let isBundle = ruleIndex < 10
            let memberCount = isBundle ? 3 : 2
            let appName = isBundle ? "ThrottledApp\(ruleIndex)" : "HeavyCLI\(ruleIndex)"
            let bundlePath = isBundle ? "/Applications/\(appName).app" : nil
            let matchPath = bundlePath ?? "/opt/homebrew/bin/\(appName)"

            rules.append(
                CPURule(
                    kind: .alwaysThrottle(target: appName, matchPath: matchPath),
                    isEnabled: true
                )
            )

            let rootPID = nextPID
            let rootIdentity = CPUProcessIdentity(pid: rootPID, startTimeSec: 2_000)
            let groupID = bundlePath.map { "bundle:\($0)" } ?? "proc:\(rootIdentity.id)"

            for memberIndex in 0..<memberCount {
                let pid = nextPID
                nextPID += 1
                let ppid: pid_t = memberIndex == 0 ? 1 : rootPID
                let execPath: String
                let procName: String
                if let bundlePath {
                    if memberIndex == 0 {
                        procName = appName
                        execPath = "\(bundlePath)/Contents/MacOS/\(appName)"
                    } else {
                        procName = "\(appName) Helper \(memberIndex)"
                        execPath = "\(bundlePath)/Contents/Frameworks/Helper.app/Contents/MacOS/\(procName)"
                    }
                } else {
                    procName = memberIndex == 0 ? appName : "\(appName)-worker-\(memberIndex)"
                    execPath = memberIndex == 0 ? "/opt/homebrew/bin/\(appName)" : "/usr/bin/worker\(memberIndex)"
                }

                let identity = CPUProcessIdentity(pid: pid, startTimeSec: 2_000)
                inspector.setProcess(
                    SimulatedProcess(
                        pid: pid,
                        ppid: ppid,
                        uid: Self.testUID,
                        status: 2,
                        flags: CPUTopologyMonitor.procFlagExtDarwinBG,
                        startTimeSec: 2_000,
                        name: procName,
                        executablePath: execPath,
                        rusage: baseRusage
                    )
                )
                tracked.append(
                    CPUTrackedThrottle(
                        identity: identity,
                        source: .manualRule,
                        displayName: appName,
                        rootPath: matchPath,
                        groupID: groupID,
                        throttledAt: now
                    )
                )
            }
        }

        // Remaining 460 normal user processes (mix of .app bundles + CLI tools)
        var remaining = 460
        var appCounter = 0
        while remaining > 0 {
            let groupSize = min(remaining, 4)
            let rootPID = nextPID
            let appName = "IdleApp\(appCounter)"
            let isBundle = appCounter.isMultiple(of: 2)
            appCounter += 1

            for memberIndex in 0..<groupSize {
                let pid = nextPID
                nextPID += 1
                remaining -= 1
                let ppid: pid_t = memberIndex == 0 ? 1 : rootPID
                let execPath = isBundle
                    ? "/Applications/\(appName).app/Contents/MacOS/\(appName)\(memberIndex == 0 ? "" : " Helper")"
                    : "/opt/homebrew/bin/\(appName.lowercased())_\(memberIndex)"
                let name = isBundle
                    ? "\(appName)\(memberIndex == 0 ? "" : " Helper")"
                    : "\(appName.lowercased())_\(memberIndex)"
                inspector.setProcess(
                    SimulatedProcess(
                        pid: pid,
                        ppid: ppid,
                        uid: Self.testUID,
                        status: 2,
                        flags: 0,
                        startTimeSec: 1_500,
                        name: name,
                        executablePath: execPath,
                        rusage: baseRusage
                    )
                )
            }
        }

        return (rules, tracked)
    }

    func testSteadyStateDeltaGuardianBenchmarkVsFullScan() async throws {
        let clock = VirtualClock()
        let fullInspector = SimulatedCPUProcessInspector()
        let deltaInspector = SimulatedCPUProcessInspector()

        let fullSeed = populate800ProcessWorkload(in: fullInspector, now: clock.now())
        let deltaSeed = populate800ProcessWorkload(in: deltaInspector, now: clock.now())
        XCTAssertEqual(fullSeed.rules.count, 15)
        XCTAssertEqual(fullSeed.tracked.count, 40)
        XCTAssertEqual(fullInspector.listAllPIDs().count, 800)

        let fullStore = makeStore(
            inspector: fullInspector,
            defaults: try seedDefaults(rules: fullSeed.rules, tracked: fullSeed.tracked),
            clock: clock,
            recorder: ThrottleCallRecorder()
        )
        let deltaStore = makeStore(
            inspector: deltaInspector,
            defaults: try seedDefaults(rules: deltaSeed.rules, tracked: deltaSeed.tracked),
            clock: clock,
            recorder: ThrottleCallRecorder()
        )

        // Warm-up tick 0 to populate caches / knownLivePIDs (matching steady-state operation).
        await fullStore.runFullBackgroundGuardianTickForTesting()
        await deltaStore.runBackgroundGuardianTickForTesting()
        fullInspector.resetCounters()
        deltaInspector.resetCounters()

        let ticks = 60
        let measureClock = ContinuousClock()

        let fullStart = measureClock.now
        for _ in 0..<ticks {
            await fullStore.runFullBackgroundGuardianTickForTesting()
        }
        let fullDuration = measureClock.now - fullStart
        let fullCounters = fullInspector.counters()

        let deltaStart = measureClock.now
        for _ in 0..<ticks {
            await deltaStore.runBackgroundGuardianTickForTesting()
        }
        let deltaDuration = measureClock.now - deltaStart
        let deltaCounters = deltaInspector.counters()

        let fullMs = Double(fullDuration.components.seconds) * 1_000.0
            + Double(fullDuration.components.attoseconds) / 1e15
        let deltaMs = Double(deltaDuration.components.seconds) * 1_000.0
            + Double(deltaDuration.components.attoseconds) / 1e15
        let speedup = deltaMs > 0 ? fullMs / deltaMs : .infinity
        let syscallReduction = deltaCounters.totalSyscalls > 0
            ? Double(fullCounters.totalSyscalls) / Double(deltaCounters.totalSyscalls)
            : .infinity

        print(
            String(
                format: "10WH_BENCH: cpu_guardian_60ticks processes=800 tracked=40 rules=15 full_ms=%.3f delta_ms=%.3f speedup=%.2fx full_syscalls=%d delta_syscalls=%d syscall_reduction=%.2fx full_bsdinfo=%d delta_bsdinfo=%d full_rusage=%d delta_rusage=%d delta_pidpath=%d",
                fullMs,
                deltaMs,
                speedup,
                fullCounters.totalSyscalls,
                deltaCounters.totalSyscalls,
                syscallReduction,
                fullCounters.readBSDInfoCalls,
                deltaCounters.readBSDInfoCalls,
                fullCounters.readRusageCalls,
                deltaCounters.readRusageCalls,
                deltaCounters.resolveExecutablePathCalls
            )
        )

        XCTAssertEqual(deltaStore.activeThrottledProcessCount, 40)
        XCTAssertEqual(deltaStore.activeThrottledGroupCount, 15)
        XCTAssertEqual(deltaCounters.readRusageCalls, 0, "Delta Always-Throttle ticks must not call proc_pid_rusage")
        XCTAssertEqual(deltaCounters.resolveExecutablePathCalls, 0, "Steady-state delta ticks must not re-resolve paths")
        XCTAssertEqual(deltaCounters.readBSDInfoCalls, 40 * ticks, "Steady-state delta ticks inspect only tracked PIDs")
        XCTAssertGreaterThanOrEqual(syscallReduction, 25.0, "Expected >=25x syscall reduction in steady state")
        XCTAssertLessThan(deltaMs, fullMs, "Delta guardian ticks must be faster than full scans")
    }

    func testDeltaGuardianDetectsPIDReuseWithNewStartTime() async throws {
        let clock = VirtualClock()
        let inspector = SimulatedCPUProcessInspector()
        let recorder = ThrottleCallRecorder()
        let baseRusage = CPUProcessRusageSample(totalTicks: 1_000, pTicks: 100, memoryMB: 16)

        let rule = CPURule(
            kind: .alwaysThrottle(target: "HeavyWorker", matchPath: "/opt/homebrew/bin/HeavyWorker"),
            isEnabled: true
        )
        let oldIdentityA = CPUProcessIdentity(pid: 5_000, startTimeSec: 1_000)
        let oldIdentityB = CPUProcessIdentity(pid: 5_001, startTimeSec: 1_000)

        inspector.setProcess(
            SimulatedProcess(
                pid: 5_000,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: CPUTopologyMonitor.procFlagExtDarwinBG,
                startTimeSec: 1_000,
                name: "HeavyWorker",
                executablePath: "/opt/homebrew/bin/HeavyWorker",
                rusage: baseRusage
            )
        )
        inspector.setProcess(
            SimulatedProcess(
                pid: 5_001,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: CPUTopologyMonitor.procFlagExtDarwinBG,
                startTimeSec: 1_000,
                name: "HeavyWorker",
                executablePath: "/opt/homebrew/bin/HeavyWorker",
                rusage: baseRusage
            )
        )

        let tracked = [
            CPUTrackedThrottle(
                identity: oldIdentityA,
                source: .manualRule,
                displayName: "HeavyWorker",
                rootPath: "/opt/homebrew/bin/HeavyWorker",
                groupID: "proc:\(oldIdentityA.id)",
                throttledAt: clock.now()
            ),
            CPUTrackedThrottle(
                identity: oldIdentityB,
                source: .manualRule,
                displayName: "HeavyWorker",
                rootPath: "/opt/homebrew/bin/HeavyWorker",
                groupID: "proc:\(oldIdentityB.id)",
                throttledAt: clock.now()
            ),
        ]

        let store = makeStore(
            inspector: inspector,
            defaults: try seedDefaults(rules: [rule], tracked: tracked),
            clock: clock,
            recorder: recorder
        )

        // Tick 1: both tracked processes are alive and throttled.
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertEqual(store.trackedThrottles.count, 2)
        XCTAssertTrue(recorder.snapshot().isEmpty)

        // Advance past override grace and reuse BOTH PIDs with new start times:
        // - PID 5000 becomes an unrelated innocent app -> must NOT be throttled and must NOT trigger systemOverride.
        // - PID 5001 becomes a fresh matching HeavyWorker -> old identity evicted, new identity throttled!
        clock.advance(by: 5.0)
        inspector.setProcess(
            SimulatedProcess(
                pid: 5_000,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: 0,
                startTimeSec: 2_000,
                name: "InnocentEditor",
                executablePath: "/Applications/InnocentEditor.app/Contents/MacOS/InnocentEditor",
                rusage: baseRusage
            )
        )
        inspector.setProcess(
            SimulatedProcess(
                pid: 5_001,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: 0,
                startTimeSec: 3_000,
                name: "HeavyWorker",
                executablePath: "/opt/homebrew/bin/HeavyWorker",
                rusage: baseRusage
            )
        )

        await store.runBackgroundGuardianTickForTesting()

        let newMatchingIdentity = CPUProcessIdentity(pid: 5_001, startTimeSec: 3_000)
        XCTAssertNil(store.trackedThrottles[oldIdentityA], "Old reused PID 5000 identity must be evicted")
        XCTAssertNil(store.trackedThrottles[oldIdentityB], "Old reused PID 5001 identity must be evicted")
        XCTAssertNil(
            store.trackedThrottles[CPUProcessIdentity(pid: 5_000, startTimeSec: 2_000)],
            "Unrelated reused PID must not be throttled"
        )
        XCTAssertNotNil(store.trackedThrottles[newMatchingIdentity], "Matching reused PID must be throttled")
        XCTAssertEqual(recorder.snapshot(), [newMatchingIdentity])
        XCTAssertTrue(store.systemOverriddenPIDs.isEmpty, "PID reuse must not be misclassified as system override")
        XCTAssertFalse(store.activityLog.contains { $0.kind == .systemOverride })
    }

    func testDeltaGuardianThrottlesSuddenBurstOf200ChildProcesses() async throws {
        let clock = VirtualClock()
        let inspector = SimulatedCPUProcessInspector()
        let recorder = ThrottleCallRecorder()
        let baseRusage = CPUProcessRusageSample(totalTicks: 1_000, pTicks: 100, memoryMB: 16)

        let rule = CPURule(
            kind: .alwaysThrottle(target: "BuildDaemon", matchPath: "/opt/homebrew/bin/BuildDaemon"),
            isEnabled: true
        )
        let rootIdentity = CPUProcessIdentity(pid: 6_000, startTimeSec: 1_000)
        inspector.setProcess(
            SimulatedProcess(
                pid: 6_000,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: CPUTopologyMonitor.procFlagExtDarwinBG,
                startTimeSec: 1_000,
                name: "BuildDaemon",
                executablePath: "/opt/homebrew/bin/BuildDaemon",
                rusage: baseRusage
            )
        )

        // 200 unrelated steady-state background processes
        for offset in 0..<200 {
            let pid = pid_t(2_000 + offset)
            inspector.setProcess(
                SimulatedProcess(
                    pid: pid,
                    ppid: 1,
                    uid: Self.testUID,
                    status: 2,
                    flags: 0,
                    startTimeSec: 900,
                    name: "OtherProc\(offset)",
                    executablePath: "/usr/local/bin/other\(offset)",
                    rusage: baseRusage
                )
            )
        }

        let store = makeStore(
            inspector: inspector,
            defaults: try seedDefaults(
                rules: [rule],
                tracked: [
                    CPUTrackedThrottle(
                        identity: rootIdentity,
                        source: .manualRule,
                        displayName: "BuildDaemon",
                        rootPath: "/opt/homebrew/bin/BuildDaemon",
                        groupID: "proc:\(rootIdentity.id)",
                        throttledAt: clock.now()
                    )
                ]
            ),
            clock: clock,
            recorder: recorder
        )

        // Tick 1: seed knownLivePIDs
        await store.runBackgroundGuardianTickForTesting()
        inspector.resetCounters()
        recorder.reset()

        // Sudden burst: 100 direct children (clang) + 100 grandchildren (ld) spawned before next tick.
        for index in 0..<100 {
            let childPID = pid_t(7_001 + index)
            inspector.setProcess(
                SimulatedProcess(
                    pid: childPID,
                    ppid: 6_000,
                    uid: Self.testUID,
                    status: 2,
                    flags: 0,
                    startTimeSec: 1_050,
                    name: "clang",
                    executablePath: "/usr/bin/clang",
                    rusage: baseRusage
                )
            )
            let grandchildPID = pid_t(7_101 + index)
            inspector.setProcess(
                SimulatedProcess(
                    pid: grandchildPID,
                    ppid: childPID,
                    uid: Self.testUID,
                    status: 2,
                    flags: 0,
                    startTimeSec: 1_051,
                    name: "ld",
                    executablePath: "/usr/bin/ld",
                    rusage: baseRusage
                )
            )
        }

        await store.runBackgroundGuardianTickForTesting()
        let burstCounters = inspector.counters()

        XCTAssertEqual(recorder.snapshot().count, 200, "All 200 newly spawned descendants must be throttled")
        XCTAssertEqual(store.activeThrottledProcessCount, 201)
        XCTAssertEqual(store.activeThrottledGroupCount, 1)
        XCTAssertEqual(burstCounters.readRusageCalls, 0, "Burst tick must still skip proc_pid_rusage")
        XCTAssertEqual(
            burstCounters.readBSDInfoCalls,
            201,
            "Burst tick must inspect only the 1 tracked PID + 200 newly spawned PIDs (skipping 200 untouched PIDs)"
        )
        XCTAssertEqual(store.activityLog.first?.kind, .throttled)
        XCTAssertEqual(store.activityLog.first?.processCount, 200)

        // Next steady-state tick: zero new paths, zero rusage, only 201 tracked PIDs inspected.
        inspector.resetCounters()
        recorder.reset()
        await store.runBackgroundGuardianTickForTesting()
        let steadyCounters = inspector.counters()
        XCTAssertEqual(recorder.snapshot().count, 0)
        XCTAssertEqual(steadyCounters.readRusageCalls, 0)
        XCTAssertEqual(steadyCounters.resolveExecutablePathCalls, 0)
        XCTAssertEqual(steadyCounters.readBSDInfoCalls, 201)
    }

    func testDeltaGuardianDetectsExternalUnthrottleOverride() async throws {
        let clock = VirtualClock()
        let inspector = SimulatedCPUProcessInspector()
        let recorder = ThrottleCallRecorder()
        let baseRusage = CPUProcessRusageSample(totalTicks: 1_000, pTicks: 100, memoryMB: 32)

        let rule = CPURule(
            kind: .alwaysThrottle(target: "VideoEncoder", matchPath: "/opt/homebrew/bin/VideoEncoder"),
            isEnabled: true
        )
        let targetIdentity = CPUProcessIdentity(pid: 8_000, startTimeSec: 1_000)
        inspector.setProcess(
            SimulatedProcess(
                pid: 8_000,
                ppid: 1,
                uid: Self.testUID,
                status: 2,
                flags: CPUTopologyMonitor.procFlagExtDarwinBG,
                startTimeSec: 1_000,
                name: "VideoEncoder",
                executablePath: "/opt/homebrew/bin/VideoEncoder",
                rusage: baseRusage
            )
        )

        let store = makeStore(
            inspector: inspector,
            defaults: try seedDefaults(
                rules: [rule],
                tracked: [
                    CPUTrackedThrottle(
                        identity: targetIdentity,
                        source: .manualRule,
                        displayName: "VideoEncoder",
                        rootPath: "/opt/homebrew/bin/VideoEncoder",
                        groupID: "proc:\(targetIdentity.id)",
                        throttledAt: clock.now()
                    )
                ]
            ),
            clock: clock,
            recorder: recorder
        )

        // Tick 1: baseline seeded while still throttled.
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertEqual(store.activeThrottledProcessCount, 1)

        // Clear procFlagExtDarwinBG externally inside the 1.0s grace window -> must not override yet.
        clock.advance(by: 0.5)
        inspector.setKernelBG(pid: 8_000, enabled: false)
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertEqual(store.activeThrottledProcessCount, 1)
        XCTAssertTrue(store.systemOverriddenPIDs.isEmpty)

        // Advance past the 1.0s grace window -> must detect system override and stop fighting it.
        clock.advance(by: 1.5)
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertEqual(store.activeThrottledProcessCount, 0)
        XCTAssertTrue(store.systemOverriddenPIDs.contains(8_000))
        XCTAssertEqual(store.activityLog.first?.kind, .systemOverride)
        XCTAssertEqual(store.activityLog.first?.targetName, "VideoEncoder")

        // Next tick must NOT re-throttle the overridden process.
        clock.advance(by: 1.5)
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertTrue(recorder.snapshot().isEmpty)
        XCTAssertTrue(store.systemOverriddenPIDs.contains(8_000))

        // Process exit cleans up systemOverriddenPIDs.
        inspector.removeProcess(pid: 8_000)
        await store.runBackgroundGuardianTickForTesting()
        XCTAssertFalse(store.systemOverriddenPIDs.contains(8_000))
    }

    func testHyperKeyAndHotkeyWatchdogIdleGatingAndCoalescing() async throws {
        let suite = makeTemporaryDefaultsSuite("hyperkey-watchdog")
        let runner = FakeSubprocessRunner()
        runner.responses = [
            // setTrigger(.capsLock) -> apply: GET + SET
            SubprocessResult(stdout: "(null)\n", stderr: "", exit: 0, timedOut: false),
            SubprocessResult(stdout: "", stderr: "", exit: 0, timedOut: false),
            // watchdogTick on .failed -> emergency clear: GET + SET
            SubprocessResult(stdout: "(null)\n", stderr: "", exit: 0, timedOut: false),
            SubprocessResult(stdout: "", stderr: "", exit: 0, timedOut: false),
            // setTrigger(.none) -> clear: GET + SET
            SubprocessResult(stdout: "(null)\n", stderr: "", exit: 0, timedOut: false),
            SubprocessResult(stdout: "", stderr: "", exit: 0, timedOut: false),
        ]

        let controller = HyperKeyController(runner: runner, defaultsSuiteName: suite.name)
        let simulatedTapHealth = OSAllocatedUnfairLock<HotkeyService.TapHealth>(initialState: .healthy)

        let service = HyperKeyService(
            defaults: suite.makeDefaults(),
            controller: controller,
            tapHealthProvider: { simulatedTapHealth.withLock { $0 } }
        )
        defer { service.stopWatchdog() }

        // 1. Default trigger == .none: bootstrap must NOT start any background watchdog timer!
        await service.bootstrapAfterTap()
        XCTAssertEqual(service.trigger, .none)
        XCTAssertFalse(service.isWatchdogActive, "HyperKeyService watchdog must stay inactive when trigger == .none")
        XCTAssertNil(service.watchdogTimerInterval)
        XCTAssertNil(service.watchdogTimerTolerance)

        // 2. Enabling a trigger activates the coalesced watchdog with non-zero tolerance.
        await service.setTrigger(.capsLock)
        XCTAssertTrue(service.isActive)
        XCTAssertTrue(service.isWatchdogActive, "HyperKeyService watchdog must activate when trigger != .none")
        XCTAssertEqual(service.watchdogTimerInterval, HyperKeyService.watchdogInterval)
        XCTAssertEqual(service.watchdogTimerTolerance, HyperKeyService.watchdogTolerance)
        XCTAssertGreaterThanOrEqual(service.watchdogTimerInterval ?? 0, 15.0)
        XCTAssertGreaterThan(service.watchdogTimerTolerance ?? 0, 0.0)

        // 3. Tap failure still triggers emergency clear via watchdogTick.
        simulatedTapHealth.withLock { $0 = .failed(reason: .tapCreateFailed) }
        service.watchdogTick()
        for _ in 0..<20 where service.isActive {
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(service.isActive, "Emergency clear must deactivate Hyper Key when tap fails")
        XCTAssertEqual(service.lastError, .tapNotRunning)

        // 4. Disabling the trigger stops the watchdog immediately.
        await service.setTrigger(.none)
        XCTAssertFalse(service.isWatchdogActive, "HyperKeyService watchdog must stop when trigger returns to .none")
        XCTAssertNil(service.watchdogTimerTolerance)

        // 5. Verify HotkeyService coalesced fallback watchdog interval and non-zero tolerance.
        XCTAssertGreaterThanOrEqual(HotkeyService.watchdogInterval, 15.0)
        XCTAssertGreaterThan(HotkeyService.watchdogTolerance, 0.0)

        let beforeCombinedPerHr = 3600.0 / 2.0 + 3600.0 / 2.0
        let afterHyperOffPerHr = 3600.0 / HotkeyService.watchdogInterval
        let afterHyperOnPerHr = 3600.0 / HotkeyService.watchdogInterval + 3600.0 / HyperKeyService.watchdogInterval
        let reductionHyperOff = beforeCombinedPerHr / afterHyperOffPerHr
        print(
            String(
                format: "10WH_BENCH: watchdogs_idle_wakeups_per_hr before_combined=%.0f after_hyper_off=%.0f after_hyper_on=%.0f reduction_hyper_off=%.1fx hyper_before=1800 hyper_after_off=0 hotkey_interval_s=%.0f hotkey_tolerance_s=%.0f hyper_interval_s=%.0f hyper_tolerance_s=%.0f",
                beforeCombinedPerHr,
                afterHyperOffPerHr,
                afterHyperOnPerHr,
                reductionHyperOff,
                HotkeyService.watchdogInterval,
                HotkeyService.watchdogTolerance,
                HyperKeyService.watchdogInterval,
                HyperKeyService.watchdogTolerance
            )
        )
    }
}
