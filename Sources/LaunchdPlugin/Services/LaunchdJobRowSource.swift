import Foundation
import PluginInterface

@MainActor
final class LaunchdJobRowSource: PluginRowSource {
    static let sourceID = "launchd.jobs"

    let id = LaunchdJobRowSource.sourceID
    let sectionTitleKey = L10n.Key.commandPaletteSectionLaunchd.rawValue
    let matchesSectionTitleAtRoot = false

    private let host: PluginHostContext
    private let store: LaunchdStore

    init(host: PluginHostContext, store: LaunchdStore) {
        self.host = host
        self.store = store
    }

    func reload() {
        store.refreshIfStale()
    }

    func rows() -> [PluginRowDescriptor] {
        let sorted = store.jobs.sorted { lhs, rhs in
            let lRank = sortPriority(for: lhs)
            let rRank = sortPriority(for: rhs)
            if lRank != rRank { return lRank < rRank }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        return sorted.map { job in
            PluginRowDescriptor(
                id: job.label,
                title: job.displayName,
                subtitle: "\(job.label) · \(store.domainTitle(for: job.domain))",
                symbol: symbol(for: job),
                actionLabel: L(host, .commandPaletteActionInspect),
                isChecked: job.status == .running,
                badge: badgeText(for: job),
                commit: .stayOpen
            )
        }
    }

    func performRow(id: String) async {
        host.openPalettePage(for: .launchdManager, route: "job:\(id)")
    }

    private func sortPriority(for job: LaunchdJob) -> Int {
        if !job.domain.isReadOnly && (job.status == .error || !job.diagnostics.isEmpty) { return 0 }
        if store.pinStore.isPinned(job.label) { return 1 }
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
