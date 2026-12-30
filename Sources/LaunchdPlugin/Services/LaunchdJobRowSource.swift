import Foundation
import PluginInterface

@MainActor
final class LaunchdJobRowSource: PluginRowSource {
    static let sourceID = "launchd.jobs"

    let id = LaunchdJobRowSource.sourceID
    let sectionTitleKey = L10n.Key.commandPaletteSectionLaunchd.rawValue
    let matchesSectionTitleAtRoot = false

    private struct CacheKey: Equatable {
        let jobsBufferIdentity: UInt
        let jobsCount: Int
        let pinnedLabels: [String]
        let localeID: String
    }

    private let host: PluginHostContext
    private let store: LaunchdStore

    private var lastObservedJobs: [LaunchdJob] = []
    private var lastObservedKey: CacheKey?
    private var cachedRowsKey: CacheKey?
    private var cachedRows: [PluginRowDescriptor]?
    private var revisionCounter: UInt64 = 0

    init(host: PluginHostContext, store: LaunchdStore) {
        self.host = host
        self.store = store
    }

    var rowsRevision: UInt64? {
        let jobs = store.jobs
        let key = makeCacheKey(for: jobs)
        if lastObservedKey != key {
            lastObservedJobs = jobs
            lastObservedKey = key
            if cachedRowsKey != key {
                cachedRows = nil
                cachedRowsKey = nil
            }
            revisionCounter &+= 1
        }
        return revisionCounter
    }

    func reload() {
        store.refreshIfStale()
    }

    func rows() -> [PluginRowDescriptor] {
        let jobs = store.jobs
        let key = makeCacheKey(for: jobs)
        if let cachedRows, cachedRowsKey == key {
            return cachedRows
        }
        let built = buildRows(from: jobs)
        lastObservedJobs = jobs
        cachedRows = built
        cachedRowsKey = key
        if lastObservedKey != key {
            lastObservedKey = key
            revisionCounter &+= 1
        }
        return built
    }

    func performRow(id: String) async {
        host.openPalettePage(for: .launchdManager, route: "job:\(id)")
    }

    private func makeCacheKey(for jobs: [LaunchdJob]) -> CacheKey {
        let bufferIdentity: UInt = jobs.isEmpty ? 0 : jobs.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { UInt(bitPattern: $0) } ?? 0
        }
        return CacheKey(
            jobsBufferIdentity: bufferIdentity,
            jobsCount: jobs.count,
            pinnedLabels: store.pinStore.pinnedLabels,
            localeID: host.effectiveLocale.identifier
        )
    }

    private func buildRows(from jobs: [LaunchdJob]) -> [PluginRowDescriptor] {
        let pinnedSet = Set(store.pinStore.pinnedLabels)
        let actionLabel = L(host, .commandPaletteActionInspect)
        let sorted = jobs
            .map { job in (job: job, priority: sortPriority(for: job, pinnedSet: pinnedSet)) }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                return lhs.job.displayName.localizedCaseInsensitiveCompare(rhs.job.displayName) == .orderedAscending
            }

        return sorted.map { entry in
            let job = entry.job
            return PluginRowDescriptor(
                id: job.label,
                title: job.displayName,
                subtitle: "\(job.label) · \(store.domainTitle(for: job.domain))",
                symbol: symbol(for: job),
                actionLabel: actionLabel,
                isChecked: job.status == .running,
                badge: badgeText(for: job),
                commit: .stayOpen
            )
        }
    }

    private func sortPriority(for job: LaunchdJob, pinnedSet: Set<String>) -> Int {
        if !job.domain.isReadOnly && (job.status == .error || !job.diagnostics.isEmpty) { return 0 }
        if pinnedSet.contains(job.label) { return 1 }
        if !job.domain.isReadOnly && job.status == .running { return 2 }
        if !job.domain.isReadOnly && job.status == .scheduled { return 3 }
        if !job.domain.isReadOnly { return 4 }
        return 5
    }

    private func symbol(for job: LaunchdJob) -> String {
        switch job.status {
        case .error: return "exclamationmark.triangle.fill"
        case .running: return "play.circle.fill"
        case .scheduled: return "clock.fill"
        case .idle: return "pause.circle"
        case .disabled: return "nosign"
        case .unloaded: return "circle.dashed"
        }
    }

    private func badgeText(for job: LaunchdJob) -> String {
        if let code = job.lastExitCode, code != 0 {
            return L(host, .previewExitLabel, Int(code))
        }
        if job.domain.isReadOnly {
            return "SIP"
        }
        return store.statusTitle(for: job.status)
    }
}
